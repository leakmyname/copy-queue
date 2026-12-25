<#
End to end test that clicks the real buttons of the Chinese window.

It drives the window like a user would: sets the target, clicks the buttons
that add source rows, clicks Start, waits for the queue, then checks both the
copied files and what the grid says.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($env:OS -ne 'Windows_NT') { throw 'This test must run on Windows.' }

$root = Split-Path -Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'src/Gui.psm1') -Force

$work = Join-Path $env:TEMP ("cqclick_" + [guid]::NewGuid().ToString('N').Substring(0, 8))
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

try {
    $target = Join-Path $work '目标目录'
    New-Item -ItemType Directory -Path $target -Force | Out-Null

    $parent = Join-Path $work '卡片根目录'
    $sources = @()
    for ($i = 1; $i -le 8; $i++) {
        $path = Join-Path $parent "session_$i"
        New-Item -ItemType Directory -Path (Join-Path $path 'sub') -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $path "a_$i.bin"), ('a' * (100 * $i)))
        [System.IO.File]::WriteAllText((Join-Path $path "sub\b_$i.bin"), ('b' * (200 * $i)))
        $sources += $path
    }
    $lockedPath = Join-Path $sources[0] 'locked.bin'
    [System.IO.File]::WriteAllText($lockedPath, 'locked')

    $form = New-CqForm
    [void] (Initialize-CqWindow -Form $form)
    $form.Show()
    [System.Windows.Forms.Application]::DoEvents()
    $ui = $form.Tag

    $ui.Target.Text = $target
    $ui.Concurrency.Value = 4
    foreach ($source in $sources) {
        [void] (Add-CqSourceRow -Ui $ui -Source $source -Target $target)
    }
    Assert-Equal $ui.Grid.Rows.Count 8 '八行任务'

    $lock = [System.IO.File]::Open($lockedPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
    try {
        $ui.Start.PerformClick()
        $state = Wait-CqIdle -TimeoutSeconds 600
    Assert-True ($null -ne $state) '返回了任务状态'
    }
    finally {
        $lock.Dispose()
    }

    Assert-Equal (@($state.Jobs | Where-Object { $_.Status -eq 'Done' }).Count) 7 '七个任务干净完成'
    Assert-Equal (@($state.Jobs | Where-Object { $_.Status -eq 'DoneWithErrors' }).Count) 1 '一个任务跳过了坏文件'
    Assert-Equal (@($state.Jobs | Where-Object { $_.FilesFailed -gt 0 }).Count) 1 '只有一个任务有跳过文件'

    $copied = 0
    for ($i = 1; $i -le 8; $i++) {
        if (Test-Path (Join-Path $target "a_$i.bin")) { $copied += 1 }
        if (Test-Path (Join-Path $target "sub\b_$i.bin")) { $copied += 1 }
    }
    Assert-Equal $copied 16 '每个源目录的内容都复制到了目标目录'
    Assert-True (-not (Test-Path (Join-Path $target 'session_1'))) '没有多套一层源文件夹名字'

    Assert-Equal $ui.Start.Enabled $true '任务结束后开始按钮恢复可用'
    Assert-Equal $ui.Stop.Enabled $false '任务结束后停止按钮禁用'
    Assert-True ($ui.Log.Text -match '跳过文件') '日志记录了跳过的文件'
    Assert-True ($ui.Log.Text -match 'locked[.]bin') '日志里有坏文件的路径'

    $statusText = @($ui.Grid.Rows | ForEach-Object { $_.Cells['Status'].Value })
    Assert-True ($statusText -contains '已完成') '界面显示已完成'
    Assert-True ($statusText -contains '完成（有跳过文件）') '界面显示有跳过文件'

    $form.Dispose()
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "passed: $script:passed  failed: $script:failed"
if ($script:failed -gt 0) { exit 1 }
exit 0
