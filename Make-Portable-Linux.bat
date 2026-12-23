@echo off
title Portable Linux SSD Builder
cd /d "%~dp0"

:: Check for Administrator privileges and re-launch elevated if needed
net session >nul 2>&1
if %errorlevel% neq 0 (
    echo Requesting Administrator privileges...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Make-Portable-Linux.ps1"
if %errorlevel% neq 0 (
    echo.
    echo Script exited with an error. Press any key to close...
    pause >nul
)
