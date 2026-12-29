@echo off
rem "Bypass" applies to this window only. No admin rights or system setting changes.
title budhud Updater
if not exist "%~dp0budhud Updater.ps1" (
    echo Cannot find "budhud Updater.ps1". Extract the WHOLE zip first, then run this again.
    pause
    exit /b 1
)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0budhud Updater.ps1" || pause & exit /b
