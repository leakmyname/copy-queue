<#
CopyQueue launcher.

    pwsh -File CopyQueue.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -File CopyQueue.ps1

Opens a window where you pick one target folder, add source folders, choose
how many jobs may run at the same time and press Start. Damaged files are
skipped and listed; the job keeps going. Run it more than once to copy to
different disks at the same time.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'src/Gui.psm1') -Force

Start-CqGui
