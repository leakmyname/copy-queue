<#
Launches the real application entry point and closes it after a moment.
Proves the GUI can be started the way a user starts it.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($env:OS -ne 'Windows_NT') { throw 'This test must run on Windows.' }

$root = Split-Path -Path $PSScriptRoot -Parent

$job = Start-Process -FilePath 'powershell.exe' `
    -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $root 'CopyQueue.ps1')) `
    -PassThru

Start-Sleep -Seconds 4
$running = -not $job.HasExited

if ($running) {
    [void] $job.CloseMainWindow()
    Start-Sleep -Seconds 1
}
if (-not $job.HasExited) {
    $job.Kill()
}

$job.WaitForExit()
Write-Host "window stayed open: $running"
if (-not $running) { exit 1 }
exit 0
