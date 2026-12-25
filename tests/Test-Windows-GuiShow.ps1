<#
GUI visibility test. Builds the real CopyQueue window, shows it for a moment
without a message loop, pumps pending messages, and reports whether WinForms
marked it as visible. This is the closest reliable check over SSH: it proves
the form can be shown on the desktop session, without leaving a dialog open.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($env:OS -ne 'Windows_NT') { throw 'This test must run on Windows.' }

$root = Split-Path -Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'src/Gui.psm1') -Force

Add-Type -AssemblyName System.Windows.Forms

$form = New-CqForm
$form.StartPosition = 'Manual'
$form.Location = New-Object System.Drawing.Point(40, 40)
$form.Show()
[System.Windows.Forms.Application]::DoEvents()
$visible = $form.Visible
$text = $form.Text
$form.Close()
$form.Dispose()

Write-Host "form visible: $visible"
Write-Host "form title: $text"

if (-not $visible) { exit 1 }
exit 0
