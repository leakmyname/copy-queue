<#
CopyQueue GUI module.

Kept deliberately small: pick one or more source folders with the Windows
folder dialog, pick a destination folder, add the sources to the list, set
concurrency and threads, press start. Verification and retries use the
defaults in Core.psm1.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

Import-Module (Join-Path $PSScriptRoot 'Core.psm1') -Force

if (-not ('CopyQueue.NativeFolderDialog' -as [type])) {
    <#
    The .NET Framework FolderBrowserDialog cannot select several folders.
    This uses the shell's IFileOpenDialog directly, which is the same dialog
    Explorer shows. The thread must be an STA thread; the GUI already is one.
    #>
    Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace CopyQueue
{
    public static class NativeFolderDialog
    {
        [Flags]
        private enum FileOpenDialogOptions : uint
        {
            PickFolders       = 0x20,
            ForceFileSystem   = 0x40,
            AllowMultiSelect  = 0x200,
            PathMustExist     = 0x800,
            NoChangeDir       = 0x8,
        }

        [ComImport]
        [Guid("DC1C5A9C-E88A-4DDE-A5A1-60F82A20AEF7")]
        private class FileOpenDialog { }

        [ComImport]
        [Guid("D57C7288-D4AD-4768-BE02-9D969532D960")]
        [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IFileOpenDialog
        {
            // IFileDialog methods, in exact vtable order.
            [PreserveSig]
            int Show(IntPtr parent);
            void SetFileTypes(uint cFileTypes, IntPtr rgFilterSpec);
            void SetFileTypeIndex(uint iFileType);
            void GetFileTypeIndex(out uint piFileType);
            void Advise(IntPtr pfde, out uint pdwCookie);
            void Unadvise(uint dwCookie);
            void SetOptions(FileOpenDialogOptions fos);
            void GetOptions(out FileOpenDialogOptions pfos);
            void SetDefaultFolder(IShellItem psi);
            void SetFolder(IShellItem psi);
            void GetFolder(out IShellItem ppsi);
            void GetCurrentSelection(out IShellItem ppsi);
            void SetFileName([MarshalAs(UnmanagedType.LPWStr)] string pszName);
            void GetFileName([MarshalAs(UnmanagedType.LPWStr)] out string pszName);
            void SetTitle([MarshalAs(UnmanagedType.LPWStr)] string pszTitle);
            void SetOkButtonLabel([MarshalAs(UnmanagedType.LPWStr)] string pszText);
            void SetFileNameLabel([MarshalAs(UnmanagedType.LPWStr)] string pszLabel);
            void GetResult(out IShellItem ppsi);
            void AddPlace(IShellItem psi, int fdap);
            void SetDefaultExtension([MarshalAs(UnmanagedType.LPWStr)] string pszDefaultExtension);
            void Close(int hr);
            void SetClientGuid(ref Guid guid);
            void ClearClientData();
            void SetFilter(IntPtr pFilter);

            // IFileOpenDialog methods.
            void GetResults(out IShellItemArray ppenum);
            void GetSelectedItems(out IShellItemArray ppsai);
        }

        [ComImport]
        [Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE")]
        [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IShellItem
        {
            void BindToHandler(IntPtr pbc, ref Guid rbhid, ref Guid riid, out IntPtr ppvOut);
            void GetParent(out IShellItem ppsi);
            void GetDisplayName(uint sigdnName, out IntPtr ppszName);
            void GetAttributes(uint sfgaoMask, out uint psfgaoAttribs);
            void Compare(IShellItem psi, uint hint, out int piOrder);
        }

        [ComImport]
        [Guid("B63EA76D-1F85-456F-A19C-48159EFA858B")]
        [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IShellItemArray
        {
            void BindToHandler(IntPtr pbc, ref Guid rbhid, ref Guid riid, out IntPtr ppvOut);
            void GetPropertyStore(int flags, ref Guid riid, out IntPtr ppv);
            void GetPropertyDescriptionList(ref Guid keyType, ref Guid riid, out IntPtr ppv);
            void GetAttributes(int dwAttribFlags, uint sfgaoMask, out uint psfgaoAttribs);
            void GetCount(out uint pdwNumItems);
            void GetItemAt(uint dwIndex, out IShellItem ppsi);
            void EnumItems(out IntPtr ppenumShellItems);
        }

        private static FileOpenDialogOptions GetOptionBitsCore(bool multiple)
        {
            FileOpenDialogOptions options = 0;
            options |= FileOpenDialogOptions.ForceFileSystem
                    | FileOpenDialogOptions.PathMustExist
                    | FileOpenDialogOptions.PickFolders
                    | FileOpenDialogOptions.NoChangeDir;
            if (multiple)
            {
                options |= FileOpenDialogOptions.AllowMultiSelect;
            }
            return options;
        }

        public static uint GetOptionBits(bool multiple)
        {
            return (uint)GetOptionBitsCore(multiple);
        }

        private static IFileOpenDialog CreateDialog(string title, bool multiple)
        {
            IFileOpenDialog dialog = (IFileOpenDialog)new FileOpenDialog();
            dialog.SetTitle(title);

            FileOpenDialogOptions options;
            dialog.GetOptions(out options);
            options |= GetOptionBitsCore(multiple);
            dialog.SetOptions(options);
            return dialog;
        }

        public static string[] Pick(string title, bool multiple, IntPtr owner)
        {
            IFileOpenDialog dialog = null;
            try
            {
                dialog = CreateDialog(title, multiple);

                int hr = dialog.Show(owner);
                if (hr != 0)
                {
                    // ERROR_CANCELLED: the user closed the dialog.
                    if (hr == unchecked((int)0x800704C7)) { return null; }
                    throw new COMException("IFileOpenDialog.Show failed", hr);
                }

                IShellItemArray items;
                dialog.GetResults(out items);
                List<string> paths = new List<string>();
                uint count;
                items.GetCount(out count);
                for (uint i = 0; i < count; i++)
                {
                    IShellItem item;
                    items.GetItemAt(i, out item);
                    IntPtr name;
                    // SIGDN_FILESYSPATH = 0x80058000
                    item.GetDisplayName(0x80058000, out name);
                    if (name != IntPtr.Zero)
                    {
                        try
                        {
                            paths.Add(Marshal.PtrToStringUni(name));
                        }
                        finally
                        {
                            Marshal.FreeCoTaskMem(name);
                        }
                    }
                    if (item != null) { Marshal.ReleaseComObject(item); }
                }
                if (items != null) { Marshal.ReleaseComObject(items); }
                return paths.ToArray();
            }
            finally
            {
                if (dialog != null) { Marshal.ReleaseComObject(dialog); }
            }
        }
    }
}
'@
}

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

function Show-CqFolderDialog {
    <#
    .SYNOPSIS
    Opens the Windows folder dialog. With -Multiple the user can select
    several folders at once (Ctrl / Shift click), as in Explorer.
    .DESCRIPTION
    The dialog must be owned by the main window, otherwise it can end up
    behind it. FolderBrowserDialog on .NET Framework 4.x has no multiselect,
    so the COM IFileOpenDialog is used through a small C# helper.
    #>
    [CmdletBinding()]
    param(
        [switch] $Multiple,
        [string] $Title = '选择文件夹',
        [System.Windows.Forms.IWin32Window] $Owner
    )

    $handle = if ($Owner) { $Owner.Handle } else { [IntPtr]::Zero }
    $paths = $null
    $unavailable = $false
    try {
        $paths = [CopyQueue.NativeFolderDialog]::Pick($Title, $Multiple.IsPresent, $handle)
    }
    catch {
        $unavailable = $true
    }
    if ($unavailable) {
        # The native dialog is unavailable (for example in a service session)
        # so the classic dialog is used instead. It can only pick one folder.
        $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
        $dialog.Description = $Title
        try {
            if ($dialog.ShowDialog($Owner) -eq [System.Windows.Forms.DialogResult]::OK) {
                $paths = @($dialog.SelectedPath)
            }
            else {
                return @()
            }
        }
        finally {
            $dialog.Dispose()
        }
    }
    if ($null -eq $paths) { return @() }
    if ($null -eq $paths) { return @() }
    $result = @()
    foreach ($path in $paths) {
        $value = ConvertTo-CqPath ([string] $path)
        if (-not [string]::IsNullOrWhiteSpace($value)) { $result += $value }
    }
    return @($result)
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
    $top.Height = 152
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
    $txtSource.Size = New-Object System.Drawing.Size(560, 46)
    $txtSource.Multiline = $true
    $txtSource.WordWrap = $false
    $txtSource.ScrollBars = 'Both'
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
    $lblTarget.Location = New-Object System.Drawing.Point(10, 76)
    $lblTarget.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
    $top.Controls.Add($lblTarget)

    $txtTarget = New-Object System.Windows.Forms.TextBox
    $txtTarget.Location = New-Object System.Drawing.Point(88, 74)
    $txtTarget.Size = New-Object System.Drawing.Size(560, 24)
    $txtTarget.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $txtTarget.BackColor = [System.Drawing.Color]::White
    $top.Controls.Add($txtTarget)

    $btnPickTarget = New-Object System.Windows.Forms.Button
    $btnPickTarget.Text = '浏览...'
    $btnPickTarget.Location = New-Object System.Drawing.Point(654, 72)
    $btnPickTarget.Size = New-Object System.Drawing.Size(86, 28)
    $top.Controls.Add($btnPickTarget)

    # --- 操作按钮 ------------------------------------------------------------
    $btnAdd = New-Object System.Windows.Forms.Button
    $btnAdd.Text = '添加到列表'
    $btnAdd.Location = New-Object System.Drawing.Point(88, 112)
    $btnAdd.Size = New-Object System.Drawing.Size(110, 30)
    $top.Controls.Add($btnAdd)

    $lblConc = New-Object System.Windows.Forms.Label
    $lblConc.Text = '同时复制任务数'
    $lblConc.AutoSize = $false
    $lblConc.Size = New-Object System.Drawing.Size(100, 22)
    $lblConc.Location = New-Object System.Drawing.Point(216, 116)
    $lblConc.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
    $top.Controls.Add($lblConc)

    $numConcurrency = New-Object System.Windows.Forms.NumericUpDown
    $numConcurrency.Minimum = 1
    $numConcurrency.Maximum = 16
    $numConcurrency.Value = 2
    $numConcurrency.Location = New-Object System.Drawing.Point(322, 114)
    $numConcurrency.Size = New-Object System.Drawing.Size(64, 24)
    $top.Controls.Add($numConcurrency)

    $lblThreads = New-Object System.Windows.Forms.Label
    $lblThreads.Text = '线程数'
    $lblThreads.AutoSize = $false
    $lblThreads.Size = New-Object System.Drawing.Size(56, 22)
    $lblThreads.Location = New-Object System.Drawing.Point(398, 116)
    $lblThreads.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
    $top.Controls.Add($lblThreads)

    $numThreads = New-Object System.Windows.Forms.NumericUpDown
    $numThreads.Minimum = 1
    $numThreads.Maximum = 64
    $numThreads.Value = 4
    $numThreads.Location = New-Object System.Drawing.Point(460, 114)
    $numThreads.Size = New-Object System.Drawing.Size(58, 24)
    $top.Controls.Add($numThreads)

    $btnStart = New-Object System.Windows.Forms.Button
    $btnStart.Text = '开始复制'
    $btnStart.Location = New-Object System.Drawing.Point(528, 112)
    $btnStart.Size = New-Object System.Drawing.Size(110, 30)
    $top.Controls.Add($btnStart)

    $btnStop = New-Object System.Windows.Forms.Button
    $btnStop.Text = '停止'
    $btnStop.Location = New-Object System.Drawing.Point(646, 112)
    $btnStop.Size = New-Object System.Drawing.Size(90, 30)
    $btnStop.Enabled = $false
    $top.Controls.Add($btnStop)

    $btnClear = New-Object System.Windows.Forms.Button
    $btnClear.Text = '清空列表'
    $btnClear.Location = New-Object System.Drawing.Point(744, 112)
    $btnClear.Size = New-Object System.Drawing.Size(110, 30)
    $top.Controls.Add($btnClear)

    $btnRemove = New-Object System.Windows.Forms.Button
    $btnRemove.Text = '移除选中'
    $btnRemove.Location = New-Object System.Drawing.Point(862, 112)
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
        Form        = $form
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
    are all copied into the same destination. The destination is frozen when
    the row is added; an empty target refuses the row.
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
    if ([string]::IsNullOrWhiteSpace($Target)) { return $false }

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

function Set-CqSourceSelection {
    <#
    .SYNOPSIS
    Puts picked source folders into the source box. Nothing is added to the
    task list here; the user presses 添加到列表 after choosing the target.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Ui,
        [Parameter(Mandatory)] [string[]] $Path
    )

    $paths = @()
    $seen = @{}
    foreach ($item in @($Path)) {
        if ($null -eq $item) { continue }
        $value = ConvertTo-CqPath ([string] $item)
        if ([string]::IsNullOrWhiteSpace($value)) { continue }
        $key = $value.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $paths += $value
    }
    if ($paths.Count -eq 0) { return 0 }

    $Ui.Source.Text = ($paths -join "`r`n")
    $Ui.Log.AppendText("已选择 $($paths.Count) 个源文件夹，设置目标文件夹后点「添加到列表」。`r`n")
    return $paths.Count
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
        $job = New-CqJob -Id $id -Source $task.Sources -DestinationRoot $task.DestinationRoot -Options $options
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
        # Fill the source box only. The task is created when the user presses
        # 添加到列表, after the destination has been chosen.
        $paths = @(Show-CqFolderDialog -Multiple -Title '选择源文件夹（可按住 Ctrl 或 Shift 多选）' -Owner $ui.Form)
        if ($paths.Count -eq 0) { return }
        [void] (Set-CqSourceSelection -Ui $ui -Path $paths)
    })

    $ui.PickTarget.Add_Click({
        $ui = $global:CqUi
        $paths = @(Show-CqFolderDialog -Title '选择目标文件夹' -Owner $ui.Form)
        if ($paths.Count -eq 0) { return }
        $ui.Target.Text = $paths[0]
    })

    $ui.Add.Add_Click({
        $ui = $global:CqUi
        $target = $ui.Target.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($target)) {
            $ui.Log.AppendText("请先选择目标文件夹。`r`n")
            return
        }
        $sources = @(($ui.Source.Text -split "[`r`n；;]+") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($sources.Count -eq 0) {
            $ui.Log.AppendText("请先选择源文件夹。`r`n")
            return
        }
        $missing = @($sources | Where-Object { -not (Test-Path -LiteralPath $_ -PathType Container) })
        if ($missing.Count -gt 0) {
            $ui.Log.AppendText("源文件夹不存在：$($missing -join '；')`r`n")
            return
        }
        # The destination is frozen into the row here; later edits to the
        # destination box only affect tasks added afterwards.
        if (Add-CqSourceRow -Ui $ui -Source $sources -Target $target) {
            $ui.Source.Text = ''
        }
        else {
            $ui.Log.AppendText("这些源文件夹已经在列表里了。`r`n")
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
    'Show-CqFolderDialog'
    'Set-CqSourceSelection'
    'New-CqForm'
    'Add-CqSourceRow'
    'Update-CqGrid'
    'Start-CqQueueRun'
    'Wait-CqQueueRun'
    'Initialize-CqWindow'
    'Wait-CqIdle'
    'Start-CqGui'
)
