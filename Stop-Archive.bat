@echo off
rem 停止光碟保存監看程式與 localhost 狀態頁
rem 注意：保存中停止，該張碟會視為未完成，下次插入會整張重新保存
pwsh -NoProfile -ExecutionPolicy Bypass -Command "Get-CimInstance Win32_Process -Filter \"Name='pwsh.exe'\" | Where-Object { $_.CommandLine -like '*Archive-OpticalDisc*' -or $_.CommandLine -like '*Serve-Status*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force; Write-Host ('已停止 PID ' + $_.ProcessId) }"
pause
