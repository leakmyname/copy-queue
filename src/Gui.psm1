<#
CopyQueue GUI module.

Kept deliberately small: pick one or more source folders, pick a destination
folder, add the sources to the list, set concurrency and threads, press start.
Verification and retries use the defaults in Core.psm1.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

Import-Module (Join-Path $PSScriptRoot 'Core.psm1') -Force

function Format-CqBytes {
    param([long] $Bytes)
    if ($Bytes -le 0) { return '0 B' }
    $units = @('B', 'KB', 'MB', 'GB', 'TB')
    $value = [double] $Bytes
    $index = 0
    while ($value -ge 1024 -and $index -lt ($units.Count - 1)) {
        $value /= 1024
        $index += 1
    }
    if ($index -eq 0) { return "$($Bytes) B" }
    return ('{0:N1} {1}' -f $value, $units[$index])
}

function New-CqGrid {
    param(
        [System.Windows.Forms.DataGridView] $Grid,
        [object] $Columns
    )
    $Grid.AutoGenerateColumns = $false
    $Grid.AllowUserToAddRows = $false
    $Grid.AllowUserToDeleteRows = $false
    $Grid.AllowUserToResizeRows = $false
    $Grid.SelectionMode = 'FullRowSelect'
    $Grid.MultiSelect = $false
    $Grid.RowHeadersVisible = $false
    $pairs = @()
    if ($Columns -is [System.Collections.IDictionary]) {
        foreach ($key in $Columns.Keys) { $pairs += ,@($key, $Columns[$key]) }
    }
    else {
        foreach ($name in @($Columns)) { $pairs += ,@($name, $name) }
    }
    foreach ($pair in $pairs) {
        $name = [string] $pair[0]
        $column = [System.Windows.Forms.DataGridViewTextBoxColumn]::new()
        $column.Name = $name
        $column.HeaderText = [string] $pair[1]
        $column.ReadOnly = $true
        $column.SortMode = 'NotSortable'
        $column.Width = 100
        [void] $Grid.Columns.Add($column)
    }
}

function Format-CqStatus {
    param([string] $Status)
    switch ($Status) {
        'Pending'         { return '等待中' }
        'Claimed'         { return '已分配' }
        'Scanning'        { return '统计中' }
        'Running'         { return '复制中' }
        'Done'            { return '已完成' }
        'DoneWithErrors'  { return '完成（有跳过文件）' }
        'Failed'          { return '失败' }
        'Cancelled'       { return '已取消' }
        default          { return $Status }
    }
}

function Format-CqMessage {
    param([object] $Job)
    if ($Job.Reason) { return $Job.Reason }
    if ($Job.FilesFailed -gt 0) {
        return "跳过 $($Job.FilesFailed) 个坏文件，其余已复制完成"
    }
    switch ($Job.Status) {
        'Pending'   { return '排队等待' }
        'Claimed'   { return '已分配到工作线程' }
        'Scanning'  { return '正在统计文件数量' }
        'Running'   { return '正在复制' }
        'Done'      { return '全部完成' }
        'Failed'    { return '任务失败' }
        'Cancelled' { return '已被取消' }
        default     { return '' }
    }
}

function Get-CqCheckedFolderPaths {
    <#
    .SYNOPSIS
    Returns the checked folders in a source picker tree, keeping only the
    outermost paths when both a folder and one of its children are checked.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Windows.Forms.TreeView] $Tree)

    $selected = New-Object System.Collections.ArrayList
    $stack = New-Object System.Collections.Stack
    foreach ($node in $Tree.Nodes) { $stack.Push($node) }
    while ($stack.Count -gt 0) {
        $node = $stack.Pop()
        if ($node.Checked -and $node.Tag) {
            [void] $selected.Add((ConvertTo-CqPath ([string] $node.Tag)))
        }
        foreach ($child in $node.Nodes) { $stack.Push($child) }
    }

    $ordered = @($selected | Sort-Object { $_.Length })
    $paths = New-Object System.Collections.ArrayList
    foreach ($path in $ordered) {
        $covered = $false
        foreach ($kept in $paths) {
            $prefix = ([string] $kept).TrimEnd('\', '/') + '\'
            if ($path.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                $covered = $true
                break
            }
        }
        if (-not $covered) { [void] $paths.Add($path) }
    }
    return @($paths)
}

