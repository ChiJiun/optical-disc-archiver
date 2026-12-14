#Requires -Version 5.1
<#
.SYNOPSIS
  在 localhost 提供光碟保存狀態頁與設定頁（只接受本機連線）。

.EXAMPLE
  .\Serve-Status.ps1
  # 狀態頁：http://localhost:8080/
  # 設定頁：http://localhost:8080/settings
  # JSON：  http://localhost:8080/api/status
#>
param(
    [int]$Port = 8080
)

$ErrorActionPreference = 'Stop'
$StatusFile = Join-Path $PSScriptRoot 'state\status.json'
$ConfigFile = Join-Path $PSScriptRoot 'config.json'

function Get-Config {
    # 讀取設定檔；檔案不存在或格式錯誤時使用預設值
    $cfg = [pscustomobject]@{ DestRoot = 'F:\OpticalArchive'; Drives = @(); BufferMB = 1; ReadBackVerify = $false; AutoEject = $true }
    if (Test-Path -LiteralPath $ConfigFile) {
        try {
            $c = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($c.DestRoot) { $cfg.DestRoot = [string]$c.DestRoot }
            if ($null -ne $c.Drives) { $cfg.Drives = @($c.Drives) }
            if ($c.BufferMB) { $cfg.BufferMB = [int]$c.BufferMB }
            if ($null -ne $c.ReadBackVerify) { $cfg.ReadBackVerify = [bool]$c.ReadBackVerify }
            if ($null -ne $c.AutoEject) { $cfg.AutoEject = [bool]$c.AutoEject }
        }
        catch { }
    }
    $cfg
}

function Save-Config {
    param([string]$DestRoot, [string[]]$Drives, [int]$BufferMB, [bool]$ReadBackVerify = $false, [bool]$AutoEject = $true)
    $obj = [pscustomobject]@{ DestRoot = $DestRoot; Drives = @($Drives); BufferMB = $BufferMB; ReadBackVerify = $ReadBackVerify; AutoEject = $AutoEject }
    $obj | ConvertTo-Json | Set-Content -LiteralPath $ConfigFile -Encoding UTF8
}

# 保存位置正規化：「F:」→「F:\OpticalArchive」；完整路徑保持不變
function Resolve-Dest {
    param([string]$Text)
    $t = $Text.Trim().Trim('"')
    if ($t -match '^([A-Za-z]):\\?$')       { return ($matches[1].ToUpper() + ':\OpticalArchive') }
    if ($t -match '^([A-Za-z]):\\.+$' -and $t -notmatch '[<>|"?*]') { return ($matches[1].ToUpper() + $t.Substring(1)) }
    throw "保存位置格式不正確：請填 F: 或完整路徑（例如 F:\OpticalArchive）"
}

function Get-StatusObject {
    if (-not (Test-Path -LiteralPath $StatusFile)) { return $null }
    try { Get-Content -LiteralPath $StatusFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $null }
}

function HtmlEnc([object]$v) { [System.Net.WebUtility]::HtmlEncode([string]$v) }

function Format-GB([double]$bytes) { '{0:N2} GB' -f ($bytes / 1GB) }

