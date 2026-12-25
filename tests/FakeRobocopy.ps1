<#
Fake robocopy for the concurrency test on Windows.
It does not copy anything: it just marks itself as active for a moment so
the test can measure how many jobs really run at the same time.
#>

$active = $env:CQ_FAKE_ACTIVE
if ($active) {
    New-Item -ItemType Directory -Path $active -Force | Out-Null
    $marker = Join-Path $active ("{0}.active" -f [guid]::NewGuid().ToString('N'))
    [System.IO.File]::WriteAllText($marker, 'x')
}

if ($env:CQ_FAKE_SLEEP) { Start-Sleep -Seconds ([int] $env:CQ_FAKE_SLEEP) }

if ($active) {
    Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue
}

Write-Output '    Dirs :         1         1         0         0         0         0'
Write-Output '   Files :         1         1         0         0         0         0'
Write-Output '   Bytes :        10        10         0         0         0         0'
exit 1
