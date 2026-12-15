@echo off
rem Double-click launcher for Add-Phone.ps1 (bypasses execution policy for this run only).
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Add-Phone.ps1" %*
