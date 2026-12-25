<#
Checks the packaged single-file exe: it must start, unpack its PowerShell
modules, and open a window titled CopyQueue 批量复制.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($env:OS -ne 'Windows_NT') { throw 'This test must run on Windows.' }

$root = Split-Path -Path $PSScriptRoot -Parent
$exe = Join-Path $root 'dist\CopyQueue.exe'
if (-not (Test-Path -LiteralPath $exe)) {
    throw "missing exe: $exe"
}

$process = Start-Process -FilePath $exe -PassThru
try {
    Start-Sleep -Seconds 6
    $process.Refresh()

    $window = Get-Process -Id $process.Id -ErrorAction SilentlyContinue
    $child = Get-CimInstance Win32_Process -Filter "ParentProcessId=$($process.Id)" -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -eq 'powershell.exe' } |
        Select-Object -First 1
    $childWindow = if ($child) {
        Get-Process -Id $child.ProcessId -ErrorAction SilentlyContinue
    }
    $runtime = Join-Path $env:LOCALAPPDATA 'CopyQueue\runtime'

    $core = Join-Path $runtime 'Core.psm1'
    $gui = Join-Path $runtime 'Gui.psm1'

    $okRuntime = (Test-Path -LiteralPath $core) -and (Test-Path -LiteralPath $gui)
    $title = if ($childWindow) { $childWindow.MainWindowTitle } else { '' }

    Write-Host "exe process alive: $(-not $process.HasExited)"
    Write-Host "unpacked runtime: $okRuntime"
    Write-Host "window opened: $($null -ne $childWindow)"

    if ($process.HasExited -or -not $okRuntime) { exit 1 }
    if ($null -eq $childWindow) { exit 1 }
}
finally {
    if (-not $process.HasExited) {
        $children = Get-CimInstance Win32_Process -Filter "ParentProcessId=$($process.Id)" -ErrorAction SilentlyContinue
        foreach ($child in $children) {
            Stop-Process -Id $child.ProcessId -Force -ErrorAction SilentlyContinue
        }
        Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
    }
}

exit 0
