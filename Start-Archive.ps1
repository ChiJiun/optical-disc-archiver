# 啟動光碟保存監看程式與 localhost 狀態頁；已在執行的就不重複啟動
$ErrorActionPreference = 'Stop'
$pwsh = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

function Test-Running {
    param([string]$ScriptName)
    $procs = Get-CimInstance -ClassName Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" |
        Where-Object { $_.CommandLine -like "*$ScriptName*" }
    return (@($procs).Count -gt 0)
}

foreach ($name in 'Archive-OpticalDisc.ps1', 'Serve-Status.ps1') {
    if (Test-Running $name) {
        Write-Host "$name 已在執行，略過。"
    }
    else {
        $path = Join-Path $PSScriptRoot $name
        Start-Process -FilePath $pwsh -WindowStyle Hidden `
            -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $path)
        Write-Host "$name 已啟動。"
    }
}

Write-Host ''
Write-Host '狀態頁：http://localhost:8080/'
