<#
CopyQueue core module.

Platform independent on purpose: everything that can be verified without a
Windows host lives here (argument building, robocopy output parsing, tree
comparison, hashing, and the concurrent scheduler). The GUI in
CopyQueue.ps1 only renders state produced here.

Robocopy is invoked through an external process, so a broken or unreadable
file never aborts a job: robocopy reports the error, keeps going, and we
surface the failed file list at the end.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-CqRobocopyPath {
    <#
    .SYNOPSIS
    Locates robocopy.exe. Honors -Path for tests and non-default installs.
    #>
    [CmdletBinding()]
    param([string] $Path)

    if ($Path) { return $Path }
    if ($env:CQ_ROBOCOPY) { return $env:CQ_ROBOCOPY }

    $system = $env:SystemRoot
    if ($system) {
        $candidate = Join-Path $system 'System32\robocopy.exe'
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }

    $onPath = Get-Command robocopy -ErrorAction SilentlyContinue
    if ($onPath) { return $onPath.Source }

    return 'robocopy'
}

function New-CqOptions {
    <#
    .SYNOPSIS
    Default options for a copy queue. Every value here is user facing, so it
    is defined in one place and reused by the GUI, the scheduler and tests.
    #>
    [CmdletBinding()]
    param()

    [pscustomobject]@{
        # Copy the source folder's contents directly into the destination,
        # without creating another folder named after the source.
        CreateSubFolder  = $false
        # Delete the source after a successful copy.
        Move             = $false
        # none | fast | hash
        Verify           = 'none'
        # Directory names to exclude (robocopy /XD).
        ExcludeDirs      = @()
        # File patterns to exclude (robocopy /XF).
        ExcludeFiles     = @()
        # Retry a failing file N times. 0 means "skip it immediately", which
        # is what the user asked for: a damaged file must not stall the queue.
        Retries          = 0
        # Seconds to wait between retries.
        RetryWait        = 0
        # Threads robocopy may use inside a single job.
        Threads          = 4
        # Copy metadata: DAT (data, attributes, times) or DATS (adds ACLs).
        CopyFlags        = 'DAT'
        # /Z (restartable) keeps partial files so a rerun resumes them.
        Restartable      = $true
        # Walk the source first to learn the total size (enables percentages).
        PreScan          = $true
    }
}

function Copy-CqOptions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $From,
        [object] $Overrides
    )

    $result = $From | Select-Object *
    if ($Overrides) {
        if ($Overrides -is [System.Collections.IDictionary]) {
            foreach ($key in $Overrides.Keys) {
                if ($result.PSObject.Properties.Name -contains $key) {
                    $result.$key = $Overrides[$key]
                }
            }
        }
        else {
            foreach ($property in $Overrides.PSObject.Properties) {
                if ($result.PSObject.Properties.Name -contains $property.Name) {
                    $result.$($property.Name) = $property.Value
                }
            }
        }
    }
    return $result
}

function Split-CqPathLeaf {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Path)

    $trimmed = $Path.TrimEnd('\', '/')
    # A drive root such as E:\ has no folder name of its own. The colon is
    # not allowed in a Windows path, so the drive letter is used instead:
    # E:\ becomes E and ends up as N:\ces\E.
    if ($trimmed -match '^([A-Za-z]):$') { return $Matches[1].ToUpperInvariant() }
    $parts = $trimmed -split '[\\/]'
    if ($parts.Count -eq 0) { return $trimmed }
    return $parts[$parts.Count - 1]
}