function New-CqSourcePicker {
    <#
    .SYNOPSIS
    Builds a Chinese folder tree with check boxes. It lets one browse action
    select several source folders without introducing batch-path input.
    #>
    [CmdletBinding()]
    param()

    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Text = '选择源文件夹（可多选）'
    $dialog.Size = New-Object System.Drawing.Size(560, 520)
    $dialog.StartPosition = 'CenterParent'
    $dialog.MinimizeBox = $false
    $dialog.MaximizeBox = $false
    $dialog.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

    $tree = New-Object System.Windows.Forms.TreeView
    $tree.Dock = 'Fill'
    $tree.CheckBoxes = $true
    $tree.ShowLines = $true
    $tree.ShowPlusMinus = $true
    $tree.ShowRootLines = $true
    $tree.HideSelection = $false
    $tree.FullRowSelect = $true
    $dialog.Controls.Add($tree)

    foreach ($drive in [System.IO.DriveInfo]::GetDrives()) {
        if (-not $drive.IsReady) { continue }
        $node = New-Object System.Windows.Forms.TreeNode($drive.Name)
        $node.Tag = $drive.RootDirectory.FullName
        $placeholder = New-Object System.Windows.Forms.TreeNode('...')
        $placeholder.Name = 'cq-placeholder'
        [void] $node.Nodes.Add($placeholder)
        [void] $tree.Nodes.Add($node)
    }

    $tree.Add_BeforeExpand({
        $node = $_.Node
        if ($node.Nodes.Count -eq 1 -and $node.Nodes[0].Name -eq 'cq-placeholder') {
            $node.Nodes.Clear()
            try {
                $directories = @([System.IO.Directory]::GetDirectories([string] $node.Tag) | Sort-Object)
            }
            catch {
                $directories = @()
            }
            foreach ($directory in $directories) {
                $child = New-Object System.Windows.Forms.TreeNode([System.IO.Path]::GetFileName($directory))
                $child.Tag = $directory
                $placeholder = New-Object System.Windows.Forms.TreeNode('...')
                $placeholder.Name = 'cq-placeholder'
                [void] $child.Nodes.Add($placeholder)
                [void] $node.Nodes.Add($child)
            }
        }
    })

    $bottom = New-Object System.Windows.Forms.Panel
    $bottom.Dock = 'Bottom'
    $bottom.Height = 48
    $dialog.Controls.Add($bottom)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = '取消'
    $btnCancel.Size = New-Object System.Drawing.Size(88, 30)
    $btnCancel.Location = New-Object System.Drawing.Point(374, 9)
    $btnCancel.Anchor = 'Top,Right'
    $bottom.Controls.Add($btnCancel)

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = '确定'
    $btnOk.Size = New-Object System.Drawing.Size(80, 30)
    $btnOk.Location = New-Object System.Drawing.Point(468, 9)
    $btnOk.Anchor = 'Top,Right'
    $bottom.Controls.Add($btnOk)

    $dialog.AcceptButton = $btnOk
    $dialog.CancelButton = $btnCancel
    $dialog.Tag = @{
        Tree     = $tree
        Selected = @()
    }

    $btnOk.Add_Click({
        $form = $this.FindForm()
        $selection = @(Get-CqCheckedFolderPaths -Tree $form.Tag.Tree)
        if ($selection.Count -eq 0) {
            [void] [System.Windows.Forms.MessageBox]::Show(
                '请至少勾选一个文件夹。',
                '选择源文件夹',
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Information
            )
            return
        }
        $form.Tag.Selected = $selection
        $form.DialogResult = [System.Windows.Forms.DialogResult]::OK
    })

    $btnCancel.Add_Click({
        $this.FindForm().DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    })

    return $dialog
}

