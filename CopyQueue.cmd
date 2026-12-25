@echo off
rem Double click launcher. Works with Windows PowerShell 5.1, no install needed.
setlocal
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0CopyQueue.ps1"
if errorlevel 1 (
    echo.
    echo CopyQueue exited with an error.
    pause
)
