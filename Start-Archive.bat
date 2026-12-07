@echo off
rem 雙擊即可啟動光碟保存監看程式與 localhost 狀態頁（已在執行則不重複啟動）
pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0Start-Archive.ps1"
pause