function Show-CqSourcePicker {
    [CmdletBinding()]
    param()

    $dialog = New-CqSourcePicker
    try {
        if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            return @($dialog.Tag.Selected)
        }
        return @()
    }
    finally {
        $dialog.Dispose()
    }
}

function New-CqForm {
    <#
    .SYNOPSIS
    Builds the CopyQueue window and returns it without showing it.
    #>
    [CmdletBinding()]
    param([string] $Title = 'CopyQueue 批量复制')

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $Title
    $form.Size = New-Object System.Drawing.Size(1040, 640)
    $form.StartPosition = 'CenterScreen'
    $form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

    $middle = New-Object System.Windows.Forms.Panel
    $middle.Dock = 'Fill'
    $form.Controls.Add($middle)

    $top = New-Object System.Windows.Forms.Panel
    $top.Dock = 'Top'
    $top.Height = 126
    $form.Controls.Add($top)

    # --- 源文件夹 ------------------------------------------------------------
    $lblSource = New-Object System.Windows.Forms.Label
    $lblSource.Text = '源文件夹'
    $lblSource.AutoSize = $false
    $lblSource.Size = New-Object System.Drawing.Size(72, 22)
    $lblSource.Location = New-Object System.Drawing.Point(10, 14)
    $lblSource.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
    $top.Controls.Add($lblSource)

    $txtSource = New-Object System.Windows.Forms.TextBox
    $txtSource.Location = New-Object System.Drawing.Point(88, 12)
    $txtSource.Size = New-Object System.Drawing.Size(560, 24)
    $txtSource.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $txtSource.BackColor = [System.Drawing.Color]::White
    $top.Controls.Add($txtSource)

    $btnPickSource = New-Object System.Windows.Forms.Button
    $btnPickSource.Text = '浏览...'
    $btnPickSource.Location = New-Object System.Drawing.Point(654, 10)
    $btnPickSource.Size = New-Object System.Drawing.Size(86, 28)
    $top.Controls.Add($btnPickSource)

    # --- 目标文件夹 ----------------------------------------------------------
    $lblTarget = New-Object System.Windows.Forms.Label
    $lblTarget.Text = '目标文件夹'
    $lblTarget.AutoSize = $false
    $lblTarget.Size = New-Object System.Drawing.Size(72, 22)
    $lblTarget.Location = New-Object System.Drawing.Point(10, 50)
    $lblTarget.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
    $top.Controls.Add($lblTarget)

    $txtTarget = New-Object System.Windows.Forms.TextBox
    $txtTarget.Location = New-Object System.Drawing.Point(88, 48)
    $txtTarget.Size = New-Object System.Drawing.Size(560, 24)
    $txtTarget.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $txtTarget.BackColor = [System.Drawing.Color]::White
    $top.Controls.Add($txtTarget)

    $btnPickTarget = New-Object System.Windows.Forms.Button
    $btnPickTarget.Text = '浏览...'
    $btnPickTarget.Location = New-Object System.Drawing.Point(654, 46)
    $btnPickTarget.Size = New-Object System.Drawing.Size(86, 28)
    $top.Controls.Add($btnPickTarget)

    # --- 操作按钮 ------------------------------------------------------------
    $btnAdd = New-Object System.Windows.Forms.Button
    $btnAdd.Text = '添加到列表'
    $btnAdd.Location = New-Object System.Drawing.Point(88, 86)
    $btnAdd.Size = New-Object System.Drawing.Size(110, 30)
    $top.Controls.Add($btnAdd)

    $lblConc = New-Object System.Windows.Forms.Label
    $lblConc.Text = '同时复制任务数'
    $lblConc.AutoSize = $false
    $lblConc.Size = New-Object System.Drawing.Size(100, 22)
    $lblConc.Location = New-Object System.Drawing.Point(216, 90)
    $lblConc.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
    $top.Controls.Add($lblConc)

    $numConcurrency = New-Object System.Windows.Forms.NumericUpDown
    $numConcurrency.Minimum = 1
    $numConcurrency.Maximum = 16
    $numConcurrency.Value = 2
    $numConcurrency.Location = New-Object System.Drawing.Point(322, 88)
    $numConcurrency.Size = New-Object System.Drawing.Size(64, 24)
    $top.Controls.Add($numConcurrency)

    $lblThreads = New-Object System.Windows.Forms.Label
    $lblThreads.Text = '线程数'
    $lblThreads.AutoSize = $false
    $lblThreads.Size = New-Object System.Drawing.Size(56, 22)
    $lblThreads.Location = New-Object System.Drawing.Point(398, 90)
    $lblThreads.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
    $top.Controls.Add($lblThreads)

    $numThreads = New-Object System.Windows.Forms.NumericUpDown
    $numThreads.Minimum = 1
    $numThreads.Maximum = 64
    $numThreads.Value = 4
    $numThreads.Location = New-Object System.Drawing.Point(460, 88)
    $numThreads.Size = New-Object System.Drawing.Size(58, 24)
    $top.Controls.Add($numThreads)

    $btnStart = New-Object System.Windows.Forms.Button
    $btnStart.Text = '开始复制'
    $btnStart.Location = New-Object System.Drawing.Point(528, 86)
    $btnStart.Size = New-Object System.Drawing.Size(110, 30)
    $top.Controls.Add($btnStart)

    $btnStop = New-Object System.Windows.Forms.Button
    $btnStop.Text = '停止'
    $btnStop.Location = New-Object System.Drawing.Point(646, 86)
    $btnStop.Size = New-Object System.Drawing.Size(90, 30)
    $btnStop.Enabled = $false
    $top.Controls.Add($btnStop)

    $btnClear = New-Object System.Windows.Forms.Button
    $btnClear.Text = '清空列表'
    $btnClear.Location = New-Object System.Drawing.Point(744, 86)
    $btnClear.Size = New-Object System.Drawing.Size(110, 30)
    $top.Controls.Add($btnClear)

    $btnRemove = New-Object System.Windows.Forms.Button
    $btnRemove.Text = '移除选中'
    $btnRemove.Location = New-Object System.Drawing.Point(862, 86)
    $btnRemove.Size = New-Object System.Drawing.Size(110, 30)
    $top.Controls.Add($btnRemove)

    # --- 任务列表 ------------------------------------------------------------
    $grid = New-Object System.Windows.Forms.DataGridView
    $grid.Dock = 'Fill'
    New-CqGrid -Grid $grid -Columns ([ordered]@{
        Source      = '源目录'
        Destination = '目标位置'
        Status      = '状态'
        Progress    = '进度'
        Copied      = '已复制'
        Files       = '文件数'
        Failed      = '跳过'
        Message     = '说明'
    })
    $grid.Columns['Source'].Width = 220
    $grid.Columns['Destination'].Width = 200
    $grid.Columns['Status'].Width = 110
    $grid.Columns['Progress'].Width = 70
    $grid.Columns['Copied'].Width = 90
    $grid.Columns['Files'].Width = 90
    $grid.Columns['Failed'].Width = 55
    $grid.Columns['Message'].Width = 240
    $middle.Controls.Add($grid)

    $bottom = New-Object System.Windows.Forms.Panel
    $bottom.Dock = 'Bottom'
    $bottom.Height = 140
    $middle.Controls.Add($bottom)

    $log = New-Object System.Windows.Forms.TextBox
    $log.Dock = 'Fill'
    $log.Multiline = $true
    $log.ReadOnly = $true
    $log.ScrollBars = 'Vertical'
    $log.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $bottom.Controls.Add($log)

    $form.Tag = @{
        Source      = $txtSource
        Target      = $txtTarget
        Concurrency = $numConcurrency
        Threads     = $numThreads
        Grid        = $grid
        Log         = $log
        Add         = $btnAdd
        Remove      = $btnRemove
        Clear       = $btnClear
        PickSource  = $btnPickSource
        PickTarget  = $btnPickTarget
        Start       = $btnStart
        Stop        = $btnStop
    }

    return $form
}

