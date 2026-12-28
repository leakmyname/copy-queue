# CopyQueue 批量复制

给批量拷贝用的 Windows 工具：一次排好多个源目录，设定同时跑几个任务，
点一次开始，剩下的交给它。坏文件直接跳过并记下来，不会打断整个任务。

底层用的是 Windows 自带的 robocopy，不装任何第三方软件。

## 怎么用

### 单文件 exe

`CopyQueue.exe` 已经打包在 `dist` 文件夹里，直接拷到 Windows 上双击运行。

第一次运行会自动把 PowerShell 模块解压到：

```text
%LOCALAPPDATA%\CopyQueue\runtime
```

单文件，不带其他文件，拷到别的 Windows 电脑也能直接双击运行。

### 窗口操作

1. **源文件夹**：点 `浏览...` 打开 Windows 自带的文件夹选择窗口，按住 Ctrl 或 Shift 可以一次多选。
   选好的路径显示在输入框里，此时还不会加入任务列表；也可以在输入框手动填一个路径。
2. **目标文件夹**：点 `浏览...` 选一个。
3. 点 `添加到列表`：把当前选好的源文件夹加入列表，并把当前目标文件夹固定在这个任务上。
   没选目标文件夹时不能添加。
4. **同时复制任务数**：想几个任务一起跑就填几，默认 2，最大 16。
5. **线程数**：每个任务内部 robocopy 使用的线程数，默认 4。
6. 点 `开始复制`，中途可以点 `停止`。
7. 想同时往不同硬盘拷，就多开几个窗口，每个窗口一个目标文件夹。

已经加入列表的任务不会因重新选择源文件夹或改动目标文件夹而被修改；
要往另一个目标目录复制，改好目标文件夹再点 `添加到列表` 新增一条任务。

只复制源文件夹里面的内容，不会在目标里多建一层同名文件夹。
例如源是 `E:\`、目标是 `N:\ces`，文件直接复制到 `N:\ces`。
一个任务里放了多个源文件夹时，它们的内容都复制到同一个目标目录。

### 源码运行

把 `CopyQueue` 整个文件夹拷到 Windows 上，双击 `CopyQueue.cmd`。

### 重新打包

在 Windows 上运行：

```text
powershell -ExecutionPolicy Bypass -File Build-Exe.ps1
```

会生成 `dist\CopyQueue.exe`。用的是 Windows 自带的 .NET Framework C# 编译器，
不需要安装 Visual Studio。

## 界面上的选项

| 选项 | 说明 |
| --- | --- |
| 同时复制任务数 | 同时跑几个 robocopy 任务。机械硬盘一般 2，固态盘可以 4。 |
| 线程数 | 单个任务内部 robocopy 线程数，默认 4，传给 `/MT`。 |

复制后校验和坏文件重试次数不在界面上，用的是 `src/Core.psm1` 里
`New-CqOptions` 的默认值：坏文件不重试直接跳过，复制完不额外校验。要改就改那个函数。

## 坏文件是怎么处理的

robocopy 读不出某个文件时会报错误然后继续下一个，工具把这个行为保留下来：

- 列表里那个任务状态变成 `完成（有跳过文件）`；
- 底部日志逐条列出被跳过的文件路径；
- 其余文件照常复制，任务不会被中断。

每个任务还有一份完整日志，在 `%TEMP%\CopyQueue\copy_*.log`。

## 常用 robocopy 参数

工具内部固定使用这些参数：

```text
/E /XJ /BYTES /FP /NDL /NP /Z /COPY:DAT /R:0 /W:0 /MT:n
```

- `/Z` 可续传模式，中断后重跑会接着没拷完的部分。
- `/R:0 /W:0` 不重试不等待，坏文件马上跳过，不浪费时间在坏数据上。
- `/XJ` 跳过目录联接，避免环状链接把复制拖死。
- `/COPY:DAT` 复制数据、属性和时间戳。要连 ACL 一起拷需要改 `Core.psm1` 里的
  `CopyFlags`，改成 `DATS`。

## 想改行为

`src/Core.psm1` 是所有实际干活的地方，选项默认值在 `New-CqOptions`：

```text
Retries      = 0        # 坏文件重试次数
Threads      = 4        # 单个任务内 robocopy 线程数
CopyFlags    = 'DAT'    # 改成 'DATS' 会连 ACL 一起复制
Restartable  = $true    # /Z 可续传
PreScan      = $true    # 先统计总量，界面才有百分比
ExcludeDirs  = @()      # 排除目录，例如 'part00'
ExcludeFiles = @()      # 排除文件，例如 '*.tmp'
```

`ExcludeDirs` 和 `ExcludeFiles` 会传给 robocopy 的 `/XD` 和 `/XF`。

## 测试

本机（Linux 或 Windows，任意 PowerShell）跑核心逻辑：

```text
pwsh -File tools/CopyQueue/tests/Test-Core.ps1
```

Windows 上跑真实 robocopy 和真实窗口：

```text
powershell -ExecutionPolicy Bypass -File tests\Test-Windows.ps1
powershell -ExecutionPolicy Bypass -File tests\Test-Windows-Gui.ps1
powershell -ExecutionPolicy Bypass -File tests\Test-Windows-GuiRun.ps1
powershell -ExecutionPolicy Bypass -File tests\Test-Windows-GuiClick.ps1
powershell -ExecutionPolicy Bypass -File tests\Test-Windows-GuiShow.ps1
powershell -ExecutionPolicy Bypass -File tests\Test-Windows-GuiLaunch.ps1
powershell -ExecutionPolicy Bypass -File tests\Test-Windows-Exe.ps1
```

`Test-Core.ps1` 用 `tests/FakeRobocopy.sh` 假冒 robocopy，所以不依赖 Windows。

## 已知限制

- 界面是 WinForms，Windows Server 2019 / Windows 10 / 11 上测试过，
  PowerShell 5.1 和 7 都能跑。
- 复制过程中不能中途改目标目录和并发数，得重新开始。
- 不做删除、不做同步，只做复制。
- 一个任务里多个源文件夹有同名文件时，后面的会覆盖前面的。
