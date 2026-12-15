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
    $cfg = [pscustomobject]@{ DestRoot = 'F:\OpticalArchive'; Drives = @(); BufferMB = 1; ReadBackVerify = $false; AutoEject = $true; RescueFileSeconds = 300; RescueTotalMinutes = 60 }
    if (Test-Path -LiteralPath $ConfigFile) {
        try {
            $c = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($c.DestRoot) { $cfg.DestRoot = [string]$c.DestRoot }
            if ($null -ne $c.Drives) { $cfg.Drives = @($c.Drives) }
            if ($c.BufferMB) { $cfg.BufferMB = [int]$c.BufferMB }
            if ($null -ne $c.ReadBackVerify) { $cfg.ReadBackVerify = [bool]$c.ReadBackVerify }
            if ($null -ne $c.AutoEject) { $cfg.AutoEject = [bool]$c.AutoEject }
            if ($c.RescueFileSeconds -and [int]$c.RescueFileSeconds -ge 30 -and [int]$c.RescueFileSeconds -le 3600) { $cfg.RescueFileSeconds = [int]$c.RescueFileSeconds }
            if ($c.RescueTotalMinutes -and [int]$c.RescueTotalMinutes -ge 5 -and [int]$c.RescueTotalMinutes -le 600) { $cfg.RescueTotalMinutes = [int]$c.RescueTotalMinutes }
        }
        catch { }
    }
    $cfg
}