function Add-CqSourceRow {
    <#
    .SYNOPSIS
    Adds one job to the list. A job can carry several source folders; they
    are all copied into the same destination. Target may be empty while the
    user is still picking folders.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Ui,
        [Parameter(Mandatory)] [string[]] $Source,
        [AllowNull()] [AllowEmptyString()] [string] $Target = ''
    )

    $sources = @()
    $seen = @{}
    foreach ($item in @($Source)) {
        if ($null -eq $item) { continue }
        $value = ConvertTo-CqPath ([string] $item)
        if ([string]::IsNullOrWhiteSpace($value)) { continue }
        $key = $value.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $sources += $value
    }
    if ($sources.Count -eq 0) { return $false }
    if ($null -eq $Target) { $Target = '' }

    $existing = @{}
    foreach ($row in $Ui.Grid.Rows) {
        if (-not $row.Tag) { continue }
        foreach ($path in @($row.Tag.Sources)) {
            $existing[$path.ToLowerInvariant()] = $true
        }
    }
    foreach ($source in $sources) {
        if ($existing.ContainsKey($source.ToLowerInvariant())) { return $false }
    }

    $preview = New-CqJob -Source $sources -DestinationRoot $Target
    $index = $Ui.Grid.Rows.Add()
    $row = $Ui.Grid.Rows[$index]
    $row.Tag = $preview
    $row.Cells['Source'].Value = ($sources -join '；')
    $row.Cells['Destination'].Value = $preview.Destination
    $row.Cells['Status'].Value = Format-CqStatus 'Pending'
    return $true
}

