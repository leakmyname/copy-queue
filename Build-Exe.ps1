<#
Builds a single-file CopyQueue.exe on Windows.

The exe embeds the two PowerShell modules (gzip compressed), unpacks them to
%LOCALAPPDATA%\CopyQueue\runtime and starts the same Chinese GUI.

Requires only the C# compiler that ships with Windows (.NET Framework 4.x).

    powershell -NoProfile -ExecutionPolicy Bypass -File Build-Exe.ps1
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($env:OS -ne 'Windows_NT') {
    throw 'Build-Exe.ps1 must run on Windows.'
}

$root = $PSScriptRoot
$csc = @(
    "$env:SystemRoot\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
    "$env:SystemRoot\Microsoft.NET\Framework\v4.0.30319\csc.exe"
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1

if (-not $csc) {
    throw 'csc.exe not found. Install .NET Framework 4.x or run on Windows 10/11.'
}

$dist = Join-Path $root 'dist'
$build = Join-Path $dist '_build'
New-Item -ItemType Directory -Path $build -Force | Out-Null

function Compress-CqFile {
    param([string] $Source, [string] $Destination)
    $input = [System.IO.File]::OpenRead($Source)
    $output = [System.IO.File]::Create($Destination)
    try {
        $gzip = New-Object System.IO.Compression.GZipStream($output, [System.IO.Compression.CompressionMode]::Compress)
        try { $input.CopyTo($gzip) }
        finally { $gzip.Dispose() }
    }
    finally {
        $input.Dispose()
        $output.Dispose()
    }
}

$coreGz = Join-Path $build 'Core.psm1.gz'
$guiGz = Join-Path $build 'Gui.psm1.gz'
Compress-CqFile -Source (Join-Path $root 'src\Core.psm1') -Destination $coreGz
Compress-CqFile -Source (Join-Path $root 'src\Gui.psm1') -Destination $guiGz

$out = Join-Path $dist 'CopyQueue.exe'
$fx = Split-Path -Path $csc -Parent
$arguments = @(
    '/nologo'
    '/target:winexe'
    '/optimize+'
    "/out:$out"
    "/r:$(Join-Path $fx 'System.dll')"
    "/r:$(Join-Path $fx 'System.Core.dll')"
    "/r:$(Join-Path $fx 'System.Windows.Forms.dll')"
    "/r:$(Join-Path $fx 'System.IO.Compression.dll')"
    "/resource:$coreGz,CopyQueue.src.Core.psm1"
    "/resource:$guiGz,CopyQueue.src.Gui.psm1"
    (Join-Path $root 'src\CopyQueueLauncher.cs')
)

& $csc @arguments
if ($LASTEXITCODE -ne 0) {
    throw "csc failed with exit code $LASTEXITCODE"
}

Remove-Item -LiteralPath $build -Recurse -Force
Write-Host "Built $out"