function ConvertTo-CqPath {
    <#
    .SYNOPSIS
    Normalizes a Windows path.
    .DESCRIPTION
    A drive root keeps its backslash: "E:" on its own means "the current
    folder on E:", not the whole drive, so it has to stay "E:\". Every other
    path loses trailing separators.
    #>
    [CmdletBinding()]
    param([AllowNull()] [AllowEmptyString()] [string] $Path)

    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $value = $Path.Trim()
    if ($value -match '^([A-Za-z]):[\\/]?$') { return ($Matches[1].ToUpperInvariant() + ':\') }
    $trimmed = $value.TrimEnd('\', '/')
    if ([string]::IsNullOrEmpty($trimmed)) { return $value }
    return $trimmed
}

function Join-CqPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $Leaf
    )

    if ($Root -match '\\' -and $Root -notmatch '/') {
        return "$($Root.TrimEnd('\'))\$Leaf"
    }
    return (Join-Path $Root $Leaf)
}

function New-CqJob {
    <#
    .SYNOPSIS
    Creates one queue entry. A job may carry several source folders; they are
    all copied into the same destination.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]] $Source,
        [AllowNull()] [AllowEmptyString()] [string] $DestinationRoot = '',
        [object] $Options,
        [int] $Id = 0
    )

    if (-not $Options) { $Options = New-CqOptions }

    $sources = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($item in @($Source)) {
        if ($null -eq $item) { continue }
        $value = ConvertTo-CqPath ([string] $item)
        if ([string]::IsNullOrWhiteSpace($value)) { continue }
        $key = $value.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        [void] $sources.Add($value)
    }
    if ($sources.Count -eq 0) { throw 'New-CqJob needs at least one source folder.' }
    [string[]] $sourceList = $sources.ToArray()

    $root = ConvertTo-CqPath $DestinationRoot
    $dest = ''
    if (-not [string]::IsNullOrWhiteSpace($root)) {
        if ($Options.CreateSubFolder -and $sourceList.Count -eq 1) {
            $dest = Join-CqPath -Root $root -Leaf (Split-CqPathLeaf -Path $sourceList[0])
        }
        else {
            $dest = $root
        }
    }

    [pscustomobject]@{
        Id              = $Id
        Sources         = $sourceList
        Source          = ($sourceList -join '; ')
        DestinationRoot = $root
        Destination     = $dest
        Status          = 'Pending'
        BytesTotal      = 0L
        BytesCopied     = 0L
        BytesProcessed  = 0L
        BytesFailed     = 0L
        FilesTotal      = 0L
        FilesCopied     = 0L
        FilesProcessed  = 0L
        FilesFailed     = 0L
        SectionIndex    = 0
        LoggedFailures  = 0
        LoggedTerminal  = $false
        ExitCode        = -1
        Reason          = ''
        FailedFiles     = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
        FailedSources   = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
        LogPath         = ''
        StartedAt       = $null
        EndedAt         = $null
        Options         = $Options
    }
}

function Get-CqRobocopyArguments {
    <#
    .SYNOPSIS
    Builds the robocopy command line for a job.
    .DESCRIPTION
    Notes on the flags:
      /E  copy sub directories including empty ones
      /Z  restartable mode, a rerun resumes partial files
      /R:n /W:n  retry policy. With 0 retries a damaged file is skipped at once.
      /XJ skip junctions so a linked tree cannot loop forever
      /BYTES /FP /NDL keep the output machine readable
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [psobject] $Job,
        [string] $Source
    )

    if ([string]::IsNullOrWhiteSpace($Source)) {
        $all = @($Job.Sources)
        if ($all.Count -eq 0) { throw 'job has no source folder' }
        $Source = $all[0]
    }

    $o = $Job.Options
    $args = @(
        $Source
        $Job.Destination
        '/E'
        '/XJ'
        '/BYTES'
        '/FP'
        '/NDL'
        '/NP'
        "/R:$($o.Retries)"
        "/W:$($o.RetryWait)"
        "/MT:$($o.Threads)"
        "/COPY:$($o.CopyFlags)"
    )

    if ($o.Restartable) { $args += '/Z' }
    if ($o.Move) { $args += '/MOVE' }

    $dirs = @($o.ExcludeDirs | Where-Object { $_ })
    if ($dirs.Count -gt 0) {
        $args += '/XD'
        $args += $dirs
    }

    $files = @($o.ExcludeFiles | Where-Object { $_ })
    if ($files.Count -gt 0) {
        $args += '/XF'
        $args += $files
    }

    return $args
}

function ConvertTo-CqCommandLine {
    <#
    .SYNOPSIS
    Quotes a robocopy argument list for ProcessStartInfo.Arguments.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string[]] $Argument)

    $quoted = foreach ($item in $Argument) {
        if ($null -eq $item) { '""'; continue }
        if ($item -notmatch '[\s"]') { $item; continue }
        '"' + ($item -replace '"', '\"') + '"'
    }
    return ($quoted -join ' ')
}

function ConvertTo-CqNumber {
    <#
    .SYNOPSIS
    Robocopy prints numbers with thousands separators and may pad them with
    spaces ("  1,234   56"). This turns such a token into an Int64.
    #>
    [CmdletBinding()]
    param([AllowNull()] [string] $Text)

    if ([string]::IsNullOrWhiteSpace($Text)) { return 0L }
    $clean = $Text.Trim().Replace(',', '')
    $value = 0L
    if ([long]::TryParse($clean, [ref] $value)) { return $value }
    return 0L
}