function Update-CqGrid {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [object] $Ui)

    foreach ($row in $Ui.Grid.Rows) {
        $job = $row.Tag
        if (-not $job) { continue }

        $terminal = $job.Status -in @('Done', 'DoneWithErrors', 'Failed', 'Cancelled')
        $bytes = if ($terminal) { $job.BytesCopied } else { $job.BytesProcessed }
        $files = if ($terminal) { $job.FilesCopied } else { $job.FilesProcessed }
        $percent = 0
        if ($job.BytesTotal -gt 0) {
            $percent = [math]::Min(100, [math]::Floor(100 * $bytes / $job.BytesTotal))
        if ($terminal -and $job.Status -eq 'Done') { $percent = 100 }
        }
        $row.Cells['Status'].Value = Format-CqStatus $job.Status
        $row.Cells['Progress'].Value = "$percent%"
        $row.Cells['Copied'].Value = Format-CqBytes $bytes
        $row.Cells['Files'].Value = "$files / $($job.FilesTotal)"
        $row.Cells['Failed'].Value = $job.FilesFailed
        $row.Cells['Message'].Value = Format-CqMessage $job

        if ($job.FailedFiles.Count -gt $job.LoggedFailures) {
            for ($i = $job.LoggedFailures; $i -lt $job.FailedFiles.Count; $i++) {
                $Ui.Log.AppendText("跳过文件：$($job.FailedFiles[$i])`r`n")
            }
            $job.LoggedFailures = $job.FailedFiles.Count
        }
        if ($terminal -and -not $job.LoggedTerminal) {
            $Ui.Log.AppendText("任务 $($job.Source)：$(Format-CqStatus $job.Status)，$(Format-CqMessage $job)`r`n")
            $job.LoggedTerminal = $true
        }
    }
}

