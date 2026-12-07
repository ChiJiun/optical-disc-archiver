@echo off
rem Start the archive watcher and status page (skips ones already running)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Start-Archive.ps1"
pause
