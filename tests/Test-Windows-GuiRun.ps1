<#
End to end GUI test on Windows.

It drives the real window (without showing it): fills the target folder,
adds eight source folders, sets four concurrent jobs and runs the queue with
the real robocopy. Afterwards it checks that the copies really happened, that
the grid shows the result and that a damaged file was skipped instead of
stopping the job.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($env:OS -ne 'Windows_NT') { throw 'This test must run on Windows.' }

$root = Split-Path -Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'src/Core.psm1') -Force
Import-Module (Join-Path $root 'src/Gui.psm1') -Force

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$work = Join-Path $env:TEMP ("cqgui_" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work -Force | Out-Null

$passed = 0
$failed = 0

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

try {
    $target = Join-Path $work 'target'
    New-Item -ItemType Directory -Path $target -Force | Out-Null

    $sources = @()
    for ($i = 1; $i -le 8; $i++) {
        $path = Join-Path $work "src_$i"
        New-Item -ItemType Directory -Path (Join-Path $path 'nested') -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $path "a_$i.bin"), ('a' * (100 * $i)))
        [System.IO.File]::WriteAllText((Join-Path $path "nested\b_$i.bin"), ('b' * (200 * $i)))
        $sources += $path
    }

    # One damaged file: it must be skipped, the rest of the job must finish.
    $lockPath = Join-Path $sources[0] 'locked.bin'
    [System.IO.File]::WriteAllText($lockPath, 'locked')

    $form = New-CqForm
    $ui = $form.Tag
    $ui.Target.Text = $target
    $ui.Concurrency.Value = 4

    foreach ($source in $sources) {
        $added = Add-CqSourceRow -Ui $ui -Source $source -Target $target
        Assert-True $added "source added: $(Split-Path $source -Leaf)"
    }
    Assert-Equal $ui.Grid.Rows.Count 8 'eight jobs in the grid'
    Assert-Equal $ui.Threads.Value 4 'thread count defaults to four'

    $duplicate = Add-CqSourceRow -Ui $ui -Source $sources[0] -Target $target
    Assert-Equal $duplicate $false 'duplicate source is refused'

    $lock = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
    try {
        $runner = Start-CqQueueRun -Ui $ui
        $state = Wait-CqQueueRun -Runner $runner -Ui $ui -TimeoutSeconds 600
    }
    finally {
        $lock.Dispose()
    }

    Assert-Equal (@($state.Jobs | Where-Object { $_.Status -eq 'Done' }).Count) 7 'seven jobs finished cleanly'
    Assert-Equal (@($state.Jobs | Where-Object { $_.Status -eq 'DoneWithErrors' }).Count) 1 'one job reported the skipped file'
    Assert-True ((@($state.Jobs | Where-Object { $_.FilesFailed -gt 0 }).Count) -eq 1) 'exactly one job has failed files'

    $copiedFiles = 0
    for ($i = 1; $i -le 8; $i++) {
        if (Test-Path (Join-Path $target "a_$i.bin")) { $copiedFiles += 1 }
        if (Test-Path (Join-Path $target "nested\b_$i.bin")) { $copiedFiles += 1 }
    }
    Assert-Equal $copiedFiles 16 'every source was copied into the destination root'
    foreach ($job in $state.Jobs) {
        Assert-Equal $job.Destination $target 'the job copies into the destination root'
    }
    Assert-True (-not (Test-Path (Join-Path $target 'src_1'))) 'the source folder itself is not created'

    Assert-Equal $ui.Grid.Rows.Count 8 'grid still lists every job'
    $row = $ui.Grid.Rows[0]
    Assert-True ($row.Cells['Status'].Value -ne 'Pending') 'grid shows a real status'

    Write-Host 'one task with several source folders'
    $multiTarget = Join-Path $work 'multi_target'
    New-Item -ItemType Directory -Path $multiTarget -Force | Out-Null
    $multiForm = New-CqForm
    $multiUi = $multiForm.Tag
    $multiUi.Target.Text = $multiTarget
    $multiAdded = Add-CqSourceRow -Ui $multiUi -Source @($sources[0], $sources[1]) -Target $multiTarget
    Assert-Equal $multiAdded $true 'one task holds two source folders'
    Assert-Equal $multiUi.Grid.Rows.Count 1 'the two sources make a single row'
    $multiRunner = Start-CqQueueRun -Ui $multiUi
    $multiState = Wait-CqQueueRun -Runner $multiRunner -Ui $multiUi -TimeoutSeconds 600
    Assert-Equal (@($multiState.Jobs).Count) 1 'one job was queued'
    Assert-Equal $multiState.Jobs[0].Status 'Done' 'the multi source job finished'
    Assert-Equal (@($multiState.Jobs[0].Sources).Count) 2 'the job kept both source folders'
    Assert-True (Test-Path (Join-Path $multiTarget 'a_1.bin')) 'files of the first source landed in the destination'
    Assert-True (Test-Path (Join-Path $multiTarget 'a_2.bin')) 'files of the second source landed in the destination'
    Assert-True (-not (Test-Path (Join-Path $multiTarget 'src_1'))) 'no folder named after the source'
    $multiForm.Dispose()

    Write-Host 'each task keeps its own destination'
    $frozenTargetA = Join-Path $work 'frozen_target_a'
    $frozenTargetB = Join-Path $work 'frozen_target_b'
    $frozenSrcA = Join-Path $work 'frozen_src_a'
    $frozenSrcB = Join-Path $work 'frozen_src_b'
    foreach ($p in @($frozenTargetA, $frozenTargetB, $frozenSrcA, $frozenSrcB)) {
        New-Item -ItemType Directory -Path $p -Force | Out-Null
    }
    [System.IO.File]::WriteAllText((Join-Path $frozenSrcA 'only_a.bin'), 'aaa')
    [System.IO.File]::WriteAllText((Join-Path $frozenSrcB 'only_b.bin'), 'bbb')
    $frozenForm = New-CqForm
    $frozenUi = $frozenForm.Tag
    [void] (Add-CqSourceRow -Ui $frozenUi -Source $frozenSrcA -Target $frozenTargetA)
    [void] (Add-CqSourceRow -Ui $frozenUi -Source $frozenSrcB -Target $frozenTargetB)
    # Changing the destination box afterwards must not move the existing tasks.
    $frozenUi.Target.Text = $frozenTargetB
    $frozenRunner = Start-CqQueueRun -Ui $frozenUi
    $frozenState = Wait-CqQueueRun -Runner $frozenRunner -Ui $frozenUi -TimeoutSeconds 600
    Assert-Equal (@($frozenState.Jobs).Count) 2 'two tasks queued'
    Assert-Equal $frozenState.Jobs[0].Destination $frozenTargetA 'first task copied to its own target'
    Assert-Equal $frozenState.Jobs[1].Destination $frozenTargetB 'second task copied to its own target'
    Assert-True (Test-Path (Join-Path $frozenTargetA 'only_a.bin')) 'first task file is in the first target'
    Assert-True (Test-Path (Join-Path $frozenTargetB 'only_b.bin')) 'second task file is in the second target'
    $frozenForm.Dispose()

    $form.Dispose()
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "passed: $script:passed  failed: $script:failed"
if ($script:failed -gt 0) { exit 1 }
exit 0
