@echo off
chcp 65001 >nul 2>nul
setlocal enabledelayedexpansion
cd /d "%~dp0"

echo ============================================================
echo   Xiaoai S12A  -  Restore initramfs shell + WiFi + SSH
echo   (A plan: one command after power cycle, ~40 seconds)
echo ============================================================
echo.

set "PY=python"
%PY% -c "import serial" >nul 2>&1
if errorlevel 1 (
    set "PY=C:\Users\Administrator\.workbuddy\binaries\python\envs\default\Scripts\python.exe"
)
%PY% -c "import serial" >nul 2>&1
if errorlevel 1 (
    echo [ERROR] python with pyserial not found.
    echo         pip install pyserial
    echo.
    pause
    exit /b 1
)

if "%~1"=="" (
    %PY% "tools\restore_ssh.py"
) else (
    %PY% "tools\restore_ssh.py" %*
)

echo.
echo ------------------------------------------------------------
pause
