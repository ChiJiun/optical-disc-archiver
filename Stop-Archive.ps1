# 停止光碟保存監看程式與 localhost 狀態頁（不會停止自己）
$targets = Get-CimInstance -ClassName Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" |
    Where-Object { $_.ProcessId -ne $PID -and ($_.CommandLine -like '*Archive-OpticalDisc.ps1*' -or $_.CommandLine -like '*Serve-Status.ps1*') }
if (-not $targets) { Write-Host '沒有執行中的保存程式或狀態頁。' }
foreach ($t in @($targets)) {
    Stop-Process -Id $t.ProcessId -Force
    Write-Host ('已停止 PID ' + $t.ProcessId + '  ' + (Split-Path -Leaf (($t.CommandLine -split '"')[1])))
}