$PageStyle = @'
<style>
body{font-family:"Microsoft JhengHei",sans-serif;margin:24px;background:#fafafa;color:#222}
.card{background:#fff;border:1px solid #ddd;border-radius:8px;padding:16px;margin-bottom:16px}
.ok{color:#0a7d2c}.bad{color:#b00020}table{border-collapse:collapse;width:100%}
td,th{border-bottom:1px solid #eee;padding:6px 8px;text-align:left;font-size:14px}
.bar{background:#eee;border-radius:4px;height:18px;overflow:hidden}.fill{background:#3b82f6;height:100%}
pre{background:#111;color:#ddd;padding:12px;border-radius:6px;font-size:12px;overflow:auto}
input[type=text]{font-size:16px;padding:6px;width:420px}button{font-size:16px;padding:6px 16px}
a{color:#1d4ed8}
</style>
'@

function Build-Html {
    $cfg = Get-Config
    $DestRoot = $cfg.DestRoot
    $st  = Get-StatusObject
    $now = Get-Date

    # 監看程式是否還活著（心跳 30 秒內）
    $alive = $false
    if ($st -and $st.heartbeat) {
        $age = ($now - [datetime]::Parse($st.heartbeat)).TotalSeconds
        $alive = ($age -lt 30)
    }

    $h = New-Object System.Text.StringBuilder
    [void]$h.Append('<!doctype html><html lang="zh-Hant"><head><meta charset="utf-8">')
    [void]$h.Append('<meta http-equiv="refresh" content="5"><title>光碟保存狀態</title>')
    [void]$h.Append($PageStyle)
    [void]$h.Append('</head><body>')
    [void]$h.Append('<h1>光碟保存狀態</h1>')

    $drivesText = if ($cfg.Drives.Count -gt 0) { ($cfg.Drives -join '、') } else { '全部光碟機' }
    [void]$h.Append("<p>保存位置：<b>$(HtmlEnc $DestRoot)</b>，監看：$(HtmlEnc $drivesText)（<a href='/settings'>修改設定</a>）</p>")

    # 醒目的換碟提示（監看程式執行中才顯示）
    if ($st -and $alive) {
        $banner = switch ($st.state) {
            'idle'     { @('#1d4ed8', '#dbeafe', '請插入下一張光碟（監看中，插入後會自動保存）') }
            'detected' { @('#1d4ed8', '#dbeafe', '偵測到光碟，準備開始保存…') }
            'copying'  { @('#b45309', '#fef3c7', '保存中，請勿取出光碟') }
            'verifying' { @('#b45309', '#fef3c7', '保存已完成寫入，正在逐檔校驗，請稍候（完成後會顯示下一步）') }
            'skipped'  { @('#b45309', '#fef3c7', '這張光碟已保存過，請取出並換下一張') }
            'done'     { @('#0a7d2c', '#dcfce7', '本張已保存完成並校驗，可以取出並換下一張') }
            'partial'  { @('#b45309', '#fef3c7', '部分保存：有檔案讀取失敗（已略過並記錄），可以取出並換下一張') }
            'failed'   { @('#b00020', '#fee2e2', '保存失敗，請看下方訊息，取出後重新插入會再試一次') }
            default    { @('#444', '#eee', "狀態：$($st.state)") }
        }
        [void]$h.Append("<div style='background:$($banner[1]);color:$($banner[0]);padding:16px;border-radius:8px;font-size:20px;font-weight:bold;margin-bottom:16px'>$(HtmlEnc $banner[2])</div>")
    }

    # 監看程式狀態
    [void]$h.Append('<div class="card"><h2>監看程式</h2>')
    if (-not $st) {
        [void]$h.Append('<p class="bad">找不到狀態檔，監看程式可能從未執行。</p>')
    }
    else {
        $aliveText = if ($alive) { '<span class="ok">執行中</span>' } else { '<span class="bad">未執行或已停止</span>' }
        [void]$h.Append("<p>狀態：$aliveText（模式：$(HtmlEnc $st.mode)，PID：$(HtmlEnc $st.watcher_pid)）</p>")
        [void]$h.Append("<p>目前階段：<b>$(HtmlEnc $st.state)</b>")
        if ($st.drive) { [void]$h.Append("，光碟機 $(HtmlEnc $st.drive)，卷標 [$(HtmlEnc $st.label)]") }
        [void]$h.Append('</p>')

        if ($st.state -eq 'copying' -and $st.bytes_total -gt 0) {
            $pct     = [math]::Min(100, 100.0 * $st.bytes_done / $st.bytes_total)
            $elapsed = ($now - [datetime]::Parse($st.started_at)).TotalSeconds
            $speed   = if ($elapsed -gt 0) { $st.bytes_done / $elapsed } else { 0 }
            $eta     = if ($speed -gt 0) { ($st.bytes_total - $st.bytes_done) / $speed / 60 } else { $null }
            [void]$h.Append("<div class='bar'><div class='fill' style='width:$([math]::Round($pct,1))%'></div></div>")
            [void]$h.Append("<p>$(Format-GB $st.bytes_done) / $(Format-GB $st.bytes_total)（$([math]::Round($pct,1))%）")
            [void]$h.Append("，平均 $([math]::Round($speed / 1MB, 2)) MB/s")
            if ($eta) { [void]$h.Append("，預估剩餘 $([math]::Round($eta,1)) 分鐘") }
            [void]$h.Append('</p>')
        }
        if ($st.message) { [void]$h.Append("<p>訊息：$(HtmlEnc $st.message)</p>") }
    }
    [void]$h.Append('</div>')

    # 外接硬碟
    [void]$h.Append('<div class="card"><h2>保存位置磁碟</h2>')
    try {
        $drv = Get-PSDrive -Name $DestRoot.Substring(0, 1) -ErrorAction Stop
        [void]$h.Append("<p>$(HtmlEnc $DestRoot)：可用 $(Format-GB $drv.Free)，已用 $(Format-GB $drv.Used)</p>")
    }
    catch { [void]$h.Append("<p class='bad'>無法讀取 $(HtmlEnc $DestRoot)，外接硬碟可能未接上。</p>") }
    [void]$h.Append('</div>')

    # 已保存的光碟清單
    [void]$h.Append('<div class="card"><h2>已保存的光碟</h2>')
    $discsCsv = Join-Path $DestRoot '_catalog\discs.csv'
    if (Test-Path -LiteralPath $discsCsv) {
        $discs = @(Import-Csv -LiteralPath $discsCsv)
        $totalGB = ($discs | Measure-Object -Property GB -Sum).Sum
        [void]$h.Append("<p>共 $($discs.Count) 張，合計 $([math]::Round($totalGB,2)) GB</p>")
        [void]$h.Append('<table><tr><th>類別</th><th>卷標</th><th>檔數</th><th>大小 (GB)</th><th>完成時間</th><th>位置</th></tr>')
        foreach ($d in $discs) {
            [void]$h.Append("<tr><td>$(HtmlEnc $d.Category)</td><td>$(HtmlEnc $d.Label)</td><td>$(HtmlEnc $d.Files)</td><td>$(HtmlEnc $d.GB)</td><td>$(HtmlEnc $d.Completed)</td><td>$(HtmlEnc $d.Folder)</td></tr>")
        }
        [void]$h.Append('</table>')
    }
    else {
        [void]$h.Append('<p>尚無總目錄（_catalog\discs.csv）。</p>')
    }
    [void]$h.Append('</div>')

    # 讀取失敗紀錄（_catalog\errors.csv，最近 50 筆）
    $errCsv = Join-Path $DestRoot '_catalog\errors.csv'
    [void]$h.Append('<div class="card"><h2>讀取失敗紀錄</h2>')
    if (Test-Path -LiteralPath $errCsv) {
        $errs = @(Import-Csv -LiteralPath $errCsv)
        [void]$h.Append("<p>共 $($errs.Count) 筆（最近 50 筆）</p>")
        [void]$h.Append('<table><tr><th>記錄時間</th><th>卷標</th><th>檔案</th><th>大小 (MB)</th><th>錯誤</th></tr>')
        foreach ($e in @($errs | Select-Object -Last 50)) {
            $mb = [math]::Round([long]$e.Bytes / 1MB, 1)
            [void]$h.Append("<tr><td>$(HtmlEnc $e.Recorded)</td><td>$(HtmlEnc $e.Label)</td><td>$(HtmlEnc $e.File)</td><td>$mb</td><td>$(HtmlEnc $e.Error)</td></tr>")
        }
        [void]$h.Append('</table>')
    }
    else { [void]$h.Append('<p>目前沒有讀取失敗紀錄。</p>') }
    [void]$h.Append('</div>')
    # 今日 log（最後 30 行）
    [void]$h.Append('<div class="card"><h2>今日 log（最後 30 行）</h2>')
    $logFile = Join-Path $DestRoot ('_logs\archive_' + $now.ToString('yyyyMMdd') + '.log')
    if (Test-Path -LiteralPath $logFile) {
        $tail = (Get-Content -LiteralPath $logFile -Tail 30 -Encoding UTF8) -join "`n"
        [void]$h.Append("<pre>$(HtmlEnc $tail)</pre>")
    }
    else { [void]$h.Append('<p>今天還沒有 log。</p>') }
    [void]$h.Append('</div>')

    [void]$h.Append("<p style='color:#888;font-size:12px'>更新時間 $($now.ToString('yyyy-MM-dd HH:mm:ss'))（每 5 秒自動重新整理）</p>")
    [void]$h.Append('</body></html>')
    $h.ToString()
}

function Build-Settings {
    param([string]$Message = '', [bool]$IsError = $false, $Current = $null)
    $cfg = if ($Current) { $Current } else { Get-Config }

    $h = New-Object System.Text.StringBuilder
    [void]$h.Append('<!doctype html><html lang="zh-Hant"><head><meta charset="utf-8"><title>保存設定</title>')
    [void]$h.Append($PageStyle)
    [void]$h.Append('</head><body><h1>保存設定</h1><p><a href="/">← 回狀態頁</a></p>')

    if ($Message) {
        $color = if ($IsError) { '#b00020' } else { '#0a7d2c' }
        [void]$h.Append("<div class='card' style='color:$color;font-weight:bold'>$(HtmlEnc $Message)</div>")
    }

    [void]$h.Append('<form method="post" action="/settings"><div class="card">')
    [void]$h.Append("<h2>保存位置</h2><p><input type='text' name='dest' value='$(HtmlEnc $cfg.DestRoot)'></p>")
    [void]$h.Append('<p>可填 <b>F:</b> 或完整路徑（例如 <b>F:\OpticalArchive</b>）。填 F: 會自動存到 F:\OpticalArchive。</p>')
    [void]$h.Append('</div><div class="card"><h2>要監看的光碟機</h2>')

    $drives = @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=5')
    if ($drives.Count -eq 0) {
        [void]$h.Append('<p class="bad">找不到任何光碟機。</p>')
    }
    foreach ($d in $drives) {
        $checked = if ($cfg.Drives.Count -eq 0 -or ($cfg.Drives -contains $d.DeviceID)) { 'checked' } else { '' }
        $state   = if ($d.Size -gt 0) { "有光碟：[$(HtmlEnc $d.VolumeName)]" } else { '無光碟' }
        [void]$h.Append("<p><label><input type='checkbox' name='drive' value='$(HtmlEnc $d.DeviceID)' $checked> <b>$(HtmlEnc $d.DeviceID)</b> $state</label></p>")
    }
    [void]$h.Append('<p>全部不勾選時，視為監看所有光碟機。</p>')
    $vChk = if ($cfg.ReadBackVerify) { 'checked' } else { '' }
    [void]$h.Append('</div><div class="card"><h2>校驗方式</h2><p><label><input type="checkbox" name="verify" ' + $vChk + '> 保存後回讀外接硬碟逐檔校驗（較慢，能偵測寫入錯誤）</label></p><p>不勾選為快速保存：只確認檔案大小，不回讀硬碟。</p></div>')
    $eChk = if ($cfg.AutoEject) { 'checked' } else { '' }
    [void]$h.Append('<div class="card"><h2>自動退片</h2><p><label><input type="checkbox" name="eject" ' + $eChk + '> 完整保存成功（或已保存過）後自動退出光碟</label></p><p>部分保存或失敗時不會退片。</p></div><button type="submit">儲存設定</button></form>')
    [void]$h.Append('<p style="color:#888;font-size:12px">設定會在監看程式下一次輪詢（約 5 秒內）套用。正在保存中的光碟會照原設定完成。</p>')
    [void]$h.Append('</body></html>')
    $h.ToString()
}

function Parse-Form([string]$body) {
    $r = @{ dest = ''; drives = @(); verify = ''; eject = '' }
    foreach ($pair in $body.Split('&')) {
        if (-not $pair) { continue }
        $kv = $pair.Split('=', 2)
        $k  = [System.Net.WebUtility]::UrlDecode($kv[0])
        $v  = if ($kv.Count -gt 1) { [System.Net.WebUtility]::UrlDecode($kv[1]) } else { '' }
        if ($k -eq 'dest')  { $r.dest = $v }
        if ($k -eq 'drive') { $r.drives += $v }
        if ($k -eq 'verify') { $r.verify = $v }
        if ($k -eq 'eject') { $r.eject = $v }
    }
    $r
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:$Port/")
$listener.Start()
Write-Host "狀態頁已啟動：http://localhost:$Port/   設定頁：http://localhost:$Port/settings  （Ctrl+C 結束）"

try {
    while ($listener.IsListening) {
        $ctx = $listener.GetContext()
        try {
            $req  = $ctx.Request
            $path = $req.Url.AbsolutePath
            $html = $null
            $json = $null

            if ($path -eq '/api/status') {
                $json = if (Test-Path -LiteralPath $StatusFile) { Get-Content -LiteralPath $StatusFile -Raw -Encoding UTF8 } else { '{}' }
            }
            elseif ($path -eq '/settings' -and $req.HttpMethod -eq 'GET') {
                $html = Build-Settings
            }
            elseif ($path -eq '/settings' -and $req.HttpMethod -eq 'POST') {
                $reader = New-Object System.IO.StreamReader($req.InputStream, $req.ContentEncoding)
                $form   = Parse-Form ($reader.ReadToEnd())
                $reader.Dispose()
                try {
                    $dest   = Resolve-Dest $form.dest
                    $root   = $dest.Substring(0, 3)
                    if (-not (Test-Path -LiteralPath $root)) {
                        throw "找不到磁碟機 $($dest.Substring(0,2))，請確認外接硬碟已接上。"
                    }
                    $drives = @($form.drives | ForEach-Object { $_.ToUpper() } | Where-Object { $_ -match '^[A-Z]:$' } | Select-Object -Unique)
                    $cfgNow = Get-Config
                    $verifyOn = [bool]$form.verify
                    $ejectOn = [bool]$form.eject
                    Save-Config -DestRoot $dest -Drives $drives -BufferMB $cfgNow.BufferMB -ReadBackVerify $verifyOn -AutoEject $ejectOn
                    $saved = [pscustomobject]@{ DestRoot = $dest; Drives = $drives; BufferMB = $cfgNow.BufferMB; ReadBackVerify = $verifyOn; AutoEject = $ejectOn }
                    $html = Build-Settings -Message "已儲存：保存位置 $dest，監看 $(if ($drives.Count) { $drives -join '、' } else { '全部光碟機' })" -Current $saved
                }
                catch {
                    $html = Build-Settings -Message $_.Exception.Message -IsError $true -Current ([pscustomobject]@{ DestRoot = $form.dest; Drives = @($form.drives); BufferMB = 1; ReadBackVerify = [bool]$form.verify; AutoEject = [bool]$form.eject })
                }
            }
            else {
                $html = Build-Html
            }

            if ($json -ne $null) {
                $body = [System.Text.Encoding]::UTF8.GetBytes($json)
                $ctx.Response.ContentType = 'application/json; charset=utf-8'
            }
            else {
                $body = [System.Text.Encoding]::UTF8.GetBytes($html)
                $ctx.Response.ContentType = 'text/html; charset=utf-8'
            }
            $ctx.Response.ContentLength64 = $body.Length
            $ctx.Response.OutputStream.Write($body, 0, $body.Length)
        }
        catch {
            Write-Host "請求處理失敗：$($_.Exception.Message)"
        }
        finally {
            $ctx.Response.Close()
        }
    }
}
finally {
    $listener.Stop()
}