function Update-CqJobFromLine {
    <#
    .SYNOPSIS
    Feeds one robocopy output line into the job and returns an update record.
    .DESCRIPTION
    Robocopy localizes its output, so the parser must not rely on English
    words. It uses the fixed shape of the output instead:

      file line   <word> <size> <date> <time> <path>
      error line  <word> : <reason>  <path>
      section     <word> : <6 numbers>

    The four section lines always appear in the order Dirs, Files, Bytes,
    Times, and every section line carries the same six columns
    (Total, Copied, Skipped, Mismatch, FAILED, Extras). That gives the file
    and byte counters without reading a single translated string.

    Whether a file line means "copied" or "already there" is decided by
    looking at the destination, because the translated status word cannot be
    matched reliably.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [psobject] $Job,
        [Parameter(Mandatory)] [string] $Line
    )

    $trimmed = $Line.TrimEnd()
    if ([string]::IsNullOrWhiteSpace($trimmed)) { return $null }

    # Section lines: "<word> : <6 numbers>"
    if ($trimmed -match '^\s*\S+\s*:\s*(.*)$') {
        $rest = $Matches[1]
        $tokens = ($rest -replace '\s+', ' ').Trim().Split(' ')
        $numbers = @()
        foreach ($token in $tokens) {
            if ($token -match '^[0-9,]+$') { $numbers += (ConvertTo-CqNumber $token) }
        }
        if ($numbers.Count -ge 6) {
            # Order is fixed: Dirs, Files, Bytes, Times.
            $Job.SectionIndex = [int] $Job.SectionIndex + 1
            if ($Job.SectionIndex -eq 2) {
                $Job.FilesTotal = $numbers[0]
                $Job.FilesCopied = $numbers[1]
                $Job.FilesFailed = $numbers[4]
                return [pscustomobject]@{ Kind = 'summary'; Section = 'Files' }
            }
            if ($Job.SectionIndex -eq 3) {
                $Job.BytesTotal = $numbers[0]
                $Job.BytesCopied = $numbers[1]
                $Job.BytesFailed = $numbers[4]
                return [pscustomobject]@{ Kind = 'summary'; Section = 'Bytes' }
            }
            return [pscustomobject]@{ Kind = 'summary'; Section = "Section$($Job.SectionIndex)" }
        }
    }

    # Error lines. Two shapes:
    #   2026/12/23 13:24:02 错误 32 (0x00000020) 正在复制文件 C:\src\bad.bin
    #   ERROR 32 (0x00000020) Copying file C:\src\bad.bin
    #   错误 : 拒绝访问。 C:\src\bad.bin
    # Matching the trailing path is locale independent.
    $errorPath = $null
    if ($trimmed -match '^\s*\d{4}[/-]\d{1,2}[/-]\d{1,2}\s+\d{1,2}:\d{2}:\d{2}\s+.*?\s((?:[A-Za-z]:[\\/]|\\\\).*)$') {
        $errorPath = $Matches[1].Trim()
    }
    elseif ($trimmed -match '^\s*ERROR\s+\d+\s+\([^)]*\)\s+.*?\s((?:[A-Za-z]:[\\/]|\\\\).*)$') {
        $errorPath = $Matches[1].Trim()
    }
    elseif ($trimmed -match '^\s*\S+\s*:\s*.*?\s\s+((?:[A-Za-z]:[\\/]|\\\\).*)$') {
        $errorPath = $Matches[1].Trim()
    }
    if ($errorPath) {
        $path = $errorPath
        if ($path) {
            [void] $Job.FailedFiles.Add($path)
            $Job.FilesFailed = $Job.FailedFiles.Count
        }
        return [pscustomobject]@{ Kind = 'error'; Text = $trimmed.Trim(); Path = $path }
    }

    # File lines: "<word> <size> <date> <time> <path>". The status word is
    # localized and may contain spaces ("New File" / "Extra File").
    if ($trimmed -match '^\s*(.+?)\s+([0-9,]+)\s+(\S+)\s+(\S+:\S+)\s+(\S.*)$') {
        $status = $Matches[1]
        $size = ConvertTo-CqNumber $Matches[2]
        $path = $Matches[5].Trim()

        # Live progress counts everything robocopy has looked at. The final
        # copied/skipped split comes from the summary table, which is exact.
        $Job.BytesProcessed += $size
        $Job.FilesProcessed += 1
        return [pscustomobject]@{ Kind = 'file'; Status = $status; Bytes = $size; Path = $path }
    }

    return $null
}

