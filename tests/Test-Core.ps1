#!/usr/bin/env pwsh
<#
Core tests. Runs on Linux and Windows with plain PowerShell (no Pester).
Uses FakeRobocopy.sh on non-Windows hosts so the scheduler and the output
parser are exercised end to end.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$root = Split-Path -Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'src/Core.psm1') -Force

$fake = (Resolve-Path (Join-Path $PSScriptRoot 'FakeRobocopy.sh')).Path
$base = if (Test-Path '/vol1/temp') { '/vol1/temp' } else { [System.IO.Path]::GetTempPath() }
$work = Join-Path $base ("cqtest_" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work -Force | Out-Null

$script:passed = 0
$script:failed = 0

function Assert-Equal {
    param($Actual, $Expected, [string] $Name)
    if ("$Actual" -eq "$Expected") {
        $script:passed += 1
        Write-Host "  ok   $Name"
    }
    else {
        $script:failed += 1
        Write-Host "  FAIL $Name (expected '$Expected', got '$Actual')" -ForegroundColor Red
    }
}

function Assert-True {
    param([bool] $Condition, [string] $Name)
    Assert-Equal $Condition $true $Name
}

function New-TestTree {
    param([string] $Path, [hashtable] $Files)
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
    foreach ($name in $Files.Keys) {
        $full = Join-Path $Path $name
        New-Item -ItemType Directory -Path (Split-Path $full -Parent) -Force | Out-Null
        [System.IO.File]::WriteAllText($full, ('x' * [int] $Files[$name]))
    }
}

try {
    Write-Host 'options and arguments'
    $opts = New-CqOptions
    $job = New-CqJob -Source 'C:\src\A' -DestinationRoot 'D:\out' -Options $opts
    Assert-Equal $job.Destination 'D:\out' 'contents land directly in the destination'
    Assert-Equal $job.DestinationRoot 'D:\out' 'destination root is kept'
    Assert-Equal $opts.Threads 4 'default robocopy thread count is 4'

    Write-Host 'drive roots and folder names'
    Assert-Equal (Split-CqPathLeaf -Path 'E:\') 'E' 'drive root uses the drive letter'
    Assert-Equal (Split-CqPathLeaf -Path 'e:\') 'E' 'drive root letter is upper case'
    Assert-Equal (Split-CqPathLeaf -Path 'E:\data') 'data' 'normal folder keeps its name'
    $driveJob = New-CqJob -Source 'E:\' -DestinationRoot 'N:\ces' -Options $opts
    Assert-Equal $driveJob.Destination 'N:\ces' 'drive root source copies into the destination root'
    $segments = @($driveJob.Destination -split '\\' | Where-Object { $_ -and $_ -notmatch '^[A-Za-z]:$' })
    Assert-Equal (@($segments | Where-Object { $_ -match ':' }).Count) 0 'no folder name contains a colon'

    $subOpts = Copy-CqOptions -From $opts -Overrides @{ CreateSubFolder = $true }
    $subJob = New-CqJob -Source 'E:\' -DestinationRoot 'N:\ces' -Options $subOpts
    Assert-Equal $subJob.Destination 'N:\ces\E' 'optional sub folder uses the drive letter'

    $opts2 = Copy-CqOptions -From $opts -Overrides @{
        ExcludeDirs  = @('part00')
        ExcludeFiles = @('*.tmp')
        Move         = $true
        Threads      = 4
    }
    $job2 = New-CqJob -Source 'C:\src\B' -DestinationRoot 'D:\out' -Options $opts2
    $argList = Get-CqRobocopyArguments -Job $job2
    $argText = $argList -join ' '
    Assert-True ($argText -match '/E') 'copies subdirectories'
    Assert-True ($argText -match '/XJ') 'skips junctions'
    Assert-True ($argText -match '/R:0') 'no retries by default'
    Assert-True ($argText -match '/W:0') 'no wait by default'
    Assert-True ($argText -match '/MT:4') 'thread count passed'
    Assert-True ($argText -match '/MOVE') 'move flag passed'
    Assert-True ($argText -match '/XD part00') 'directory exclusion passed'
    Assert-True ($argText -match '/XF \*\.tmp') 'file exclusion passed'
    Assert-True ($argText -match '/Z') 'restartable mode passed'

    Write-Host 'output parsing'
    $p = New-CqJob -Source 'C:\src\A' -DestinationRoot 'D:\out' -Options $opts
    [void] (Update-CqJobFromLine -Job $p -Line '  New File           100  2026/01/01 12:00:01  C:\src\A\a.bin')
    [void] (Update-CqJobFromLine -Job $p -Line '  New File           200  2026/01/01 12:00:02  C:\src\A\b.bin')
    [void] (Update-CqJobFromLine -Job $p -Line '  Same               300  2026/01/01 12:00:03  C:\src\A\c.bin')
    [void] (Update-CqJobFromLine -Job $p -Line 'ERROR : Access is denied.  C:\src\A\bad.bin')
    [void] (Update-CqJobFromLine -Job $p -Line '    Dirs :          5         1         4         0         0         0')
    [void] (Update-CqJobFromLine -Job $p -Line '   Files :         16         2         1         0         1         0')
    [void] (Update-CqJobFromLine -Job $p -Line '   Bytes :      2,256       300         0         0       100         0')
    Assert-Equal $p.FilesProcessed 3 'counts file lines for live progress'
    Assert-Equal $p.BytesProcessed 600 'sums processed bytes for live progress'
    Assert-Equal $p.FilesCopied 2 'reads copied files from summary'
    Assert-Equal $p.BytesCopied 300 'reads copied bytes from summary'
    Assert-Equal $p.FilesFailed 1 'counts failed files from summary'
    Assert-Equal $p.FilesTotal 16 'reads total files from summary'
    Assert-Equal $p.BytesTotal 2256 'reads total bytes with separators'
    Assert-True ($p.FailedFiles[0] -like '*bad.bin') 'captures failed path'

    Write-Host 'copy a tree and skip a bad file'
    $src = Join-Path $work 'src1'
    $dstRoot = Join-Path $work 'dst1'
    New-TestTree -Path $src -Files @{ 'good1.bin' = 10; 'sub/good2.bin' = 20; 'sub/bad.bin' = 30 }
    $env:FAKE_BAD_SUBSTR = 'bad.bin'
    $env:FAKE_SLEEP = '0'
    $job = New-CqJob -Source $src -DestinationRoot $dstRoot -Options $opts
    $state = New-CqState
    Invoke-CqRobocopy -Job $job -State $state -RobocopyPath $fake | Out-Null
    Assert-Equal $job.Status 'DoneWithErrors' 'bad file marks job done with errors'
    Assert-Equal $job.FilesCopied 2 'good files were copied'
    Assert-Equal $job.FilesFailed 1 'bad file was recorded'
    Assert-True (Test-Path (Join-Path $job.Destination 'sub/good2.bin')) 'nested good file landed'
    Assert-True (-not (Test-Path (Join-Path $job.Destination 'sub/bad.bin'))) 'bad file was skipped'
    Assert-True (Test-Path $job.LogPath) 'job log written'
    $env:FAKE_BAD_SUBSTR = ''

    Write-Host 'verification'
    $src2 = Join-Path $work 'src2'
    $dst2 = Join-Path $work 'dst2'
    New-TestTree -Path $src2 -Files @{ 'a.bin' = 12; 'nested/b.bin' = 34 }
    $verifyOpts = Copy-CqOptions -From $opts -Overrides @{ Verify = 'fast' }
    $vjob = New-CqJob -Source $src2 -DestinationRoot $dst2 -Options $verifyOpts
    Invoke-CqRobocopy -Job $vjob -State (New-CqState) -RobocopyPath $fake | Out-Null
    Assert-Equal $vjob.Status 'Done' 'fast verification passes on a clean copy'
    Assert-Equal (Compare-CqTree -Source $src2 -Destination $vjob.Destination).Count 0 'tree compare clean'

    $hashOpts = Copy-CqOptions -From $opts -Overrides @{ Verify = 'hash' }
    $src3 = Join-Path $work 'src3'
    $dst3 = Join-Path $work 'dst3'
    New-TestTree -Path $src3 -Files @{ 'a.bin' = 12; 'nested/b.bin' = 34 }
    $hjob = New-CqJob -Source $src3 -DestinationRoot $dst3 -Options $hashOpts
    Invoke-CqRobocopy -Job $hjob -State (New-CqState) -RobocopyPath $fake | Out-Null
    Assert-Equal $hjob.Status 'Done' 'hash verification passes on a clean copy'

    [System.IO.File]::WriteAllText((Join-Path $hjob.Destination 'a.bin'), 'corrupted')
    $hashProblems = Compare-CqTreeHash -Source $src3 -Destination $hjob.Destination
    Assert-True ($hashProblems.Count -ge 1) 'hash verification catches corruption'

    Write-Host 'one job with several source folders'
    $multiA = Join-Path $work 'multi_a'
    $multiB = Join-Path $work 'multi_b'
    $multiDst = Join-Path $work 'multi_dst'
    New-TestTree -Path $multiA -Files @{ 'from_a.bin' = 11; 'sub/a.bin' = 22 }
    New-TestTree -Path $multiB -Files @{ 'from_b.bin' = 33 }
    $multiJob = New-CqJob -Source @($multiA, $multiB) -DestinationRoot $multiDst -Options $opts
    Assert-Equal (@($multiJob.Sources).Count) 2 'two source folders in one job'
    Assert-Equal $multiJob.Destination $multiDst 'both sources copy into the destination root'
    Invoke-CqRobocopy -Job $multiJob -State (New-CqState) -RobocopyPath $fake | Out-Null
    Assert-Equal $multiJob.Status 'Done' 'multi source job completed'
    Assert-Equal $multiJob.FilesCopied 3 'files from both sources counted'
    Assert-True (Test-Path (Join-Path $multiDst 'from_a.bin')) 'first source copied into the destination root'
    Assert-True (Test-Path (Join-Path $multiDst 'from_b.bin')) 'second source copied into the destination root'
    Assert-True (-not (Test-Path (Join-Path $multiDst 'multi_a'))) 'source folder itself is not created'

    $dedupJob = New-CqJob -Source @('C:\src\A', 'c:\src\a\', 'C:\src\B') -DestinationRoot 'D:\out' -Options $opts
    Assert-Equal (@($dedupJob.Sources).Count) 2 'duplicate source paths are merged'

    Write-Host 'unusable source folders'
    $partialDst = Join-Path $work 'partial_dst'
    $partialJob = New-CqJob -Source @((Join-Path $work 'does_not_exist'), $multiA) -DestinationRoot $partialDst -Options $opts
    Invoke-CqRobocopy -Job $partialJob -State (New-CqState) -RobocopyPath $fake | Out-Null
    Assert-Equal $partialJob.Status 'DoneWithErrors' 'missing source does not stop the other sources'
    Assert-Equal (@($partialJob.FailedSources).Count) 1 'missing source recorded'
    Assert-True (Test-Path (Join-Path $partialDst 'from_a.bin')) 'usable source still copied'

    $deadJob = New-CqJob -Source (Join-Path $work 'nope') -DestinationRoot (Join-Path $work 'dead_dst') -Options $opts
    Invoke-CqRobocopy -Job $deadJob -State (New-CqState) -RobocopyPath $fake | Out-Null
    Assert-Equal $deadJob.Status 'Failed' 'missing only source marks the job failed'
    Assert-True ($deadJob.Reason -match '不存在') 'failure explains the missing source'

    Write-Host 'scheduler concurrency'
    $jobs = @()
    $state = New-CqState
    for ($i = 1; $i -le 4; $i++) {
        $s = Join-Path $work "sched_src_$i"
        $d = Join-Path $work "sched_dst_$i"
        New-TestTree -Path $s -Files @{ 'file.bin' = 5 }
        $j = New-CqJob -Id $i -Source $s -DestinationRoot $d -Options $opts
        [void] $state.Jobs.Add($j)
        $jobs += $j
    }
    $env:FAKE_SLEEP = '0.4'
    $env:FAKE_CONCURRENCY_FILE = Join-Path $work 'concurrency'
    Start-CqScheduler -State $state -Concurrency 2 -RobocopyPath $fake | Out-Null
    $peak = [int](Get-Content (Join-Path $work 'concurrency.peak'))
    Assert-Equal $peak 2 'never more than 2 jobs at once'
    Assert-Equal (@($jobs | Where-Object { $_.Status -eq 'Done' }).Count) 4 'all jobs completed'
    Assert-Equal (@($jobs | Where-Object { $_.Destination }).Count) 4 'each job has its own destination'
    $env:FAKE_SLEEP = '0'
    $env:FAKE_CONCURRENCY_FILE = ''
}
finally {
    $env:FAKE_BAD_SUBSTR = ''
    $env:FAKE_SLEEP = ''
    $env:FAKE_CONCURRENCY_FILE = ''
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "passed: $script:passed  failed: $script:failed"
if ($script:failed -gt 0) { exit 1 }
exit 0
