@echo off
rem Stop the archive watcher and status page
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Stop-Archive.ps1"
pause