function Start-CqQueueRun {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Ui,
        [string] $RobocopyPath
    )

    $target = $Ui.Target.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($target)) {
        throw '请先选择目标文件夹。'
    }

    $tasks = @($Ui.Grid.Rows | Where-Object { $_.Tag } | ForEach-Object { $_.Tag })
    if ($tasks.Count -eq 0) {
        throw '请先添加要复制的源文件夹。'
    }

    # 校验和重试使用默认值；线程数取界面设置。
    $options = New-CqOptions
    $options.Threads = [int] $Ui.Threads.Value

    $state = New-CqState
    $id = 0
    foreach ($task in $tasks) {
        $id += 1
        $job = New-CqJob -Id $id -Source $task.Sources -DestinationRoot $target -Options $options
        [void] $state.Jobs.Add($job)
    }

    $Ui.Grid.Rows.Clear()
    foreach ($job in $state.Jobs) {
        $index = $Ui.Grid.Rows.Add()
        $row = $Ui.Grid.Rows[$index]
        $row.Tag = $job
        $row.Cells['Source'].Value = (@($job.Sources) -join '；')
        $row.Cells['Destination'].Value = $job.Destination
        $row.Cells['Status'].Value = Format-CqStatus 'Pending'
    }

    $script = {
        param($state, $concurrency, $robocopyPath, $modulePath)
        Import-Module $modulePath -Force -ErrorAction Stop
        Start-CqScheduler -State $state -Concurrency $concurrency -RobocopyPath $robocopyPath | Out-Null
    }

    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $runspace
    [void] $ps.AddScript($script.ToString())
    [void] $ps.AddArgument($state)
    [void] $ps.AddArgument([int] $Ui.Concurrency.Value)
    [void] $ps.AddArgument($RobocopyPath)
    [void] $ps.AddArgument((Join-Path $PSScriptRoot 'Core.psm1'))
    $handle = $ps.BeginInvoke()

    return [pscustomobject]@{
        State      = $state
        PowerShell = $ps
        Runspace   = $runspace
        Handle     = $handle
    }
}

function Wait-CqQueueRun {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Runner,
        [object] $Ui,
        [int] $TimeoutSeconds = 3600
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while (-not $Runner.Handle.IsCompleted) {
        if ($Ui) { Update-CqGrid -Ui $Ui }
        if ((Get-Date) -gt $deadline) {
            Stop-CqQueue -State $Runner.State
            throw "queue run did not finish within $TimeoutSeconds seconds"
        }
        Start-Sleep -Milliseconds 200
    }

    try {
        $Runner.PowerShell.EndInvoke($Runner.Handle)
    }
    finally {
        $Runner.PowerShell.Dispose()
        $Runner.Runspace.Close()
        $Runner.Runspace.Dispose()
    }

    if ($Ui) { Update-CqGrid -Ui $Ui }
    return $Runner.State
}

