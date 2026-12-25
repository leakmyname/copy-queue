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

# 目标文件夹还没选时，添加源目录不能报错。
$empty = New-CqForm
$emptyUi = $empty.Tag
$added = Add-CqSourceRow -Ui $emptyUi -Source 'C:\src\A' -Target ''
Assert-Equal $added $true 'source added without a destination'
Assert-Equal $emptyUi.Grid.Rows.Count 1 'row present'
Assert-Equal $emptyUi.Grid.Rows[0].Cells['Destination'].Value '' 'no destination yet'
$empty.Dispose()

$picker = New-CqSourcePicker
$pickerTree = $picker.Tag.Tree
Assert-True ($pickerTree.CheckBoxes) 'source picker allows selecting several folders'
Assert-True ($pickerTree.Nodes.Count -ge 1) 'source picker lists drives'
$pickerRoot = $pickerTree.Nodes[0]
$pickerRoot.Expand()
[System.Windows.Forms.Application]::DoEvents()
Assert-True ($pickerRoot.Nodes.Count -ge 0) 'expanding a drive does not fail'
$picker.Dispose()

$checkTree = New-Object System.Windows.Forms.TreeView
foreach ($pair in @(
    @('E:\', $true),
    @('E:\data', $true),
    @('D:\', $true),
    @('D:\other', $false)
)) {
    $node = New-Object System.Windows.Forms.TreeNode($pair[0])
    $node.Tag = $pair[0]
    $node.Checked = [bool]$pair[1]
    [void]$checkTree.Nodes.Add($node)
}
$checkedPaths = @(Get-CqCheckedFolderPaths -Tree $checkTree)
Assert-Equal $checkedPaths.Count 2 'only the outermost checked folders are used'
Assert-True ($checkedPaths -contains 'E:\') 'checked drive root kept'
Assert-True ($checkedPaths -contains 'D:\') 'checked folder kept'
$checkTree.Dispose()

$multi = New-CqForm
$multiUi = $multi.Tag
$addedMulti = Add-CqSourceRow -Ui $multiUi -Source @('C:\src\A', 'C:\src\B') -Target ''
Assert-Equal $addedMulti $true 'one task can hold several source folders'
Assert-Equal $multiUi.Grid.Rows.Count 1 'several sources make one row'
Assert-Equal $multiUi.Grid.Rows[0].Cells['Source'].Value 'C:\src\A；C:\src\B' 'row shows all sources'
$multi.Dispose()

$driveJob = New-CqJob -Source 'E:\' -DestinationRoot 'N:\ces'
Assert-Equal $driveJob.Destination 'N:\ces' 'drive root copies into the destination root'
Assert-Equal $driveJob.Sources[0] 'E:\' 'drive root keeps its backslash'

$form.Dispose()

Write-Host ''
Write-Host "passed: $script:passed  failed: $script:failed"
if ($script:failed -gt 0) { exit 1 }
exit 0