function Save-Config {
    param([string]$DestRoot, [string[]]$Drives, [int]$BufferMB, [bool]$ReadBackVerify = $false, [bool]$AutoEject = $true, [int]$RescueFileSeconds = 300, [int]$RescueTotalMinutes = 60)
    $obj = [pscustomobject]@{ DestRoot = $DestRoot; Drives = @($Drives); BufferMB = $BufferMB; ReadBackVerify = $ReadBackVerify; AutoEject = $AutoEject; RescueFileSeconds = $RescueFileSeconds; RescueTotalMinutes = $RescueTotalMinutes }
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

function ConvertTo-DateOrNull([object]$v) {
    if (-not $v) { return $null }
    try { [datetime]::Parse([string]$v) } catch { $null }
}

# 讀取失敗檔案的狀態（errors.csv 的 Status 欄；舊紀錄沒有此欄，視為 skipped）
function Get-ErrStatus($e) {
    if ($e.PSObject.Properties.Name -contains 'Status' -and $e.Status) { [string]$e.Status } else { 'skipped' }
}
function Get-ErrStatusInfo([string]$s) {
    switch ($s) {
        'recovered'       { @('重新插入後重讀成功（已收錄為完整檔案）', 'ok') }
        'rescued-full'    { @('救援成功（完整讀回）', 'ok') }
        'rescued-partial' { @('部分救回（壞區補 0，另存 _rescue）', 'warn') }
        'unreadable'      { @('救援後仍完全讀不到', 'bad') }
        default           { @('已略過（清潔重插後仍失敗才救援）', 'warn') }
    }
}

# 階段名稱（status.json 的 state）轉成中文顯示
function Get-StateText([string]$s) {
    switch ($s) {
        'idle'      { '待機（等待插入光碟）' }
        'detected'  { '偵測到光碟' }
        'copying'   { '保存中（讀取光碟）' }
        'rescuing'  { '資料救援中' }
        'verifying' { '校驗中' }
        'skipped'   { '已保存過，略過' }
        'done'      { '已完成' }
        'partial'   { '部分保存' }
        'failed'    { '失敗' }
        default     { $s }
    }
}

$PageStyle = @'
<style>
body{font-family:"Microsoft JhengHei",sans-serif;margin:24px;background:#fafafa;color:#222}
.card{background:#fff;border:1px solid #ddd;border-radius:8px;padding:16px;margin-bottom:16px}
.ok{color:#0a7d2c}.bad{color:#b00020}.warn{color:#b45309}table{border-collapse:collapse;width:100%}
.fill.rescue{background:#7c3aed}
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
    # 光碟機卡在壞區讀取時，心跳可能好幾分鐘沒更新；只要監看程式的程序還在，就視為執行中（另外標示久未更新）
    $alive = $false
    $age = 0
    $stalled = $false
    if ($st -and $st.heartbeat) {
        $age = ($now - [datetime]::Parse($st.heartbeat)).TotalSeconds
        $alive = ($age -lt 30)
        if (-not $alive -and $st.watcher_pid) {
            $wp = Get-Process -Id ([int]$st.watcher_pid) -ErrorAction SilentlyContinue
            if ($wp -and $wp.ProcessName -match 'powershell|pwsh') { $alive = $true; $stalled = $true }
        }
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
            'rescuing' { @('#6d28d9', '#ede9fe', '資料救援中：正在嘗試救回讀取失敗的檔案，請勿取出光碟（詳見下方「資料救援」）') }
            'verifying' { @('#b45309', '#fef3c7', '保存已完成寫入，正在逐檔校驗，請稍候（完成後會顯示下一步）') }
            'skipped'  { @('#b45309', '#fef3c7', '這張光碟已保存過，請取出並換下一張') }
            'done'     { @('#0a7d2c', '#dcfce7', '本張已保存完成並校驗，可以取出並換下一張') }
            'partial'  { if ($st.attempt -eq 'first') { @('#b45309', '#fef3c7', '部分保存：有檔案讀取失敗（已略過並記錄，尚未救援）。請清潔碟面或換光碟機後重新插入，仍讀不到才會救援') } else { @('#b45309', '#fef3c7', '部分保存：有檔案讀取失敗（已記錄），可以取出並換下一張') } }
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
        $aliveText = if ($stalled) { "<span class='warn'>執行中，但已 $([math]::Round($age)) 秒沒更新（光碟機可能正卡在壞區讀取，請耐心等待）</span>" }
                     elseif ($alive) { '<span class="ok">執行中</span>' }
                     else { '<span class="bad">未執行或已停止</span>' }
        [void]$h.Append("<p>狀態：$aliveText（模式：$(HtmlEnc $st.mode)，PID：$(HtmlEnc $st.watcher_pid)）</p>")
        [void]$h.Append("<p>目前階段：<b>$(HtmlEnc (Get-StateText ([string]$st.state)))</b>")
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

    # 資料救援（獨立區塊）：救援中顯示即時進度；平常顯示讀取失敗檔案各狀態的統計
    [void]$h.Append('<div class="card" style="border-color:#c4b5fd"><h2>資料救援</h2>')
    if ($st -and $alive -and $st.state -eq 'rescuing') {
        $tot = [int]$st.rescue_total
        if ($tot -gt 0) {
            $nOk = [int]$st.rescue_ok; $nPart = [int]$st.rescue_partial; $nBad = [int]$st.rescue_failed; $nSkip = [int]$st.rescue_skipped
            $done = $nOk + $nPart + $nBad + $nSkip
            $pct  = [math]::Min(100, 100.0 * $done / $tot)
            $t0 = ConvertTo-DateOrNull $st.rescue_started
            $f0 = ConvertTo-DateOrNull $st.rescue_file_started
            [void]$h.Append("<p style='color:#6d28d9;font-weight:bold'>救援進行中：第 $(HtmlEnc $st.rescue_index) / $tot 個檔案</p>")
            [void]$h.Append("<div class='bar'><div class='fill rescue' style='width:$([math]::Round($pct,1))%'></div></div>")
            [void]$h.Append("<p>目前檔案：<b>$(HtmlEnc $st.rescue_file)</b></p>")
            $timeText = ''
            if ($f0) { $timeText += "本檔已花 $([math]::Round(($now - $f0).TotalSeconds)) 秒（上限 $(HtmlEnc $st.rescue_file_limit_sec) 秒）" }
            if ($t0) { $timeText += "；整張碟已花 $([math]::Round(($now - $t0).TotalMinutes,1)) 分鐘（上限 $(HtmlEnc $st.rescue_total_limit_min) 分鐘）" }
            if ($timeText) { [void]$h.Append("<p>$timeText</p>") }
            [void]$h.Append("<p>已處理 $done / $tot：<span class='ok'>完整救回 $nOk</span>、<span class='warn'>部分救回 $nPart</span>、<span class='bad'>完全讀不到 $nBad</span>、未救援（超過時間上限）$nSkip；尚未處理 $($tot - $done)</p>")
        }
        elseif ($st.message) { [void]$h.Append("<p style='color:#6d28d9;font-weight:bold'>救援進行中：$(HtmlEnc $st.message)</p>") }
        else { [void]$h.Append("<p style='color:#6d28d9;font-weight:bold'>救援進行中…</p>") }
    }
    else {
        $lastSum = [int]$st.rescue_ok + [int]$st.rescue_partial + [int]$st.rescue_failed + [int]$st.rescue_skipped
        if ($st -and $lastSum -gt 0) {
            [void]$h.Append("<p>上一次救援結果（<b>$(HtmlEnc $st.label)</b>）：<span class='ok'>完整救回 $([int]$st.rescue_ok)</span>、<span class='warn'>部分救回 $([int]$st.rescue_partial)</span>、<span class='bad'>完全讀不到 $([int]$st.rescue_failed)</span>、未救援 $([int]$st.rescue_skipped)</p>")
        }
        else { [void]$h.Append('<p>目前沒有進行中的救援。第一次讀取失敗的檔案只會略過並記錄；清潔碟面（或換光碟機）重新插入後仍讀不到，才會進行救援。</p>') }
    }
    $errCsvR = Join-Path $DestRoot '_catalog\errors.csv'
    $cnt = [ordered]@{ 'skipped' = 0; 'recovered' = 0; 'rescued-full' = 0; 'rescued-partial' = 0; 'unreadable' = 0 }
    if (Test-Path -LiteralPath $errCsvR) {
        foreach ($e in @(Import-Csv -LiteralPath $errCsvR)) {
            $k = Get-ErrStatus $e
            if ($cnt.Contains($k)) { $cnt[$k]++ } else { $cnt['skipped']++ }
        }
    }
    [void]$h.Append('<table><tr><th>失敗檔案狀態（全部紀錄）</th><th>檔數</th></tr>')
    foreach ($k in $cnt.Keys) {
        $info = Get-ErrStatusInfo $k
        [void]$h.Append("<tr><td class='$($info[1])'>$(HtmlEnc $info[0])</td><td>$($cnt[$k])</td></tr>")
    }
    [void]$h.Append('</table>')
    [void]$h.Append('<p style="color:#888;font-size:12px">部分救回的檔案在該碟資料夾的 _rescue\ 內（壞區補 0），不是完整資料。</p>')
    [void]$h.Append('</div>')

    # 光碟讀不到時的實體處理建議：有讀取失敗的檔案、救援中或部分保存時顯示
    $hasFail = (($cnt['skipped'] + $cnt['rescued-partial'] + $cnt['unreadable']) -gt 0)
    if ($hasFail -or ($st -and (@('rescuing', 'partial', 'failed') -contains [string]$st.state))) {
        [void]$h.Append('<div class="card" style="border-color:#fcd34d"><h2>光碟讀不到怎麼辦（實體處理建議）</h2><ol style="line-height:1.7;font-size:14px;margin:0;padding-left:20px">')
        [void]$h.Append('<li><b>先讓這張碟跑完</b>，不要中途硬取出或反覆重插；等狀態變成「部分保存」再取出。</li>')
        [void]$h.Append('<li><b>檢查並清潔碟面</b>：看有沒有指紋、灰塵、刮痕。用乾淨柔軟的無塵布，從中心向外沿直線輕擦（不要繞圈、不要用力）；髒污可用少量異丙醇（酒精），不要用溶劑。</li>')
        [void]$h.Append('<li><b>換另一台光碟機重讀</b>（不同廠牌、或內建 SATA 光碟機）：不同機器對壞區的容忍度不同，常能讀回原本讀不到的檔案。換機後到<a href="/settings">設定頁</a>勾選新的光碟機代號。</li>')
        [void]$h.Append('<li><b>檢查供電與接線</b>：USB 光碟機供電不足會造成讀取錯誤。請直接插在電腦主機的 USB 埠，不要經過集線器或延長線，必要時使用雙頭供電線。</li>')
        [void]$h.Append('<li><b>光碟機或碟片過熱時先放涼</b>再試，碟片放平、不要彎折。</li>')
        [void]$h.Append('<li><b>重新插入後</b>，腳本只會補讀失敗的檔案（已保存的不重讀）；讀成功的會直接收錄，<b>仍讀不到的才會進行救援</b>。重插前建議先備份 _rescue 資料夾（新結果較差時舊的會保留，但備份最保險）。</li>')
        [void]$h.Append('<li><b>仍讀不到的檔案</b>改從來源補資料（例如重新下載當日資料）；<code>_rescue\</code> 內補 0 的檔案不可當完整資料。</li>')
        [void]$h.Append('<li>自燒光碟染料老化時會越讀越差：<b>先處理其他碟</b>，這張留到最後再試。</li>')
        [void]$h.Append('</ol></div>')
    }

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
        [void]$h.Append('<table><tr><th>記錄時間</th><th>卷標</th><th>檔案</th><th>大小 (MB)</th><th>狀態</th><th>錯誤</th></tr>')
        foreach ($e in @($errs | Select-Object -Last 50)) {
            $mb = [math]::Round([long]$e.Bytes / 1MB, 1)
            $info = Get-ErrStatusInfo (Get-ErrStatus $e)
            [void]$h.Append("<tr><td>$(HtmlEnc $e.Recorded)</td><td>$(HtmlEnc $e.Label)</td><td>$(HtmlEnc $e.File)</td><td>$mb</td><td class='$($info[1])'>$(HtmlEnc $info[0])</td><td>$(HtmlEnc $e.Error)</td></tr>")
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
    [void]$h.Append('<div class="card"><h2>自動退片</h2><p><label><input type="checkbox" name="eject" ' + $eChk + '> 保存完成（含已保存過、部分保存）後自動退出光碟</label></p><p>部分保存時退片是為了讓你清潔碟面後重新插入；失敗時不會退片。</p></div>')
    [void]$h.Append('<div class="card"><h2>資料救援上限</h2><p>第一次讀取失敗的檔案只會略過；清潔碟面或換光碟機重新插入後仍讀不到，才會救援。救援不會無限進行，達到下列任一上限就停止。</p>')
    [void]$h.Append("<p>單一檔案最多 <input type='text' name='rescue_file' value='$(HtmlEnc $cfg.RescueFileSeconds)' style='width:80px'> 秒（30～3600）</p>")
    [void]$h.Append("<p>整張光碟最多 <input type='text' name='rescue_total' value='$(HtmlEnc $cfg.RescueTotalMinutes)' style='width:80px'> 分鐘（5～600）</p>")
    [void]$h.Append('<p>上限越長，壞區附近能讀回的資料越多，但光碟機也會一直在壞區反覆嘗試、磨損碟片與光碟機。</p></div><button type="submit">儲存設定</button></form>')
    [void]$h.Append('<p style="color:#888;font-size:12px">設定會在監看程式下一次輪詢（約 5 秒內）套用。正在保存中的光碟會照原設定完成。</p>')
    [void]$h.Append('</body></html>')
    $h.ToString()
}

function Parse-Form([string]$body) {
    $r = @{ dest = ''; drives = @(); verify = ''; eject = ''; rescue_file = ''; rescue_total = '' }
    foreach ($pair in $body.Split('&')) {
        if (-not $pair) { continue }
        $kv = $pair.Split('=', 2)
        $k  = [System.Net.WebUtility]::UrlDecode($kv[0])
        $v  = if ($kv.Count -gt 1) { [System.Net.WebUtility]::UrlDecode($kv[1]) } else { '' }
        if ($k -eq 'dest')  { $r.dest = $v }
        if ($k -eq 'drive') { $r.drives += $v }
        if ($k -eq 'verify') { $r.verify = $v }
        if ($k -eq 'eject') { $r.eject = $v }
        if ($k -eq 'rescue_file') { $r.rescue_file = $v }
        if ($k -eq 'rescue_total') { $r.rescue_total = $v }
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
                    # 救援上限：必須是範圍內的整數
                    $rf = 0; $rt = 0
                    if (-not [int]::TryParse($form.rescue_file.Trim(), [ref]$rf) -or $rf -lt 30 -or $rf -gt 3600) { throw '單一檔案救援上限請填 30～3600 之間的整數（秒）。' }
                    if (-not [int]::TryParse($form.rescue_total.Trim(), [ref]$rt) -or $rt -lt 5 -or $rt -gt 600) { throw '整張光碟救援上限請填 5～600 之間的整數（分鐘）。' }
                    Save-Config -DestRoot $dest -Drives $drives -BufferMB $cfgNow.BufferMB -ReadBackVerify $verifyOn -AutoEject $ejectOn -RescueFileSeconds $rf -RescueTotalMinutes $rt
                    $saved = [pscustomobject]@{ DestRoot = $dest; Drives = $drives; BufferMB = $cfgNow.BufferMB; ReadBackVerify = $verifyOn; AutoEject = $ejectOn; RescueFileSeconds = $rf; RescueTotalMinutes = $rt }
                    $html = Build-Settings -Message "已儲存：保存位置 $dest，監看 $(if ($drives.Count) { $drives -join '、' } else { '全部光碟機' })" -Current $saved
                }
                catch {
                    $html = Build-Settings -Message $_.Exception.Message -IsError $true -Current ([pscustomobject]@{ DestRoot = $form.dest; Drives = @($form.drives); BufferMB = 1; ReadBackVerify = [bool]$form.verify; AutoEject = [bool]$form.eject; RescueFileSeconds = $form.rescue_file; RescueTotalMinutes = $form.rescue_total })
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