function Initialize-CqWindow {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Windows.Forms.Form] $Form)

    $ui = $Form.Tag
    $global:CqUi = $ui
    $global:CqState = $null
    $global:CqRunner = $null
    $global:CqTimer = $null

    $ui.PickSource.Add_Click({
        $ui = $global:CqUi
        $paths = @(Show-CqSourcePicker)
        if ($paths.Count -eq 0) { return }
        # All picked folders become one task: they are copied into the same
        # destination folder.
        if (Add-CqSourceRow -Ui $ui -Source $paths -Target $ui.Target.Text.Trim()) {
            $ui.Source.Text = ''
            $ui.Log.AppendText("已添加一个任务，包含 $($paths.Count) 个源文件夹。`r`n")
        }
        else {
            $ui.Log.AppendText("这些源文件夹已经在列表里了。`r`n")
        }
    })

    $ui.PickTarget.Add_Click({
        $ui = $global:CqUi
        $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
        $dialog.Description = '选择目标文件夹'
        if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $ui.Target.Text = $dialog.SelectedPath
        }
    })

    $ui.Add.Add_Click({
        $ui = $global:CqUi
        $source = $ui.Source.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($source)) {
            $ui.Log.AppendText("请先选择源文件夹。`r`n")
            return
        }
        if (-not (Test-Path -LiteralPath $source -PathType Container)) {
            $ui.Log.AppendText("源文件夹不存在：$source`r`n")
            return
        }
        if (Add-CqSourceRow -Ui $ui -Source $source -Target $ui.Target.Text.Trim()) {
            $ui.Source.Text = ''
        }
        else {
            $ui.Log.AppendText("这个源文件夹已经在列表里了：$source`r`n")
        }
    })

    $ui.Remove.Add_Click({
        $ui = $global:CqUi
        if ($ui.Grid.SelectedRows.Count -gt 0) {
            $ui.Grid.Rows.Remove($ui.Grid.SelectedRows[0])
        }
    })

    $ui.Clear.Add_Click({
        $ui = $global:CqUi
        $ui.Grid.Rows.Clear()
    })

    $ui.Target.Add_TextChanged({
        $ui = $global:CqUi
        $target = $ui.Target.Text.Trim()
        foreach ($row in $ui.Grid.Rows) {
            if (-not $row.Tag) { continue }
            $job = New-CqJob -Source $row.Tag.Sources -DestinationRoot $target
            $row.Tag = $job
            $row.Cells['Destination'].Value = $job.Destination
        }
    })

    $ui.Start.Add_Click({
        $ui = $global:CqUi
        if ($global:CqRunner) { return }
        try {
            $global:CqRunner = Start-CqQueueRun -Ui $ui
        }
        catch {
            $message = $_.Exception.Message
            $ui.Log.AppendText("无法开始：$message`r`n")
            if ([Environment]::UserInteractive) {
                [System.Windows.Forms.MessageBox]::Show($message, 'CopyQueue 批量复制') | Out-Null
            }
            return
        }
        $global:CqState = $global:CqRunner.State
        $ui.Start.Enabled = $false
        $ui.Stop.Enabled = $true

        if (-not $global:CqTimer) {
            $global:CqTimer = New-Object System.Windows.Forms.Timer
            $global:CqTimer.Interval = 400
            $global:CqTimer.Add_Tick({
                $ui = $global:CqUi
                if ($global:CqRunner) {
                    if ($global:CqRunner.Handle.IsCompleted) {
                        try {
                            $global:CqRunner.PowerShell.EndInvoke($global:CqRunner.Handle)
                        }
                        finally {
                            $global:CqRunner.PowerShell.Dispose()
                            $global:CqRunner.Runspace.Close()
                            $global:CqRunner.Runspace.Dispose()
                        }
                        $global:CqRunner = $null
                        $ui.Start.Enabled = $true
                        $ui.Stop.Enabled = $false
                    }
                }
                Update-CqGrid -Ui $ui
            })
            $global:CqTimer.Start()
        }
    })

    $ui.Stop.Add_Click({
        $ui = $global:CqUi
        if ($global:CqState) {
            Stop-CqQueue -State $global:CqState
        }
    })

    $Form.Add_FormClosing({
        if ($global:CqState) {
            Stop-CqQueue -State $global:CqState
        }
        if ($global:CqTimer) { $global:CqTimer.Stop() }
    })

    return $Form
}

function Wait-CqIdle {
    [CmdletBinding()]
    param([int] $TimeoutSeconds = 3600)

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($global:CqRunner) {
        if ((Get-Date) -gt $deadline) {
            if ($global:CqState) { Stop-CqQueue -State $global:CqState }
            throw "queue run did not finish within $TimeoutSeconds seconds"
        }
        if ($global:CqRunner.Handle.IsCompleted) {
            try {
                $global:CqRunner.PowerShell.EndInvoke($global:CqRunner.Handle)
            }
            finally {
                $global:CqRunner.PowerShell.Dispose()
                $global:CqRunner.Runspace.Close()
                $global:CqRunner.Runspace.Dispose()
            }
            $global:CqRunner = $null
            if ($global:CqUi) {
                $global:CqUi.Start.Enabled = $true
                $global:CqUi.Stop.Enabled = $false
            }
        }
        if ($global:CqUi) { Update-CqGrid -Ui $global:CqUi }
        Start-Sleep -Milliseconds 200
    }
    if ($global:CqUi) { Update-CqGrid -Ui $global:CqUi }
    return $global:CqState
}

function Start-CqGui {
    [CmdletBinding()]
    param()

    $form = New-CqForm
    [void] (Initialize-CqWindow -Form $form)
    [System.Windows.Forms.Application]::Run($form)
}

Export-ModuleMember -Function @(
    'Format-CqBytes'
    'New-CqGrid'
    'Get-CqCheckedFolderPaths'
    'New-CqSourcePicker'
    'Show-CqSourcePicker'
    'New-CqForm'
    'Add-CqSourceRow'
    'Update-CqGrid'
    'Start-CqQueueRun'
    'Wait-CqQueueRun'
    'Initialize-CqWindow'
    'Wait-CqIdle'
    'Start-CqGui'
)
