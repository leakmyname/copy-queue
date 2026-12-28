<#
GUI smoke test for Windows. It does not require an interactive desktop: the
window is only built and its controls are inspected. This catches broken
event handlers, missing imports and invalid form layouts over SSH.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($env:OS -ne 'Windows_NT') { throw 'This test must run on Windows.' }

$root = Split-Path -Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'src/Gui.psm1') -Force
# The GUI module re-imports the core module, so import it afterwards to make
# sure its commands are available in this session too.
Import-Module (Join-Path $root 'src/Core.psm1') -Force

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
    $srcA = Join-Path $work 'srcA'
    $srcB = Join-Path $work 'srcB'
    $srcC = Join-Path $work 'srcC'
    $target1 = Join-Path $work 'target1'
    $target2 = Join-Path $work 'target2'
    foreach ($path in @($srcA, $srcB, $srcC, $target1, $target2)) {
        New-Item -ItemType Directory -Path $path -Force | Out-Null
    }

    $form = New-CqForm
    $ui = $form.Tag

    Assert-Equal $form.Text 'CopyQueue 批量复制' 'window title'
    Assert-Equal $ui.Concurrency.Value 2 'default concurrency'
    Assert-Equal $ui.Threads.Value 4 'default threads'
    Assert-Equal ($ui.Grid.Columns.Count) 8 'job grid columns'
    Assert-Equal $ui.Start.Text '开始复制' 'start button'
    Assert-Equal $ui.Stop.Text '停止' 'stop button'
    Assert-Equal $ui.Add.Text '添加到列表' 'add button'
    Assert-Equal $ui.Clear.Text '清空列表' 'clear button'
    Assert-Equal $ui.Grid.Columns['Source'].HeaderText '源目录' 'source column header'
    Assert-Equal $ui.Grid.Columns['Status'].HeaderText '状态' 'status column header'
    Assert-True ($ui.Target.Width -gt 200) 'target path box wide enough'
    Assert-True ($ui.Source.Width -gt 200) 'source path box wide enough'
    Assert-True ($form.Width -ge 1000) 'window wide enough'
    Assert-True (-not $ui.ContainsKey('Verify')) 'no verification selector'
    Assert-True (-not $ui.ContainsKey('Retries')) 'no retry selector'
    Assert-True ($ui.ContainsKey('Threads')) 'thread selector restored'
    Assert-True (-not $ui.ContainsKey('AddList')) 'no batch paste button'
    Assert-True (-not $ui.ContainsKey('AddChildren')) 'no child-folder button'

    # 按钮文字要放得下：短文字、宽按钮。
    $buttons = @($ui.Add, $ui.Remove, $ui.Clear, $ui.Start, $ui.Stop, $ui.PickSource, $ui.PickTarget)
    foreach ($button in $buttons) {
        $size = [System.Windows.Forms.TextRenderer]::MeasureText($button.Text, $button.Font)
        Assert-True ($button.Width -ge ($size.Width + 24)) "button fits: $($button.Text)"
    }

    Write-Host 'native folder dialog'
    $multiOptions = [CopyQueue.NativeFolderDialog]::GetOptionBits($true)
    $singleOptions = [CopyQueue.NativeFolderDialog]::GetOptionBits($false)
    Assert-True (($multiOptions -band 0x20) -ne 0) 'native dialog picks folders'
    Assert-True (($multiOptions -band 0x200) -ne 0) 'native dialog allows multiple folders'
    Assert-True (($multiOptions -band 0x40) -ne 0) 'native dialog forces the filesystem'
    Assert-True (($singleOptions -band 0x20) -ne 0) 'single target dialog still picks folders'
    Assert-True (($singleOptions -band 0x200) -eq 0) 'single target dialog disables multiselect'

    Write-Host 'selecting sources does not add tasks'
    $selectForm = New-CqForm
    [void] (Initialize-CqWindow -Form $selectForm)
    $selectForm.Show()
    [System.Windows.Forms.Application]::DoEvents()
    $selectUi = $selectForm.Tag
    $count = Set-CqSourceSelection -Ui $selectUi -Path @($srcA, $srcB)
    Assert-Equal $count 2 'two folders selected'
    Assert-Equal $selectUi.Grid.Rows.Count 0 'selection is not added to the list automatically'
    Assert-Equal $selectUi.Source.Text "$srcA`r`n$srcB" 'both folders are shown in the source box'

    $selectUi.Add.PerformClick()
    Assert-Equal $selectUi.Grid.Rows.Count 0 'cannot add before a target folder is chosen'
    Assert-True ($selectUi.Log.Text -match '请先选择目标文件夹') 'missing target is explained'

    Write-Host 'task destination is frozen when added'
    $selectUi.Target.Text = $target1
    $selectUi.Add.PerformClick()
    Assert-Equal $selectUi.Grid.Rows.Count 1 'one task added for the selected folders'
    Assert-Equal (@($selectUi.Grid.Rows[0].Tag.Sources).Count) 2 'task keeps both source folders'
    Assert-Equal $selectUi.Grid.Rows[0].Cells['Destination'].Value $target1 'task shows the chosen target'

    # Changing the target box later must not change the existing task.
    $selectUi.Target.Text = $target2
    Assert-Equal $selectUi.Grid.Rows[0].Cells['Destination'].Value $target1 'existing task keeps its target'
    Assert-Equal $selectUi.Grid.Rows[0].Tag.DestinationRoot $target1 'existing task target is not rewritten'

    # Picking new folders again must not touch the existing task either.
    $count = Set-CqSourceSelection -Ui $selectUi -Path @($srcC)
    Assert-Equal $count 1 'new source selected'
    Assert-Equal $selectUi.Grid.Rows.Count 1 're-selecting does not add or remove tasks'
    Assert-Equal $selectUi.Grid.Rows[0].Cells['Destination'].Value $target1 're-selecting does not modify the old task'

    $selectUi.Add.PerformClick()
    Assert-Equal $selectUi.Grid.Rows.Count 2 'the new task is added with the new target'
    Assert-Equal $selectUi.Grid.Rows[1].Cells['Destination'].Value $target2 'new task uses the new target'
    Assert-Equal $selectUi.Grid.Rows[0].Cells['Destination'].Value $target1 'old task still keeps the old target'

    Write-Host 'duplicate sources'
    $duplicate = Add-CqSourceRow -Ui $selectUi -Source $srcA -Target $target2
    Assert-Equal $duplicate $false 'duplicate source is refused'
    Assert-Equal $selectUi.Grid.Rows.Count 2 'duplicate does not add a row'

    $selectForm.Close()
    $selectForm.Dispose()

    Write-Host 'multiple sources in one row'
    $multi = New-CqForm
    $multiUi = $multi.Tag
    $addedMulti = Add-CqSourceRow -Ui $multiUi -Source @($srcA, $srcB) -Target $target1
    Assert-Equal $addedMulti $true 'one task can hold several source folders'
    Assert-Equal $multiUi.Grid.Rows.Count 1 'several sources make one row'
    Assert-Equal $multiUi.Grid.Rows[0].Cells['Source'].Value "$srcA；$srcB" 'row shows all sources'
    Assert-Equal $multiUi.Grid.Rows[0].Cells['Destination'].Value $target1 'row has the destination'
    $multi.Dispose()

    Write-Host 'drive root destination'
    $driveJob = New-CqJob -Source 'E:\' -DestinationRoot 'N:\ces'
    Assert-Equal $driveJob.Destination 'N:\ces' 'drive root copies into the destination root'
    Assert-Equal $driveJob.Sources[0] 'E:\' 'drive root keeps its backslash'

    $form.Dispose()
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "passed: $script:passed  failed: $script:failed"
if ($script:failed -gt 0) { exit 1 }
exit 0
