#!/usr/bin/env pwsh
<#
Windows smoke test: real robocopy, real paths, localized output.
Run it from an elevated or normal PowerShell on Windows:

    powershell -NoProfile -ExecutionPolicy Bypass -File Test-Windows.ps1
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($env:OS -ne 'Windows_NT') {
    throw 'This test must run on Windows.'
}

$root = Split-Path -Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'src/Core.psm1') -Force

$work = Join-Path $env:TEMP ("cqwin_" + [guid]::NewGuid().ToString('N').Substring(0, 8))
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
    $opts = New-CqOptions

    Write-Host 'real robocopy copy'
    $src = Join-Path $work 'source with spaces'
    $dstRoot = Join-Path $work 'target with spaces'
    New-TestTree -Path $src -Files @{
        'good1.bin'        = 10
        'sub\good2.bin'    = 20
        'sub\another.txt'  = 30
    }
    $job = New-CqJob -Source $src -DestinationRoot $dstRoot -Options $opts
    Invoke-CqRobocopy -Job $job -State (New-CqState) | Out-Null
    Assert-Equal $job.Status 'Done' 'clean tree completed'
    Assert-Equal $job.FilesCopied 3 'three files copied'
    Assert-Equal $job.FilesFailed 0 'no failed files'
    Assert-True (Test-Path (Join-Path $job.Destination 'sub\good2.bin')) 'nested file present'

    Write-Host 'localized output parsed'
    Assert-True ($job.BytesCopied -gt 0) 'bytes copied read from summary'
    Assert-True ($job.BytesTotal -ge $job.BytesCopied) 'bytes total read from summary'

    Write-Host 'locked file is skipped and the job continues'
    $src2 = Join-Path $work 'source locked'
    $dst2 = Join-Path $work 'target locked'
    New-TestTree -Path $src2 -Files @{ 'before.bin' = 11; 'locked.bin' = 12; 'after.bin' = 13 }
    $lockedPath = Join-Path $src2 'locked.bin'
    $lock = [System.IO.File]::Open($lockedPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
    try {
        $job2 = New-CqJob -Source $src2 -DestinationRoot $dst2 -Options $opts
        Invoke-CqRobocopy -Job $job2 -State (New-CqState) | Out-Null
    }
    finally {
        $lock.Dispose()
    }
    Assert-Equal $job2.Status 'DoneWithErrors' 'locked file does not abort the job'
    Assert-True ($job2.FilesFailed -ge 1) 'failed file count reported'
    Assert-True (Test-Path (Join-Path $job2.Destination 'before.bin')) 'file before locked one copied'
    Assert-True (Test-Path (Join-Path $job2.Destination 'after.bin')) 'file after locked one copied'

    Write-Host 'one task with several source folders'
    $multiA = Join-Path $work 'multi_a'
    $multiB = Join-Path $work 'multi_b'
    $multiDst = Join-Path $work 'multi_dst'
    New-TestTree -Path $multiA -Files @{ 'from_a.bin' = 7; 'sub\a.bin' = 8 }
    New-TestTree -Path $multiB -Files @{ 'from_b.bin' = 9 }
    $multiJob = New-CqJob -Source @($multiA, $multiB) -DestinationRoot $multiDst -Options $opts
    Invoke-CqRobocopy -Job $multiJob -State (New-CqState) | Out-Null
    Assert-Equal $multiJob.Status 'Done' 'multi source job completed'
    Assert-True (Test-Path (Join-Path $multiDst 'from_a.bin')) 'first source content is in the destination root'
    Assert-True (Test-Path (Join-Path $multiDst 'from_b.bin')) 'second source content is in the destination root'
    Assert-True (-not (Test-Path (Join-Path $multiDst 'multi_a'))) 'no extra source-name folder'

    Write-Host 'drive root source'
    $rootSource = Join-Path $work 'root_source'
    $rootTarget = Join-Path $work 'root_target'
    New-TestTree -Path $rootSource -Files @{ 'root_file.bin' = 13; 'child\inside.bin' = 14 }
    $freeLetter = $null
    foreach ($letter in @('X', 'Y', 'Z', 'Q', 'R', 'S', 'T')) {
        if (-not (Test-Path -LiteralPath "${letter}:\")) {
            $freeLetter = $letter
            break
        }
    }
    if (-not $freeLetter) { throw 'no free drive letter for the drive-root test' }
    $substOutput = & cmd.exe /d /c "subst ${freeLetter}: `"$rootSource`"" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "subst failed: $substOutput" }
    try {
        $driveSource = "${freeLetter}:\"
        $driveJob = New-CqJob -Source $driveSource -DestinationRoot $rootTarget -Options $opts
        Assert-Equal $driveJob.Destination $rootTarget 'a drive root copies into the target folder'
        Invoke-CqRobocopy -Job $driveJob -State (New-CqState) | Out-Null
        Assert-Equal $driveJob.Status 'Done' 'drive root copy completed'
        Assert-True (Test-Path (Join-Path $rootTarget 'root_file.bin')) 'drive root file copied'
        Assert-True (Test-Path (Join-Path $rootTarget 'child\inside.bin')) 'drive root sub folder copied'
        $extra = @(Get-ChildItem -LiteralPath $rootTarget | Where-Object { $_.Name -match ':' })
        Assert-Equal $extra.Count 0 'no invalid drive-name folder'
    }
    finally {
        [void] (& cmd.exe /d /c "subst ${freeLetter}: /d" 2>&1)
    }

    Write-Host 'scheduler runs jobs concurrently'
    $state = New-CqState
    for ($i = 1; $i -le 4; $i++) {
        $s = Join-Path $work "sched_$i"
        $d = Join-Path $work "sched_dst_$i"
        New-TestTree -Path $s -Files @{ 'file.bin' = 5 }
        $j = New-CqJob -Id $i -Source $s -DestinationRoot $d -Options $opts
        [void] $state.Jobs.Add($j)
    }
    Start-CqScheduler -State $state -Concurrency 2 | Out-Null
    Assert-Equal (@($state.Jobs | Where-Object { $_.Status -eq 'Done' }).Count) 4 'all concurrent jobs finished'

    Write-Host 'concurrency limit is respected'
    $activeDir = Join-Path $work 'active'
    New-Item -ItemType Directory -Path $activeDir -Force | Out-Null
    $env:CQ_FAKE_ACTIVE = $activeDir
    $env:CQ_FAKE_SLEEP = '1'
    $state2 = New-CqState
    for ($i = 1; $i -le 6; $i++) {
        $s = Join-Path $work "limit_src_$i"
        $d = Join-Path $work "limit_dst_$i"
        New-TestTree -Path $s -Files @{ 'file.bin' = 5 }
        $j = New-CqJob -Id $i -Source $s -DestinationRoot $d -Options $opts
        [void] $state2.Jobs.Add($j)
    }
    $sampleJob = Start-Job -ScriptBlock {
        param($dir, $stop)
        $peak = 0
        while (-not (Test-Path -LiteralPath $stop)) {
            $count = @(Get-ChildItem -LiteralPath $dir -Filter '*.active' -ErrorAction SilentlyContinue).Count
            if ($count -gt $peak) { $peak = $count }
            Start-Sleep -Milliseconds 100
        }
        return $peak
    } -ArgumentList $activeDir, (Join-Path $activeDir 'stop')
    Start-Sleep -Milliseconds 200
    Start-CqScheduler -State $state2 -Concurrency 2 -RobocopyPath (Join-Path $root 'tests/FakeRobocopy.ps1') | Out-Null
    $env:CQ_FAKE_ACTIVE = ''
    $env:CQ_FAKE_SLEEP = ''
    New-Item -ItemType File -Path (Join-Path $activeDir 'stop') -Force | Out-Null
    [void] (Wait-Job -Job $sampleJob -Timeout 30)
    $peak = $sampleJob | Receive-Job
    $sampleJob | Remove-Job -Force -ErrorAction SilentlyContinue
    Assert-Equal $peak 2 'never more than two jobs at once'
    Assert-Equal (@($state2.Jobs | Where-Object { $_.Status -eq 'Done' }).Count) 6 'all six limited jobs finished'

    Write-Host 'GUI script parses'
    foreach ($guiPath in @((Join-Path $root 'CopyQueue.ps1'), (Join-Path $root 'src/Gui.psm1'))) {
        $tokens = $null
        $errors = $null
        [void] [System.Management.Automation.Language.Parser]::ParseFile($guiPath, [ref] $tokens, [ref] $errors)
        Assert-Equal $errors.Count 0 "syntax ok: $(Split-Path $guiPath -Leaf)"
    }
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "passed: $script:passed  failed: $script:failed"
if ($script:failed -gt 0) { exit 1 }
exit 0
