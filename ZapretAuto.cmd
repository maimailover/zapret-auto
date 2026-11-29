@echo off
rem ===========================================================================
rem  Zapret Auto - launcher (requests administrator rights and opens the GUI)
rem ===========================================================================
setlocal
set "APPDIR=%~dp0"
set "PS1=%APPDIR%ui\app.ps1"

fltmc >nul 2>&1
if errorlevel 1 (
    echo Requesting administrator rights...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs" >nul 2>&1
    exit /b
)

if not exist "%PS1%" (
    echo.
    echo [ERROR] File not found: %PS1%
    echo.
    pause
    exit /b 1
)

start "" powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "%PS1%"
exit /b