function Get-CqTreeStats {
    <#
    .SYNOPSIS
    Total size and file count of a folder tree.
    .DESCRIPTION
    Walking a whole drive can take minutes, so the scan stops after
    MaxFiles entries or MaxSeconds seconds. The counters then describe what
    was seen, which is enough to show a progress bar.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [int] $MaxFiles = 200000,
        [int] $MaxSeconds = 20
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{ Bytes = 0L; Files = 0L }
    }

    $root = Get-Item -LiteralPath $Path
    if (-not $root.PSIsContainer) {
        return [pscustomobject]@{ Bytes = [long]$root.Length; Files = 1L }
    }

    $bytes = 0L
    $files = 0L
    $deadline = (Get-Date).AddSeconds($MaxSeconds)
    $pending = New-Object System.Collections.Stack
    $pending.Push($root.FullName)
    while ($pending.Count -gt 0 -and $files -lt $MaxFiles -and (Get-Date) -lt $deadline) {
        $folder = $pending.Pop()
        try {
            foreach ($file in [System.IO.Directory]::EnumerateFiles($folder)) {
                try {
                    $info = [System.IO.FileInfo]::new($file)
                    $bytes += $info.Length
                    $files += 1
                }
                catch {
                    # Unreadable entry: ignore it, the copy job reports it.
                }
            }
        }
        catch { }
        try {
            foreach ($child in [System.IO.Directory]::EnumerateDirectories($folder)) {
                try {
                    $attributes = [System.IO.File]::GetAttributes($child)
                    if ($attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
                }
                catch { continue }
                $pending.Push($child)
            }
        }
        catch { }
    }
    return [pscustomobject]@{ Bytes = $bytes; Files = $files }
}

function Compare-CqTree {
    <#
    .SYNOPSIS
    Fast verification: relative path, size and modification time must match.
    .OUTPUTS
    A list of problem descriptions. Empty list means the trees match.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Source,
        [Parameter(Mandatory)] [string] $Destination
    )

    $problems = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))

    if (-not (Test-Path -LiteralPath $Source)) {
        [void] $problems.Add("source missing: $Source")
        return ,$problems
    }
    if (-not (Test-Path -LiteralPath $Destination)) {
        [void] $problems.Add("destination missing: $Destination")
        return ,$problems
    }

    $srcRoot = (Resolve-Path -LiteralPath $Source).Path.TrimEnd('\')
    $dstRoot = (Resolve-Path -LiteralPath $Destination).Path.TrimEnd('\')

    $expected = @{}
    foreach ($file in [System.IO.Directory]::EnumerateFiles($srcRoot, '*', [System.IO.SearchOption]::AllDirectories)) {
        try {
            $info = [System.IO.FileInfo]::new($file)
            $rel = $file.Substring($srcRoot.Length).TrimStart('\', '/')
            $expected[$rel.ToLowerInvariant()] = $info
        }
        catch { }
    }

    foreach ($file in [System.IO.Directory]::EnumerateFiles($dstRoot, '*', [System.IO.SearchOption]::AllDirectories)) {
        try {
            $info = [System.IO.FileInfo]::new($file)
            $rel = $file.Substring($dstRoot.Length).TrimStart('\', '/')
            $key = $rel.ToLowerInvariant()
            if (-not $expected.ContainsKey($key)) {
                [void] $problems.Add("extra in destination: $rel")
                continue
            }
            $srcInfo = $expected[$key]
            if ($srcInfo.Length -ne $info.Length) {
                [void] $problems.Add("size differs: $rel")
            }
            elseif ([math]::Abs(($srcInfo.LastWriteTimeUtc - $info.LastWriteTimeUtc).TotalSeconds) -gt 2) {
                [void] $problems.Add("time differs: $rel")
            }
            $expected.Remove($key)
        }
        catch { }
    }

    foreach ($key in @($expected.Keys)) {
        [void] $problems.Add("missing in destination: $key")
    }

    return ,$problems
}

function Get-CqHash {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Path)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            return [System.BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '')
        }
        finally { $stream.Dispose() }
    }
    finally { $sha.Dispose() }
}

