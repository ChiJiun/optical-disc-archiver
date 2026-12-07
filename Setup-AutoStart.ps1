#Requires -RunAsAdministrator
# 一次性設定：登入 Windows 時自動啟動監看程式與狀態頁
# 用「系統管理員」身分執行 PowerShell 後，執行此檔即可（只需做一次）

$ErrorActionPreference = 'Stop'
$pwsh = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$dir  = $PSScriptRoot

Register-ScheduledTask -TaskName 'OpticalArchive' -Force `
    -Action (New-ScheduledTaskAction -Execute $pwsh -Argument "-WindowStyle Hidden -NoProfile -ExecutionPolicy Bypass -File `"$dir\Archive-OpticalDisc.ps1`"") `
    -Trigger (New-ScheduledTaskTrigger -AtLogOn) | Out-Null

Register-ScheduledTask -TaskName 'OpticalStatusPage' -Force `
    -Action (New-ScheduledTaskAction -Execute $pwsh -Argument "-WindowStyle Hidden -NoProfile -ExecutionPolicy Bypass -File `"$dir\Serve-Status.ps1`"") `
    -Trigger (New-ScheduledTaskTrigger -AtLogOn) | Out-Null

Write-Host '已建立排程：OpticalArchive、OpticalStatusPage（登入時自動啟動）。'