function Compare-CqTreeHash {
    <#
    .SYNOPSIS
    Full verification: SHA-256 of every file on both sides.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Source,
        [Parameter(Mandatory)] [string] $Destination
    )

    $problems = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))

    if (-not (Test-Path -LiteralPath $Source)) {
        [void] $problems.Add("source missing: $Source")
        return ,$problems
    }
    if (-not (Test-Path -LiteralPath $Destination)) {
        [void] $problems.Add("destination missing: $Destination")
        return ,$problems
    }

    $srcRoot = (Resolve-Path -LiteralPath $Source).Path.TrimEnd('\')
    $dstRoot = (Resolve-Path -LiteralPath $Destination).Path.TrimEnd('\')

    $srcHashes = @{}
    foreach ($file in [System.IO.Directory]::EnumerateFiles($srcRoot, '*', [System.IO.SearchOption]::AllDirectories)) {
        try {
            $rel = $file.Substring($srcRoot.Length).TrimStart('\', '/')
            $srcHashes[$rel.ToLowerInvariant()] = Get-CqHash $file
        }
        catch { [void] $problems.Add("cannot read source file: $file") }
    }

    foreach ($file in [System.IO.Directory]::EnumerateFiles($dstRoot, '*', [System.IO.SearchOption]::AllDirectories)) {
        try {
            $rel = $file.Substring($dstRoot.Length).TrimStart('\', '/')
            $key = $rel.ToLowerInvariant()
            if (-not $srcHashes.ContainsKey($key)) {
                [void] $problems.Add("extra in destination: $rel")
                continue
            }
            if ((Get-CqHash $file) -ne $srcHashes[$key]) {
                [void] $problems.Add("hash differs: $rel")
            }
            $srcHashes.Remove($key)
        }
        catch { [void] $problems.Add("cannot read destination file: $file") }
    }

    foreach ($key in @($srcHashes.Keys)) {
        [void] $problems.Add("missing in destination: $key")
    }

    return ,$problems
}

function New-CqJobCounter {
    <#
    .SYNOPSIS
    A small stand-in for a job, used to read one robocopy run's output.
    #>
    [CmdletBinding()]
    param()

    [pscustomobject]@{
        SectionIndex   = 0
        BytesTotal     = 0L
        BytesCopied    = 0L
        BytesProcessed = 0L
        BytesFailed    = 0L
        FilesTotal     = 0L
        FilesCopied    = 0L
        FilesProcessed = 0L
        FilesFailed    = 0L
        FailedFiles    = New-Object System.Collections.ArrayList
    }
}

function Test-CqFatalExitCode {
    <#
    .SYNOPSIS
    True when robocopy gave up on the whole source (bad source or destination,
    no permission). 8 only means "some files failed", which is expected here.
    #>
    [CmdletBinding()]
    param([int] $ExitCode)

    return ($ExitCode -ge 16)
}

function Get-CqFailedCount {
    <#
    .SYNOPSIS
    Number of failed files reported for one robocopy run. The summary table
    is exact; the parsed error lines are only a fallback.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [psobject] $Tracker)

    if ($Tracker.SectionIndex -ge 2) { return [long] $Tracker.FilesFailed }
    return [long] $Tracker.FailedFiles.Count
}

function Invoke-CqRobocopySource {
    <#
    .SYNOPSIS
    Runs robocopy for one source folder of a job and folds its output into
    the job, so the window shows progress while the copy runs.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [psobject] $Job,
        [Parameter(Mandatory)] [object] $State,
        [Parameter(Mandatory)] [string] $Source,
        [string] $RobocopyPath,
        [switch] $UseSummaryTotals
    )

    $exe = Get-CqRobocopyPath -Path $RobocopyPath
    $arguments = Get-CqRobocopyArguments -Job $Job -Source $Source
    $tracker = New-CqJobCounter

    # Earlier sources of the same job already contributed to the counters.
    $baseFilesCopied = [long] $Job.FilesCopied
    $baseFilesProcessed = [long] $Job.FilesProcessed
    $baseBytesCopied = [long] $Job.BytesCopied
    $baseBytesProcessed = [long] $Job.BytesProcessed
    $baseFilesTotal = [long] $Job.FilesTotal
    $baseBytesTotal = [long] $Job.BytesTotal
    $baseFailed = [long] $Job.FilesFailed

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $argLine = ConvertTo-CqCommandLine -Argument $arguments
    if ($exe -match '\.(cmd|bat)$') {
        # CreateProcess cannot start a .cmd directly; go through cmd.exe.
        $psi.FileName = if ($env:ComSpec) { $env:ComSpec } else { 'cmd.exe' }
        $psi.Arguments = '/d /s /c ""' + $exe + '" ' + $argLine + '"'
    }
    elseif ($exe -match '\.ps1$') {
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $exe + '" ' + $argLine
    }
    else {
        $psi.FileName = $exe
        $psi.Arguments = $argLine
    }
    # GB2312 / CP936: robocopy prints localized text, so the console codepage
    # decides the bytes. Reading as UTF-8 produces paths full of '?'.
    $psi.StandardOutputEncoding = [System.Text.Encoding]::Default
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $false
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $psi

    try {
        [void] $process.Start()
    }
    catch {
        return [pscustomobject]@{
            StartFailed = $true
            Error       = "无法启动 robocopy：$($_.Exception.Message)"
            ExitCode    = -1
            Fatal       = $true
        }
    }

    $State.Processes[$Job.Id] = $process

    $logWriter = $null
    if ($Job.LogPath) {
        try { $logWriter = [System.IO.StreamWriter]::new($Job.LogPath, $true) }
        catch { $logWriter = $null }
    }

    $exitCode = -1
    $logged = 0
    try {
        if ($logWriter) { $logWriter.WriteLine("=== $Source ===") }
        while (($line = $process.StandardOutput.ReadLine()) -ne $null) {
            if ($logWriter) { $logWriter.WriteLine($line) }
            if (-not [string]::IsNullOrWhiteSpace($line)) {
                [void] (Update-CqJobFromLine -Job $tracker -Line $line)
                # Live progress: this source plus whatever earlier sources of
                # the same job already copied.
                $Job.FilesProcessed = $baseFilesProcessed + $tracker.FilesProcessed
                $Job.BytesProcessed = $baseBytesProcessed + $tracker.BytesProcessed
                $Job.FilesCopied = $baseFilesCopied + $tracker.FilesCopied
                $Job.BytesCopied = $baseBytesCopied + $tracker.BytesCopied
                $Job.FilesFailed = $baseFailed + (Get-CqFailedCount -Tracker $tracker)
                if ($UseSummaryTotals -and $tracker.BytesTotal -gt 0) {
                    $Job.BytesTotal = $baseBytesTotal + $tracker.BytesTotal
                    $Job.FilesTotal = $baseFilesTotal + $tracker.FilesTotal
                }
                for ($i = $logged; $i -lt $tracker.FailedFiles.Count; $i++) {
                    [void] $Job.FailedFiles.Add($tracker.FailedFiles[$i])
                }
                $logged = $tracker.FailedFiles.Count
            }
            if ($State.Cancel) { break }
        }
        if ($State.Cancel) {
            Stop-CqProcess -Process $process
        }
        $process.WaitForExit()
        $exitCode = $process.ExitCode
    }
    finally {
        if ($logWriter) { $logWriter.Dispose() }
        [void] $State.Processes.Remove($Job.Id)
        $process.Dispose()
    }

    $Job.FilesFailed = $baseFailed + (Get-CqFailedCount -Tracker $tracker)

    return [pscustomobject]@{
        StartFailed = $false
        Error       = ''
        ExitCode    = $exitCode
        Fatal       = (Test-CqFatalExitCode -ExitCode $exitCode)
    }
}

function Invoke-CqRobocopy {
    <#
    .SYNOPSIS
    Runs robocopy for a single job and updates the job object.
    .DESCRIPTION
    A job may hold several source folders; they are copied one after another
    into the same destination. The process output is streamed line by line so
    the GUI can show progress while the copy runs. Robocopy keeps going when a
    file cannot be read, so a damaged file ends up in the failed list instead
    of stopping the job. A source folder robocopy cannot use at all is
    recorded in FailedSources and the remaining sources still run.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [psobject] $Job,
        [Parameter(Mandatory)] [object] $State,
        [string] $RobocopyPath
    )

    if ([string]::IsNullOrWhiteSpace($Job.Destination)) {
        $Job.Status = 'Failed'
        $Job.ExitCode = -1
        $Job.Reason = '还没有选择目标文件夹'
        $Job.EndedAt = Get-Date
        return $Job
    }

    $sources = @($Job.Sources)
    if ($sources.Count -eq 0) {
        $Job.Status = 'Failed'
        $Job.ExitCode = -1
        $Job.Reason = '没有源文件夹'
        $Job.EndedAt = Get-Date
        return $Job
    }

    $Job.Status = 'Scanning'
    $Job.StartedAt = Get-Date
    $Job.BytesTotal = 0L
    $Job.BytesCopied = 0L
    $Job.BytesProcessed = 0L
    $Job.BytesFailed = 0L
    $Job.FilesTotal = 0L
    $Job.FilesCopied = 0L
    $Job.FilesProcessed = 0L
    $Job.FilesFailed = 0L
    $Job.SectionIndex = 0
    $Job.Reason = ''
    $Job.FailedFiles.Clear()
    $Job.FailedSources.Clear()

    if (-not (Test-Path -LiteralPath $Job.Destination)) {
        try {
            New-Item -ItemType Directory -Path $Job.Destination -Force | Out-Null
        }
        catch {
            $Job.Status = 'Failed'
            $Job.ExitCode = -1
            $Job.Reason = "无法创建目标文件夹：$($Job.Destination)"
            $Job.EndedAt = Get-Date
            return $Job
        }
    }

    $prescanned = $false
    if ($Job.Options.PreScan) {
        try {
            $bytes = 0L
            $files = 0L
            foreach ($source in $sources) {
                $stats = Get-CqTreeStats -Path $source
                $bytes += $stats.Bytes
                $files += $stats.Files
            }
            $Job.BytesTotal = $bytes
            $Job.FilesTotal = $files
            $prescanned = ($bytes -gt 0 -or $files -gt 0)
        }
        catch { }
    }
    $Job.Status = 'Running'

    $logDir = Join-Path ([System.IO.Path]::GetTempPath()) 'CopyQueue'
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
    $Job.LogPath = Join-Path $logDir ("copy_{0}_{1}_{2}.log" -f $PID, (Get-Date -Format 'yyyyMMdd_HHmmss'), $Job.Id)

    $exitCode = -1
    $fatalCount = 0
    $goodCount = 0
    foreach ($source in $sources) {
        if (-not (Test-Path -LiteralPath $source -PathType Container)) {
            $fatalCount += 1
            [void] $Job.FailedSources.Add($source)
            continue
        }
        $result = Invoke-CqRobocopySource -Job $Job -State $State -Source $source `
            -RobocopyPath $RobocopyPath -UseSummaryTotals:(-not $prescanned)
        if ($result.StartFailed) {
            $Job.Status = 'Failed'
            $Job.ExitCode = -1
            $Job.Reason = $result.Error
            $Job.EndedAt = Get-Date
            return $Job
        }
        if ($result.ExitCode -gt $exitCode) { $exitCode = $result.ExitCode }
        if ($result.Fatal) {
            $fatalCount += 1
            [void] $Job.FailedSources.Add($source)
        }
        else {
            $goodCount += 1
        }
        if ($State.Cancel) { break }
    }

    $Job.ExitCode = $exitCode
    $Job.EndedAt = Get-Date

    if ($State.Cancel) {
        $Job.Status = 'Cancelled'
        return $Job
    }

    # Robocopy exit codes below 8 mean success (1 = files copied, ...).
    $hasFailure = ($exitCode -ge 8) -or ($Job.FailedFiles.Count -gt 0) -or ($fatalCount -gt 0)

    $singleSource = ($sources.Count -eq 1)
    if ($Job.Options.Verify -and $Job.Options.Verify -ne 'none' -and -not $hasFailure -and $singleSource) {
        $problems = if ($Job.Options.Verify -eq 'hash') {
            Compare-CqTreeHash -Source $sources[0] -Destination $Job.Destination
        }
        else {
            Compare-CqTree -Source $sources[0] -Destination $Job.Destination
        }
        if ($problems.Count -gt 0) {
            foreach ($problem in $problems) { [void] $Job.FailedFiles.Add($problem) }
            $Job.FilesFailed = $Job.FailedFiles.Count
            $hasFailure = $true
            $Job.Reason = "校验发现 $($problems.Count) 处问题"
        }
    }

    if ($fatalCount -gt 0 -and $goodCount -eq 0) {
        # Nothing at all could be copied: say why instead of pretending that
        # only a few files were skipped.
        $Job.Status = 'Failed'
        if (-not $Job.Reason) {
            if ($exitCode -ge 16) {
                $Job.Reason = "源目录或目标目录不可用（robocopy 退出码 $exitCode）"
            }
            else {
                $Job.Reason = "源文件夹不存在：$(@($Job.FailedSources) -join '；')"
            }
        }
    }
    elseif ($hasFailure) {
        $Job.Status = 'DoneWithErrors'
        if ($fatalCount -gt 0) {
            $Job.Reason = "有 $fatalCount 个源文件夹没能复制：$(@($Job.FailedSources) -join '；')"
        }
        elseif (-not $Job.Reason) {
            $Job.Reason = "跳过 $($Job.FailedFiles.Count) 个坏文件，其余已复制完成"
        }
    }
    else {
        $Job.Status = 'Done'
        $Job.Reason = ''
    }

    return $Job
}

function New-CqState {
    [CmdletBinding()]
    param()

    [pscustomobject]@{
        Cancel    = $false
        Jobs      = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
        Processes = [hashtable]::Synchronized(@{})
        Lock      = New-Object System.Object
    }
}

function Stop-CqProcess {
    <#
    .SYNOPSIS
    Kills a process tree on PowerShell 5.1 (no bool overload) and 7+.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Diagnostics.Process] $Process)

    try {
        $Process.Kill($true)
        return
    }
    catch { }
    try { $Process.Kill() } catch { }
}

function Start-CqScheduler {
    <#
    .SYNOPSIS
    Runs the queued jobs with a fixed number of concurrent workers.
    .DESCRIPTION
    Each worker is a runspace that pulls the next pending job, runs robocopy
    for it and writes the result back into the shared job object. A failing
    job never stops the queue: the worker moves on to the next job.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $State,
        [int] $Concurrency = 2,
        [string] $RobocopyPath
    )

    if ($Concurrency -lt 1) { $Concurrency = 1 }

    $modulePath = Join-Path $PSScriptRoot 'Core.psm1'

    $worker = {
        param($state, $robocopyPath, $modulePath)

        Import-Module $modulePath -Force -ErrorAction Stop

        while ($true) {
            if ($state.Cancel) { break }

            $job = $null
            [System.Threading.Monitor]::Enter($state.Lock)
            try {
                foreach ($candidate in $state.Jobs) {
                    if ($candidate.Status -eq 'Pending') {
                        $candidate.Status = 'Claimed'
                        $job = $candidate
                        break
                    }
                }
            }
            finally {
                [System.Threading.Monitor]::Exit($state.Lock)
            }
            if (-not $job) { break }

            try {
                Invoke-CqRobocopy -Job $job -State $state -RobocopyPath $robocopyPath | Out-Null
            }
            catch {
                $job.Status = 'Failed'
                $job.Reason = $_.Exception.Message
                $job.EndedAt = Get-Date
            }
        }
    }

    $pool = [runspacefactory]::CreateRunspacePool(1, $Concurrency)
    $pool.Open()
    try {
        $handles = @()
        $shells = @()
        for ($i = 0; $i -lt $Concurrency; $i++) {
            $ps = [powershell]::Create()
            $ps.RunspacePool = $pool
            [void] $ps.AddScript($worker.ToString())
            [void] $ps.AddArgument($State)
            [void] $ps.AddArgument($RobocopyPath)
            [void] $ps.AddArgument($modulePath)
            $shells += $ps
            $handles += $ps.BeginInvoke()
        }
        for ($i = 0; $i -lt $handles.Count; $i++) {
            [void] $handles[$i].AsyncWaitHandle.WaitOne()
            $shells[$i].EndInvoke($handles[$i])
        }
        foreach ($ps in $shells) { $ps.Dispose() }
        if ($State.Cancel) {
            foreach ($job in $State.Jobs) {
                if ($job.Status -in @('Pending', 'Claimed', 'Scanning', 'Running')) {
                    $job.Status = 'Cancelled'
                    if (-not $job.Reason) { $job.Reason = '已停止' }
                }
            }
        }
    }
    finally {
        $pool.Close()
        $pool.Dispose()
    }

    return $State
}

function Start-CqRunner {
    <#
    .SYNOPSIS
    Starts the scheduler in the background and returns a handle for polling.
    .DESCRIPTION
    Works on Windows PowerShell 5.1 and PowerShell 7: no Start-ThreadJob
    module required. The GUI keeps rendering while this handle runs.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $State,
        [int] $Concurrency = 2,
        [string] $RobocopyPath
    )

    $modulePath = Join-Path $PSScriptRoot 'Core.psm1'
    $runnerScript = {
        param($state, $concurrency, $robocopyPath, $modulePath)
        Import-Module $modulePath -Force -ErrorAction Stop
        Start-CqScheduler -State $state -Concurrency $concurrency -RobocopyPath $robocopyPath | Out-Null
    }

    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $runspace
    [void] $ps.AddScript($runnerScript.ToString())
    [void] $ps.AddArgument($State)
    [void] $ps.AddArgument($Concurrency)
    [void] $ps.AddArgument($RobocopyPath)
    [void] $ps.AddArgument($modulePath)

    $handle = $ps.BeginInvoke()
    [pscustomobject]@{
        PowerShell = $ps
        Runspace   = $runspace
        Handle     = $handle
        State      = $State
    }
}

function Complete-CqRunner {
    <#
    .SYNOPSIS
    Checks whether a background runner finished and releases its resources.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [object] $Runner)

    if (-not $Runner.Handle.IsCompleted) { return $false }

    try {
        $Runner.PowerShell.EndInvoke($Runner.Handle)
    }
    finally {
        $Runner.PowerShell.Dispose()
        $Runner.Runspace.Close()
        $Runner.Runspace.Dispose()
    }
    return $true
}

function Stop-CqQueue {
    <#
    .SYNOPSIS
    Cancels the running queue and kills every robocopy child.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [object] $State)

    $State.Cancel = $true
    foreach ($process in @($State.Processes.Values)) {
        Stop-CqProcess -Process $process
    }
}

Export-ModuleMember -Function @(
    'Get-CqRobocopyPath'
    'New-CqOptions'
    'Copy-CqOptions'
    'Split-CqPathLeaf'
    'ConvertTo-CqPath'
    'Join-CqPath'
    'New-CqJob'
    'New-CqJobCounter'
    'Test-CqFatalExitCode'
    'Get-CqFailedCount'
    'Invoke-CqRobocopySource'
    'Get-CqRobocopyArguments'
    'ConvertTo-CqCommandLine'
    'ConvertTo-CqNumber'
    'Update-CqJobFromLine'
    'Get-CqTreeStats'
    'Compare-CqTree'
    'Compare-CqTreeHash'
    'Get-CqHash'
    'Invoke-CqRobocopy'
    'New-CqState'
    'Stop-CqProcess'
    'Start-CqScheduler'
    'Start-CqRunner'
    'Complete-CqRunner'
    'Stop-CqQueue'
)
