#Requires -Version 5.1
<#
.SYNOPSIS
  偵測光碟機中的光碟，自動複製、逐檔校驗（SHA256），並依類別整理到外接硬碟。

.EXAMPLE
  # 常駐監看（換碟後自動處理）
  .\Archive-OpticalDisc.ps1

.EXAMPLE
  # 只處理目前已插入的光碟後結束
  .\Archive-OpticalDisc.ps1 -Once

.NOTES
  保存結構：<DestRoot>\<類別>\<卷標>_<指紋8碼>\  （含 _manifest.csv 與 _COMPLETE.txt）
  同一張光碟（檔案清單與大小相同）不會重複保存。
  校驗失敗的光碟不會產生 _COMPLETE.txt，下次插入會重新處理。
#>
param(
    [switch]$Once,
    [int]$PollSeconds = 5,
    [switch]$Benchmark       # 只測試光碟讀取速度（不保存），結束後退出
)

$ErrorActionPreference = 'Stop'

# 設定檔（保存位置、監看的光碟機、緩衝大小）；每次輪詢都會重新讀取，可在 localhost 設定頁修改
$ConfigFile = Join-Path $PSScriptRoot 'config.json'
$script:DestRoot    = 'F:\OpticalArchive'
$script:DriveFilter = @()
$script:BufferMB    = 1
$script:ReadBackVerify = $false
$script:AutoEject = $true
$ReadAttempts = 1   # 單一檔案讀取失敗就先跳過（壞檔重試只會讓光碟機卡很久）
# 兩階段：第一次插入讀失敗的檔案只略過並記錄，不救援；清潔碟面（或換光碟機）重新插入後仍讀不到，才進行救援
# 救援（每個失敗檔案只嘗試一次，逐磁區讀取，壞磁區補 0 並記錄範圍）；上限可在設定頁調整（config.json）
$script:RescueFileSeconds   = 300   # 單一檔案救援時間上限（秒）
$script:RescueTotalMinutes  = 60    # 整張碟救援總時間上限（分鐘），超過後剩下的檔案不再救援
$RescueMaxBadSectors  = 128   # 單一檔案累計壞磁區上限（2 KB 一個磁區），超過就停止該檔救援

function Get-Config {
    $cfg = [pscustomobject]@{ DestRoot = 'F:\OpticalArchive'; Drives = @(); BufferMB = 1; ReadBackVerify = $false; AutoEject = $true; RescueFileSeconds = 300; RescueTotalMinutes = 60 }
    if (Test-Path -LiteralPath $ConfigFile) {
        try {
            $c = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($c.DestRoot) { $cfg.DestRoot = [string]$c.DestRoot }
            if ($null -ne $c.Drives) { $cfg.Drives = @($c.Drives) }
            if ($c.BufferMB) { $cfg.BufferMB = [int]$c.BufferMB }
            if ($null -ne $c.ReadBackVerify) { $cfg.ReadBackVerify = [bool]$c.ReadBackVerify }
            if ($null -ne $c.AutoEject) { $cfg.AutoEject = [bool]$c.AutoEject }
            # 救援上限：單檔 30～3600 秒、整張碟 5～600 分鐘，超出範圍就用預設值
            if ($c.RescueFileSeconds -and [int]$c.RescueFileSeconds -ge 30 -and [int]$c.RescueFileSeconds -le 3600) { $cfg.RescueFileSeconds = [int]$c.RescueFileSeconds }
            if ($c.RescueTotalMinutes -and [int]$c.RescueTotalMinutes -ge 5 -and [int]$c.RescueTotalMinutes -le 600) { $cfg.RescueTotalMinutes = [int]$c.RescueTotalMinutes }
        }
        catch { }
    }
    $cfg
}

function Set-ActiveConfig {
    $cfg = Get-Config
    $script:DestRoot    = $cfg.DestRoot
    $script:DriveFilter = @($cfg.Drives | ForEach-Object { ([string]$_).ToUpper() })
    $script:BufferMB    = $cfg.BufferMB
    $script:ReadBackVerify = [bool]$cfg.ReadBackVerify
    $script:AutoEject   = [bool]$cfg.AutoEject
    $script:RescueFileSeconds  = [int]$cfg.RescueFileSeconds
    $script:RescueTotalMinutes = [int]$cfg.RescueTotalMinutes
}

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
    if (Test-Path -LiteralPath $script:DestRoot) {
        $logDir = Join-Path $script:DestRoot '_logs'
        New-Item -ItemType Directory -Force -Path $logDir | Out-Null
        $logFile = Join-Path $logDir ('archive_' + (Get-Date -Format 'yyyyMMdd') + '.log')
        Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8
    }
}

# 狀態檔（供 Serve-Status.ps1 的 localhost 狀態頁讀取）；寫入失敗不影響保存
$StateDir   = Join-Path $PSScriptRoot 'state'
$StatusFile = Join-Path $StateDir 'status.json'
$script:St  = [ordered]@{
    watcher_pid = $PID; mode = $null; state = 'starting'; heartbeat = $null
    drive = $null; label = $null; message = $null
    bytes_done = 0; bytes_total = 0; started_at = $null
}

function Set-Status {
    param([hashtable]$Changes = @{})
    foreach ($k in $Changes.Keys) { $script:St[$k] = $Changes[$k] }
    $script:St['heartbeat'] = (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')
    try {
        New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
        $tmp = "$StatusFile.tmp"
        ($script:St | ConvertTo-Json) | Set-Content -LiteralPath $tmp -Encoding UTF8
        Move-Item -LiteralPath $tmp -Destination $StatusFile -Force
    }
    catch { }
}

# 類別規則放在 categories.json（與腳本同資料夾，可上傳 GitHub）；找不到或格式錯誤時全部歸為 Other
$CategoryFile = Join-Path $PSScriptRoot 'categories.json'
function Get-CategoryRules {
    $rules = [pscustomobject]@{ Categories = @(); FileMatchRatio = 0.5; DefaultCategory = 'Other' }
    if (Test-Path -LiteralPath $CategoryFile) {
        try {
            $c = Get-Content -LiteralPath $CategoryFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $rules.Categories = @($c.Categories)
            if ($null -ne $c.FileMatchRatio) { $rules.FileMatchRatio = [double]$c.FileMatchRatio }
            if ($c.DefaultCategory) { $rules.DefaultCategory = [string]$c.DefaultCategory }
        }
        catch { Write-Log "categories.json 格式錯誤，全部歸為 Other：$($_.Exception.Message)" 'WARN' }
    }
    $rules
}

# 回傳 @{ Category; Label }：先看卷標關鍵字，判斷不出來再看檔名，最後才用預設類別
function Get-Classification {
    param([string]$Label, $Rows)
    $rules = Get-CategoryRules
    # 卷標命中類別時，若該類別設有 FolderLabelPrefix 且內層是唯一的 YYYYXX 資料夾，一律用它組成卷標（不沿用光碟上的卷標）
    $innerLabel = {
        param($c, $Rows)
        if (-not $c.FolderLabelPrefix) { return $null }
        $tops = @($Rows | Where-Object { $_.Rel -like '*\*' } | ForEach-Object { $_.Rel.Split('\')[0] } | Sort-Object -Unique)
        if ($tops.Count -eq 1 -and $tops[0] -match '^(\d{4}[A-Za-z]{2})$') { return [string]$c.FolderLabelPrefix + $tops[0] }
        return $null
    }
    foreach ($c in $rules.Categories) {
        if ($c.LabelPattern -and $Label -match $c.LabelPattern) {
            $name = & $innerLabel $c $Rows
            return @{ Category = $c.Name; Label = $(if ($name) { $name } else { $Label }) }
        }
    }
    foreach ($c in $rules.Categories) {
        if (-not $c.FilePattern -or $Rows.Count -eq 0) { continue }
        $hit = @($Rows | Where-Object { (Split-Path -Leaf $_.Rel) -match $c.FilePattern }).Count
        if (($hit / $Rows.Count) -ge $rules.FileMatchRatio) {
            $newLabel = $Label
            # 通用卷標（如「我的光碟」）改用內層唯一資料夾名稱，例如 2017Da → Option2017Da
            # 只看資料夾裡的檔案（忽略頂層的說明文件等）
            if ($c.FolderLabelPrefix) {
                $tops = @($Rows | Where-Object { $_.Rel -like '*\*' } | ForEach-Object { $_.Rel.Split('\')[0] } | Sort-Object -Unique)
                if ($tops.Count -eq 1 -and $tops[0] -match '^(\d{4}[A-Za-z]{2})$') { $newLabel = [string]$c.FolderLabelPrefix + $tops[0] }
            }
            return @{ Category = $c.Name; Label = $newLabel }
        }
    }
    return @{ Category = $rules.DefaultCategory; Label = $Label }
}
# 依所有 _COMPLETE.txt 與 _manifest.csv 重建總目錄：
#   _catalog\discs.csv  每張光碟一列（類別、卷標、檔數、大小、保存時間、位置）
#   _catalog\files.csv  每個檔案一列（屬於哪張光碟、路徑、大小、SHA256）
function Update-Catalog {
    $cat = Join-Path $DestRoot '_catalog'
    New-Item -ItemType Directory -Force -Path $cat | Out-Null
    $discs = New-Object System.Collections.Generic.List[object]
    $files = New-Object System.Collections.Generic.List[object]

    foreach ($marker in @(Get-ChildItem -LiteralPath $DestRoot -Recurse -Filter '_COMPLETE.txt' -File)) {
        $dir  = $marker.DirectoryName
        $meta = @{}
        foreach ($line in Get-Content -LiteralPath $marker.FullName -Encoding UTF8) {
            if ($line -match '^([^=]+)=(.*)$') { $meta[$matches[1]] = $matches[2] }
        }
        $rel = $dir.Substring($DestRoot.Length).TrimStart('\')
        $discs.Add([pscustomobject]@{
            Category    = $meta['category']
            Label       = $meta['label']
            Source      = $meta['source']
            Fingerprint = $meta['fingerprint']
            Files       = $meta['files']
            GB          = [math]::Round([long]$meta['bytes'] / 1GB, 3)
            Completed   = $meta['completed']
            Folder      = $rel
        })
        $mf = Join-Path $dir '_manifest.csv'
        if (Test-Path -LiteralPath $mf) {
            foreach ($row in @(Import-Csv -LiteralPath $mf)) {
                $files.Add([pscustomobject]@{
                    Category = $meta['category']
                    Label    = $meta['label']
                    Folder   = $rel
                    File     = $row.File
                    Bytes    = $row.Bytes
                    SHA256   = $row.SHA256
                })
            }
        }
    }

    $discs | Sort-Object Category, Label | Export-Csv -LiteralPath (Join-Path $cat 'discs.csv') -NoTypeInformation -Encoding UTF8
    $files | Sort-Object Category, Label, File | Export-Csv -LiteralPath (Join-Path $cat 'files.csv') -NoTypeInformation -Encoding UTF8
}

# 讀取失敗紀錄：寫入 _catalog\errors.csv（同一張碟同一檔案只有一列，之後可更新狀態）
# Status：skipped（第一輪略過）、rescued-full（救援後完整讀回）、rescued-partial（部分救回，壞區補 0 另存於 _rescue）、unreadable（救援後仍完全讀不到）
function Set-ErrorRecord {
    param([string]$Label, [string]$Source, [string]$Folder, [string]$File, [long]$Bytes, [string]$ErrorText, [string]$Status)
    try {
        $catDir = Join-Path $script:DestRoot '_catalog'
        New-Item -ItemType Directory -Force -Path $catDir | Out-Null
        $errCsv = Join-Path $catDir 'errors.csv'
        $rows = @()
        if (Test-Path -LiteralPath $errCsv) {
            $rows = @(Import-Csv -LiteralPath $errCsv -Encoding UTF8)
            foreach ($x in $rows) {
                if (-not ($x.PSObject.Properties.Name -contains 'Status')) { Add-Member -InputObject $x -NotePropertyName Status -NotePropertyValue 'skipped' }
            }
        }
        $row = $rows | Where-Object { $_.Label -eq $Label -and $_.File -eq $File } | Select-Object -First 1
        if ($row) {
            $row.Error = $ErrorText; $row.Status = $Status
        }
        else {
            $rows += [pscustomobject]@{
                Recorded = (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss'); Label = $Label; Source = $Source
                Folder = $Folder; File = $File; Bytes = $Bytes; Error = $ErrorText; Status = $Status
            }
        }
        $rows | Export-Csv -LiteralPath $errCsv -NoTypeInformation -Encoding UTF8
    }
    catch { Write-Log "寫入 errors.csv 失敗：$($_.Exception.Message)" 'WARN' }
}

# 救援讀取（每個檔案只呼叫一次）：先以 64 KB 區塊讀，失敗的區塊改逐磁區（2 KB）重讀，壞磁區補 0 並記錄範圍。
# 先寫到 $Target（暫存的 .partial）；沒有任何壞磁區時 Complete = $true，呼叫端再移到正式位置。
function Invoke-RescueFile {
    param([string]$Source, [string]$Target, [long]$Size, [int]$MaxSeconds, [int]$MaxBadSectors)
    $chunk = 64KB; $sector = 2048
    $bad = New-Object System.Collections.Generic.List[object]
    $badSectors = 0
    $aborted = $false
    $written = 0L
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $hasher = [System.Security.Cryptography.SHA256]::Create()
    $in = $null; $out = $null
    $lastTick = Get-Date
    try {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Target) | Out-Null
        $in  = [System.IO.FileStream]::new($Source, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, 1)
        $out = [System.IO.File]::Create($Target)
        $buf = New-Object byte[] $chunk
        $offset = 0L
        while ($offset -lt $Size -and -not $aborted) {
            $want = [int][Math]::Min($chunk, $Size - $offset)
            $got = -1
            try {
                $in.Seek($offset, [IO.SeekOrigin]::Begin) | Out-Null
                $got = 0
                while ($got -lt $want) {
                    $r = $in.Read($buf, $got, $want - $got)
                    if ($r -le 0) { break }
                    $got += $r
                }
            }
            catch { $got = -1 }
            if ($got -eq $want) {
                $out.Write($buf, 0, $want)
                [void]$hasher.TransformBlock($buf, 0, $want, $null, 0)
                $written += $want
                $offset += $want
            }
            else {
                # 這個區塊讀不完整：逐磁區重讀
                $pos = $offset; $end = $offset + $want
                while ($pos -lt $end) {
                    if ($sw.Elapsed.TotalSeconds -gt $MaxSeconds -or $badSectors -ge $MaxBadSectors) { $aborted = $true; break }
                    $len = [int][Math]::Min($sector, $end - $pos)
                    $g = -1
                    try {
                        $in.Seek($pos, [IO.SeekOrigin]::Begin) | Out-Null
                        $g = $in.Read($buf, 0, $len)
                    }
                    catch { $g = -1 }
                    if ($g -ne $len) {
                        [Array]::Clear($buf, 0, $len)
                        $badSectors++
                        $last = if ($bad.Count -gt 0) { $bad[$bad.Count - 1] } else { $null }
                        if ($last -and ($last.Offset + $last.Length) -eq $pos) { $last.Length += $len }
                        else { $bad.Add([pscustomobject]@{ Offset = $pos; Length = [long]$len }) }
                    }
                    $out.Write($buf, 0, $len)
                    [void]$hasher.TransformBlock($buf, 0, $len, $null, 0)
                    $written += $len
                    $pos += $len
                    if (((Get-Date) - $lastTick).TotalSeconds -ge 3) { Set-Status @{}; $lastTick = Get-Date }
                }
                $offset = $pos
            }
            if ($sw.Elapsed.TotalSeconds -gt $MaxSeconds) { $aborted = $true }
            if (((Get-Date) - $lastTick).TotalSeconds -ge 3) { Set-Status @{}; $lastTick = Get-Date }
        }
        if ($aborted -and $offset -lt $Size) {
            # 因時間或壞磁區上限提早結束：其餘部分視為未讀取
            $bad.Add([pscustomobject]@{ Offset = $offset; Length = [long]($Size - $offset) })
        }
        [void]$hasher.TransformFinalBlock($buf, 0, 0)
    }
    finally {
        if ($out) { $out.Dispose() }
        if ($in) { $in.Dispose() }
    }
    [pscustomobject]@{
        Complete = ($bad.Count -eq 0 -and $written -eq $Size)
        Hash     = $(if ($hasher.Hash) { [BitConverter]::ToString($hasher.Hash).Replace('-', '') } else { $null })
        Bad      = $bad
        Written  = $written
        Aborted  = $aborted
        Seconds  = [math]::Round($sw.Elapsed.TotalSeconds)
    }
}

# 由救援壞區對照檔（.badranges.txt）算出「確實讀回的位元組數」＝原始大小 − 所有壞區長度（含因時間上限未讀的部分）
function Get-GoodBytes {
    param([string]$MapFile)
    try {
        $size = 0L; $bad = 0L
        foreach ($line in (Get-Content -LiteralPath $MapFile -Encoding UTF8)) {
            if ($line -match '^原始大小：(\d+)') { $size = [long]$matches[1] }
            elseif ($line -match '^偏移 \d+，長度 (\d+)') { $bad += [long]$matches[1] }
        }
        if ($size -le 0) { return -1L }
        return ($size - $bad)
    }
    catch { return -1L }
}

# 每張碟的起訖時間：結束時（完整／部分／失敗）寫一行「開始、結束、耗時」，開始時另有「開始保存」一行，方便事後對照
function Write-DiscTiming {
    param([string]$Kind, [string]$Label, [datetime]$Start)
    $end = Get-Date
    Write-Log ('{0}：[{1}] 開始 {2}，結束 {3}，耗時 {4:N1} 分' -f $Kind, $Label, $Start.ToString('yyyy-MM-dd HH:mm:ss'), $end.ToString('yyyy-MM-dd HH:mm:ss'), ($end - $Start).TotalMinutes)
}

# 退出光碟（透過檔案總管的「退出」動作）；等待最多 15 秒確認光碟已退出，失敗只記錄警告
function Invoke-EjectDisc {
    param([string]$DriveLetter)
    try {
        $item = (New-Object -ComObject Shell.Application).Namespace(17).ParseName("$DriveLetter\")
        if (-not $item) { throw "找不到光碟機 $DriveLetter" }
        $item.InvokeVerb('Eject')
        for ($i = 0; $i -lt 15; $i++) {
            Start-Sleep -Seconds 1
            $vol = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$DriveLetter'"
            if (-not ($vol.Size -gt 0)) {
                Write-Log "已自動退出光碟：$DriveLetter，可以換下一張"
                return
            }
        }
        Write-Log "已送出退片指令，但 15 秒內未偵測到 $DriveLetter 退出，請手動取出" 'WARN'
    }
    catch {
        Write-Log "自動退片失敗（$DriveLetter），請手動取出：$($_.Exception.Message)" 'WARN'
    }
}

function Get-OpticalDiscs {
    # DriveType 5 = 光碟機；Size 為 null 代表沒有光碟；依設定篩選要監看的光碟機（空 = 全部）
    $discs = @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=5' | Where-Object { $_.Size -gt 0 })
    if ($script:DriveFilter.Count -gt 0) {
        $discs = @($discs | Where-Object { $script:DriveFilter -contains $_.DeviceID })
    }
    $discs
}

# 測速：對光碟上最大的檔案，用不同區塊大小各讀 32 MB（每次換不同位置，避免系統快取干擾）
function Invoke-Benchmark {
    $disc = Get-OpticalDiscs | Select-Object -First 1
    if (-not $disc) { throw '找不到已插入的光碟' }
    $root = "$($disc.DeviceID)\"
    $big  = Get-ChildItem -LiteralPath $root -Recurse -File | Sort-Object Length -Descending | Select-Object -First 1
    if (-not $big -or $big.Length -lt 64MB) { throw '光碟上沒有足夠大的檔案（需 64 MB 以上）可測速' }
    $step = [long][math]::Floor(($big.Length - 32MB) / 4)   # 5 個讀取位置平均分布，且都在檔案範圍內

    Write-Host "測速檔案：$($big.FullName)（$([math]::Round($big.Length/1MB)) MB）"
    $sizesKB = @(64, 256, 1024, 4096, 16384)
    $i = 0
    foreach ($kb in $sizesKB) {
        $buf   = New-Object byte[] ($kb * 1KB)
        $offset = [long]$i * $step
        $fs    = [System.IO.FileStream]::new($big.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, [int]($kb * 1KB), [IO.FileOptions]::SequentialScan)
        $fs.Seek($offset, [IO.SeekOrigin]::Begin) | Out-Null
        $total = 0L
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($total -lt 32MB) {
            $n = $fs.Read($buf, 0, $buf.Length)
            if ($n -le 0) { break }
            $total += $n
        }
        $sw.Stop()
        $fs.Dispose()
        Write-Host ('區塊 {0,6} KB：{1,6:N2} MB/s（讀 {2} MB，{3:N1} 秒）' -f $kb, ($total / 1MB / $sw.Elapsed.TotalSeconds), [math]::Round($total / 1MB), $sw.Elapsed.TotalSeconds)
        $i++
    }
}

function Invoke-ArchiveDisc {
    param([string]$DriveLetter)

    $discStart = Get-Date
    $script:DiscStart = $discStart   # 供主流程在失敗時寫入起訖時間

    if (-not (Test-Path -LiteralPath $DestRoot)) {
        throw "找不到保存根目錄 $DestRoot（外接硬碟是否已接上？）"
    }

    $vol   = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$DriveLetter'"
    $label = if ($vol.VolumeName) { $vol.VolumeName } else { 'NoLabel' }
    $root  = "$DriveLetter\"

    $rows = @(Get-ChildItem -LiteralPath $root -Recurse -File -Force | ForEach-Object {
        [pscustomobject]@{
            Rel  = $_.FullName.Substring($root.Length)
            Size = [long]$_.Length
            Full = $_.FullName
        }
    })
    if ($rows.Count -eq 0) { throw "光碟 $DriveLetter 沒有任何檔案" }

    # 指紋：檔案相對路徑 + 大小 的 SHA256 前 8 碼，用來辨識是否為同一張光碟
    $fpText = ($rows | Sort-Object Rel | ForEach-Object { '{0}|{1}' -f $_.Rel, $_.Size }) -join "`n"
    $sha    = [System.Security.Cryptography.SHA256]::Create()
    $fp     = ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($fpText)))).Replace('-', '').Substring(0, 8)

    $cls = Get-Classification -Label $label -Rows $rows
    $category = $cls.Category; $label = $cls.Label
    $safeLabel = ($label -replace '[\\/:*?"<>|]', '_').Trim()
    if (-not $safeLabel) { $safeLabel = 'NoLabel' }
    $dest   = Join-Path $DestRoot (Join-Path $category ('{0}_{1}' -f $safeLabel, $fp))
    # 依指紋找整個保存區（<類別>\<卷標>_<指紋>）：分類或卷標規則改過時，同一張碟仍視為已保存／沿用原資料夾續傳
    $existing = @(Get-ChildItem -LiteralPath $DestRoot -Directory | Where-Object { $_.Name -notlike '_*' } |
        ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Directory -Filter "*_$fp" })
    # 防指紋碰撞：已保存資料夾的 _manifest.csv 每一筆（路徑、大小）都要在這張碟上，完整保存的筆數還要相同
    $discSet = @{}; foreach ($r in $rows) { $discSet[$r.Rel] = $r.Size }
    $existing = @($existing | Where-Object {
        $d = $_
        $mf = Join-Path $d.FullName '_manifest.csv'
        if (-not (Test-Path -LiteralPath $mf)) { return $false }
        $m = @(Import-Csv -LiteralPath $mf)
        $same = @($m | Where-Object { $discSet.ContainsKey($_.File) -and [long]$_.Bytes -eq $discSet[$_.File] }).Count -eq $m.Count
        if ($same -and (Test-Path -LiteralPath (Join-Path $d.FullName '_COMPLETE.txt'))) { $same = $m.Count -eq $rows.Count }
        if (-not $same) { Write-Log "資料夾指紋相同但檔案清單不符，不視為同一張碟：$($d.FullName)" 'WARN' }
        $same
    })
    $hit = $existing | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName '_COMPLETE.txt') } | Select-Object -First 1
    if (-not $hit) { $hit = $existing | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName '_PARTIAL.txt') } | Select-Object -First 1 }
    if ($hit -and $hit.FullName -ne $dest) {
        Write-Log "同指紋 $fp 已有保存資料夾，沿用：$($hit.FullName)（依目前規則應為 $dest）"
        $dest = $hit.FullName
    }
    $marker = Join-Path $dest '_COMPLETE.txt'

    if (Test-Path -LiteralPath $marker) {
        Write-Log "已保存且校驗完成，略過：$dest"
        Set-Status @{ state = 'skipped'; message = "已保存過，略過：$label" }
        return
    }

    # 空間檢查（保留 5% 餘量）
    $need = [long](($rows | Measure-Object -Property Size -Sum).Sum)
    $free = (Get-PSDrive -Name $DestRoot.Substring(0, 1)).Free
    if ($free -lt ($need * 1.05)) {
        throw "外接硬碟空間不足：需要 $([math]::Round($need/1GB,2)) GB，可用 $([math]::Round($free/1GB,2)) GB"
    }

    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    Write-Log ("開始保存：[{0}]（來源 {1}，{2} 檔，{3:N2} GB，開始時間 {4}）" -f $label, $DriveLetter, $rows.Count, ($need / 1GB), $discStart.ToString('yyyy-MM-dd HH:mm:ss'))

    # 1) 光碟只讀一次：邊讀邊寫入目的地，同時計算來源 SHA256
    $srcHash = @{}
    $copyStart = Get-Date
    $copied    = 0L
    $lastTick  = Get-Date
    Set-Status @{ state = 'copying'; label = $label; drive = $DriveLetter; message = $null
                  bytes_done = 0; bytes_total = $need; started_at = (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')
                  rescue_total = 0; rescue_index = 0; rescue_file = $null
                  rescue_ok = 0; rescue_partial = 0; rescue_failed = 0; rescue_skipped = 0 }
    $buf = New-Object byte[] ($BufferMB * 1MB)
    $buf2 = New-Object byte[] ($BufferMB * 1MB)
    # 續傳：上次部分保存留下的 _manifest.csv 記錄了已成功保存的檔案，這次不重讀
    $resume = @{}
    $manifestPath = Join-Path $dest '_manifest.csv'
    if ((Test-Path -LiteralPath (Join-Path $dest '_PARTIAL.txt')) -and (Test-Path -LiteralPath $manifestPath)) {
        foreach ($m in @(Import-Csv -LiteralPath $manifestPath)) { $resume[$m.File] = $m.SHA256 }
    }
    $resumed = 0
    $failed = New-Object System.Collections.Generic.List[object]
    # 這張碟是否為「重新插入」：上次留下 _PARTIAL.txt 代表已經失敗過一次，這次仍失敗才救援
    $isRetry = Test-Path -LiteralPath (Join-Path $dest '_PARTIAL.txt')
    # 先前記錄為失敗的檔案：這次若讀成功，要把紀錄更新為 recovered
    $prevErr = @{}
    try {
        $errCsvPath = Join-Path $script:DestRoot '_catalog\errors.csv'
        if (Test-Path -LiteralPath $errCsvPath) {
            foreach ($pe in @(Import-Csv -LiteralPath $errCsvPath -Encoding UTF8)) {
                if ($pe.Label -eq $label -and $pe.Status -ne 'recovered') { $prevErr[$pe.File] = $true }
            }
        }
    }
    catch { }
    if ($isRetry) { Write-Log "重新插入：[$label] 只補讀上次失敗的檔案；這次仍讀不到的才會進行救援" 'WARN' }
    foreach ($r in $rows) {
        $target = Join-Path $dest $r.Rel
        if ($resume.ContainsKey($r.Rel) -and (Test-Path -LiteralPath $target) -and (Get-Item -LiteralPath $target).Length -eq $r.Size) {
            $srcHash[$r.Rel] = $resume[$r.Rel]
            $copied += $r.Size
            $resumed++
            continue
        }
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
        $ok = $false
        $lastErr = ''
        # 讀取失敗（例如光碟暫時讀不穩）時重試；每次重試都從頭重讀此檔
        for ($attempt = 1; $attempt -le $ReadAttempts -and -not $ok; $attempt++) {
            $hasher = [System.Security.Cryptography.SHA256]::Create()
            $in = $null
            $out = $null
            try {
                # SequentialScan 提示系統順序讀取，減少光碟機來回跳動
                $in = [System.IO.FileStream]::new($r.Full, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, [int]($BufferMB * 1MB), [IO.FileOptions]::SequentialScan)
                # 光碟上的唯讀檔會連同唯讀屬性被複製，覆寫前先清除唯讀屬性
                if (Test-Path -LiteralPath $target) { (Get-Item -LiteralPath $target).Attributes = 'Normal' }
                $out = [System.IO.File]::Create($target)
                # 讀寫重疊：寫入目前這塊時，同時讀取下一塊（光碟讀取是瓶頸，可隱藏寫入時間）
                $cur = $buf; $nxt = $buf2
                $n = $in.Read($cur, 0, $cur.Length)
                while ($n -gt 0) {
                    $rt = $in.ReadAsync($nxt, 0, $nxt.Length)
                    $out.Write($cur, 0, $n)
                    [void]$hasher.TransformBlock($cur, 0, $n, $null, 0)
                    $copied += $n
                    if (((Get-Date) - $lastTick).TotalSeconds -ge 3) {
                        Set-Status @{ bytes_done = $copied }
                        $lastTick = Get-Date
                    }
                    $n = $rt.GetAwaiter().GetResult()
                    $tmp = $cur; $cur = $nxt; $nxt = $tmp
                }
                [void]$hasher.TransformFinalBlock($buf, 0, 0)
                $srcHash[$r.Rel] = [BitConverter]::ToString($hasher.Hash).Replace('-', '')
                $ok = $true
            }
            catch {
                $lastErr = ($_.Exception.Message -replace '\s+', ' ').Trim()
                if ($attempt -lt $ReadAttempts) {
                    Write-Log "讀取失敗，第 $attempt 次重試：$($r.Rel)：$lastErr" 'WARN'
                    Start-Sleep -Seconds 2
                }
            }
            finally {
                if ($out) { $out.Dispose() }
                if ($in) { $in.Dispose() }
                $hasher.Dispose()
                # 失敗的這次留下的不完整檔案要刪除
                if (-not $ok -and (Test-Path -LiteralPath $target)) { Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue }
            }
        }
        if ($ok -and $prevErr.ContainsKey($r.Rel)) {
            Write-Log "重讀成功：$($r.Rel) 已完整讀回並收錄（先前為失敗檔案）" 'INFO'
            if (Test-Path -LiteralPath (Join-Path $dest ('_rescue\' + $r.Rel + '.partial'))) {
                Write-Log "  註：_rescue\$($r.Rel).partial 為先前的部分救回結果，已被這份完整檔案取代，可自行清除" 'INFO'
            }
            Set-ErrorRecord -Label $label -Source $DriveLetter -Folder (Split-Path -Leaf $dest) -File $r.Rel -Bytes $r.Size -ErrorText '重新插入後重讀成功（完整讀回）' -Status 'recovered'
        }
        if (-not $ok) {
            $skipNote = if ($isRetry) { '全部讀完後會救援一次' } else { '第一次讀取失敗，不救援；清潔後重新插入仍失敗才會救援' }
            Write-Log "讀取失敗，先略過此檔（$skipNote）：$($r.Rel)：$lastErr" 'ERROR'
            $failed.Add([pscustomobject]@{ File = $r.Rel; Bytes = $r.Size; Full = $r.Full; Error = $lastErr })
            # 立刻寫入紀錄（即使腳本之後被中途停止，也留得下來）
            Set-ErrorRecord -Label $label -Source $DriveLetter -Folder (Split-Path -Leaf $dest) -File $r.Rel -Bytes $r.Size -ErrorText $lastErr -Status 'skipped'
        }
    }

    # 1b) 救援：只有「重新插入後仍讀不到」的檔案才救援（第一次插入讀失敗只略過並記錄，讓使用者先清潔碟面或換光碟機）
    #     對每個失敗檔案各嘗試一次容錯讀取（逐磁區、壞磁區補 0）
    #     完整讀回 → 放進正式位置並納入校驗；部分讀回 → 另存 _rescue\（附壞區範圍），仍列為失敗，不當作完整資料
    #     已有舊的救援結果時，新結果讀回的內容較多才取代（舊的改名保留），否則保留舊的
    if ($failed.Count -gt 0 -and -not $isRetry) {
        Write-Log "第一次讀取：$($failed.Count) 個檔案讀取失敗，已略過並記錄，這次不救援。請取出光碟清潔碟面（或換光碟機／USB 埠）後重新插入；重新插入後仍讀不到的才會救援。" 'WARN'
    }
    if ($failed.Count -gt 0 -and $isRetry) {
        $rescueStart = Get-Date
        $rescueDir   = Join-Path $dest '_rescue'
        $stillFailed = New-Object System.Collections.Generic.List[object]
        $nTotal = $failed.Count; $nIdx = 0
        $nOk = 0; $nPart = 0; $nFail = 0; $nSkip = 0
        $rescueStartText = $rescueStart.ToString('yyyy-MM-ddTHH:mm:ss')
        Write-Log "重新插入後仍有 $nTotal 個檔案讀取失敗，開始救援（每檔最多 $($script:RescueFileSeconds) 秒、總共最多 $($script:RescueTotalMinutes) 分鐘）" 'WARN'
        foreach ($x in $failed) {
            $nIdx++
            if (((Get-Date) - $rescueStart).TotalMinutes -ge $script:RescueTotalMinutes) {
                Write-Log "救援總時間已達 $($script:RescueTotalMinutes) 分鐘，不再救援：$($x.File)" 'WARN'
                $x.Error = "$($x.Error)（未救援：超過救援總時間上限）"
                $stillFailed.Add($x)
                $nSkip++
                Set-ErrorRecord -Label $label -Source $DriveLetter -Folder (Split-Path -Leaf $dest) -File $x.File -Bytes $x.Bytes -ErrorText $x.Error -Status 'skipped'
                continue
            }
            # 救援進度（供 localhost 狀態頁的「資料救援」區塊顯示）
            Set-Status @{
                state = 'rescuing'; message = "救援讀取 $nIdx/$nTotal：$($x.File)"
                rescue_total = $nTotal; rescue_index = $nIdx; rescue_file = $x.File
                rescue_started = $rescueStartText; rescue_file_started = (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')
                rescue_file_limit_sec = $script:RescueFileSeconds; rescue_total_limit_min = $script:RescueTotalMinutes
                rescue_ok = $nOk; rescue_partial = $nPart; rescue_failed = $nFail; rescue_skipped = $nSkip
            }
            $partial = Join-Path $rescueDir ($x.File + '.partial')
            $newPartial = $partial + '.new'     # 先寫到暫存檔，確認比舊結果好才取代，避免覆蓋掉先前較好的救援結果
            $res = $null
            try { $res = Invoke-RescueFile -Source $x.Full -Target $newPartial -Size $x.Bytes -MaxSeconds $script:RescueFileSeconds -MaxBadSectors $RescueMaxBadSectors }
            catch { $x.Error = "$($x.Error)；救援執行失敗：$(($_.Exception.Message -replace '\s+', ' ').Trim())" }
            $hasOld = Test-Path -LiteralPath $partial
            if ($res -and $res.Complete) {
                $final = Join-Path $dest $x.File
                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $final) | Out-Null
                Move-Item -LiteralPath $newPartial -Destination $final -Force
                $srcHash[$x.File] = $res.Hash
                $nOk++
                Write-Log "救援成功（完整讀回）：$($x.File)（$($res.Seconds) 秒）"
                Set-ErrorRecord -Label $label -Source $DriveLetter -Folder (Split-Path -Leaf $dest) -File $x.File -Bytes $x.Bytes -ErrorText "第一輪讀取失敗：$($x.Error)；救援後完整讀回" -Status 'rescued-full'
            }
            elseif ($res -and $res.Written -gt 0) {
                $mapFile = $partial + '.badranges.txt'
                $newGood = [long]$x.Bytes - [long](($res.Bad | Measure-Object -Property Length -Sum).Sum)
                $oldGood = if ($hasOld -and (Test-Path -LiteralPath $mapFile)) { Get-GoodBytes -MapFile $mapFile } else { -1L }
                if ($hasOld -and $oldGood -ge $newGood) {
                    # 這次讀回的內容不比上次多：保留上次的結果，丟掉這次的暫存檔
                    Remove-Item -LiteralPath $newPartial -Force -ErrorAction SilentlyContinue
                    Write-Log "救援結果沒有比上次好（這次 $newGood 位元組，上次 $oldGood 位元組），保留上次的結果：$($x.File)" 'WARN'
                    $x.Error = "$($x.Error)；救援：這次讀回 $newGood 位元組，未超過上次的 $oldGood，保留上次結果於 _rescue\$($x.File).partial（壞區補 0，不可當完整資料）"
                }
                else {
                    if ($hasOld) {
                        # 舊結果改名保留（帶時間），不刪除
                        $ts = Get-Date -Format 'yyyyMMdd-HHmmss'
                        Move-Item -LiteralPath $partial -Destination ($partial + ".$ts.old") -Force
                        if (Test-Path -LiteralPath $mapFile) { Move-Item -LiteralPath $mapFile -Destination ($partial + ".$ts.old.badranges.txt") -Force }
                        Write-Log "新的救援結果讀回較多（這次 $newGood 位元組，上次 $oldGood 位元組），舊結果已改名保留為 .$ts.old：$($x.File)" 'INFO'
                    }
                    Move-Item -LiteralPath $newPartial -Destination $partial -Force
                    $badTxt = @($res.Bad | ForEach-Object { '偏移 {0}，長度 {1}' -f $_.Offset, $_.Length })
                    @("來源：$($x.File)", "原始大小：$($x.Bytes)", "已寫入：$($res.Written)", "壞區（補 0，內容不可信）：") + $badTxt | Set-Content -LiteralPath $mapFile -Encoding UTF8
                    $x.Error = "$($x.Error)；救援：部分讀回 $($res.Written)/$($x.Bytes) 位元組，壞區 $($res.Bad.Count) 段，另存 _rescue\$($x.File).partial（壞區補 0，不可當完整資料）"
                }
                $nPart++
                Write-Log "救援部分成功：$($x.File)，壞區 $($res.Bad.Count) 段（$($res.Seconds) 秒），另存於 _rescue" 'WARN'
                Set-ErrorRecord -Label $label -Source $DriveLetter -Folder (Split-Path -Leaf $dest) -File $x.File -Bytes $x.Bytes -ErrorText $x.Error -Status 'rescued-partial'
                $stillFailed.Add($x)
            }
            else {
                if (Test-Path -LiteralPath $newPartial) { Remove-Item -LiteralPath $newPartial -Force -ErrorAction SilentlyContinue }
                if ($hasOld) {
                    # 這次完全讀不到，但先前有部分救援結果：仍保留，狀態維持部分救回
                    $x.Error = "$($x.Error)；這次救援完全讀不到，保留先前部分救回的結果於 _rescue\$($x.File).partial（壞區補 0，不可當完整資料）"
                    $nPart++
                    Write-Log "救援這次完全讀不到，保留先前的部分結果：$($x.File)" 'WARN'
                    Set-ErrorRecord -Label $label -Source $DriveLetter -Folder (Split-Path -Leaf $dest) -File $x.File -Bytes $x.Bytes -ErrorText $x.Error -Status 'rescued-partial'
                }
                else {
                    $x.Error = "$($x.Error)；救援後仍完全讀不到"
                    $nFail++
                    Write-Log "救援失敗（完全讀不到）：$($x.File)" 'ERROR'
                    Set-ErrorRecord -Label $label -Source $DriveLetter -Folder (Split-Path -Leaf $dest) -File $x.File -Bytes $x.Bytes -ErrorText $x.Error -Status 'unreadable'
                }
                $stillFailed.Add($x)
            }
        }
        $failed = $stillFailed
        # 救援結束：清掉進行中的欄位，保留最後的結果數字供狀態頁顯示
        Set-Status @{ rescue_total = 0; rescue_file = $null; rescue_index = 0
                      rescue_ok = $nOk; rescue_partial = $nPart; rescue_failed = $nFail; rescue_skipped = $nSkip }
    }
    # 2) 逐檔校驗（目的地在硬碟上讀取，速度快）：存在、大小、SHA256
    # 校驗期間更新狀態（同時更新心跳），避免狀態頁誤判為已停止
    Set-Status @{ state = 'verifying'; bytes_done = $need }
    $failedSet = @{}; foreach ($x in $failed) { $failedSet[$x.File] = $true }
    $bad = @()
    foreach ($r in $rows) {
        Set-Status @{ state = 'verifying' }
        if ($failedSet.ContainsKey($r.Rel)) { continue }
        $d = Join-Path $dest $r.Rel
        if (-not (Test-Path -LiteralPath $d)) { $bad += "缺檔 $($r.Rel)"; continue }
        if ((Get-Item -LiteralPath $d).Length -ne $r.Size) { $bad += "大小不符 $($r.Rel)"; continue }
        if ($script:ReadBackVerify) {
            $h = (Get-FileHash -LiteralPath $d -Algorithm SHA256).Hash
            if ($h -ne $srcHash[$r.Rel]) { $bad += "雜湊不符 $($r.Rel)" }
        }
    }
    if ($bad.Count -gt 0) {
        $bad | ForEach-Object { Write-Log $_ 'ERROR' }
        throw "校驗失敗 $($bad.Count) 筆，未寫入 _COMPLETE.txt，下次插入會重新處理"
    }

    # 有檔案讀取失敗：保存其餘檔案（已校驗），記錄失敗檔案，不寫入完成標記
    if ($failed.Count -gt 0) {
        $okRows = @($rows | Where-Object { -not $failedSet.ContainsKey($_.Rel) })
        $okRows | ForEach-Object {
            [pscustomobject]@{ File = $_.Rel; Bytes = $_.Size; SHA256 = $srcHash[$_.Rel] }
        } | Export-Csv -LiteralPath (Join-Path $dest '_manifest.csv') -NoTypeInformation -Encoding UTF8
        $partLines = @(
            "光碟：$label（來源 $DriveLetter，類別 $category，指紋 $fp）"
            "開始時間：$($discStart.ToString('yyyy-MM-dd HH:mm:ss'))"
            "保存時間：$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')（結束）"
            $(if ($isRetry) { "狀態：部分保存（重新插入後仍失敗，已救援），$($failed.Count) 個檔案仍讀取失敗，其餘檔案已保存並校驗" } else { "狀態：部分保存（第一次讀取，尚未救援），$($failed.Count) 個檔案讀取失敗已略過，其餘檔案已保存並校驗" })
            ''
            '讀取失敗的檔案：'
        )
        $partLines += @($failed | ForEach-Object { '{0}  錯誤：{1}' -f $_.File, $_.Error })
        $partLines += @(
            ''
            '建議（實體處理）：取出光碟檢查並清潔碟面（柔軟無塵布，從中心向外直線輕擦）、換另一台光碟機或換 USB 埠後重新插入；'
            '重新插入只會補讀上面失敗的檔案；重新插入後仍讀不到的才會進行救援。詳見 README.md「光碟讀不到時怎麼辦」。_rescue\ 內補 0 的檔案不可當完整資料。'
        )
        $partLines | Set-Content -LiteralPath (Join-Path $dest '_PARTIAL.txt') -Encoding UTF8

        # 失敗紀錄已在失敗當下與救援後寫入 _catalog\errors.csv（Set-ErrorRecord），這裡不需要再寫
        if ($isRetry) {
            Write-Log "部分保存：[$label] 重新插入後仍有 $($failed.Count) 個檔案讀取失敗（已救援），已記錄於 _catalog\errors.csv 與該碟的 _PARTIAL.txt，部分救回的內容在 _rescue\" 'ERROR'
        }
        else {
            Write-Log "部分保存：[$label] 第一次讀取有 $($failed.Count) 個檔案讀取失敗（已略過、尚未救援），已記錄於 _catalog\errors.csv 與該碟的 _PARTIAL.txt" 'ERROR'
        }
        Write-DiscTiming '結束保存（部分）' $label $discStart
        Write-Log "建議：取出光碟檢查並清潔碟面、換另一台光碟機或換 USB 埠後重新插入，重新插入只會補讀失敗的檔案，仍讀不到才會救援（詳見 README「光碟讀不到時怎麼辦」）" 'WARN'
        $partMsg = if ($isRetry) { "部分保存：$label，重新插入後仍有 $($failed.Count) 個檔案讀取失敗（已救援並記錄），其餘已保存" }
                   else { "部分保存：$label，$($failed.Count) 個檔案讀取失敗（已略過並記錄，尚未救援）。請清潔碟面或換光碟機後重新插入，仍失敗才會救援" }
        Set-Status @{ state = 'partial'; message = $partMsg; attempt = $(if ($isRetry) { 'retry' } else { 'first' }) }
        return
    }
    if ($resumed -gt 0) { Write-Log "續傳：[$label] 略過上次已保存的 $resumed 個檔案" }
    # 4) 寫入清單與完成標記（補齊後清除舊的部分保存標記）
    Remove-Item -LiteralPath (Join-Path $dest '_PARTIAL.txt') -Force -ErrorAction SilentlyContinue
    $rows | ForEach-Object {
        [pscustomobject]@{ File = $_.Rel; Bytes = $_.Size; SHA256 = $srcHash[$_.Rel] }
    } | Export-Csv -LiteralPath (Join-Path $dest '_manifest.csv') -NoTypeInformation -Encoding UTF8

    # 每張光碟的內容摘要（依頂層資料夾／檔案彙總）
    $sumLines = @(
        "光碟：$label（來源 $DriveLetter，類別 $category，指紋 $fp）"
        "保存時間：$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
        "總計：$($rows.Count) 檔，$([math]::Round($need/1GB,3)) GB"
        ''
        '頂層項目（資料夾／檔案）：'
    )
    $sumLines += @($rows | Group-Object { $_.Rel.Split('\')[0] } | ForEach-Object {
        '{0}  {1} 檔  {2:N1} MB' -f $_.Name, $_.Count, ((($_.Group | Measure-Object -Property Size -Sum).Sum) / 1MB)
    })
    $sumLines | Set-Content -LiteralPath (Join-Path $dest '_summary.txt') -Encoding UTF8

    @(
        "label=$label"
        "source=$DriveLetter"
        "category=$category"
        "fingerprint=$fp"
        "files=$($rows.Count)"
        "bytes=$need"
        "started=$($discStart.ToString('o'))"
        "completed=$(Get-Date -Format o)"
        "verified=$(if ($script:ReadBackVerify) { 'yes' } else { 'no' })"
    ) | Set-Content -LiteralPath $marker -Encoding UTF8

    $sec = ((Get-Date) - $copyStart).TotalSeconds
    $doneMsg = "完成：[{0}]（{1} 檔，{2:N2} GB，耗時 {3:N1} 分，平均 {4:N2} MB/s，已校驗）" -f $label, $rows.Count, ($need / 1GB), ($sec / 60), ($need / 1MB / $sec)
    $doneMsg += if ($script:ReadBackVerify) { '' } else { '（快速保存，未回讀校驗）' }
    Write-Log ($doneMsg + " -> $dest")
    Write-DiscTiming '結束保存（完整）' $label $discStart
    Update-Catalog
    Set-Status @{ state = 'done'; bytes_done = $need; message = $doneMsg }
}

# ---- 主流程 ----
if (-not (Test-Path -LiteralPath $ConfigFile)) {
    [pscustomobject]@{ DestRoot = 'F:\OpticalArchive'; Drives = @(); BufferMB = 1; ReadBackVerify = $false; AutoEject = $true; RescueFileSeconds = 300; RescueTotalMinutes = 60 } |
        ConvertTo-Json | Set-Content -LiteralPath $ConfigFile -Encoding UTF8
}
Set-ActiveConfig

if ($Benchmark) {
    Invoke-Benchmark
    exit 0
}

# 單一實例鎖：避免排程常駐程式與手動 -Once 同時處理同一張光碟
$mutex = New-Object System.Threading.Mutex($false, 'Local\OpticalArchiveWatcher')
if (-not $mutex.WaitOne(0)) {
    Write-Host '已有另一個保存程式在執行，本次結束。'
    exit 0
}

if (Test-Path -LiteralPath $DestRoot) { Update-Catalog }   # 啟動時重建總目錄

$seen = @{}   # 鍵 = 光碟機代號|磁碟區序號；光碟取出後移除，重新插入可再次處理
Set-Status @{ mode = $(if ($Once) { 'once' } else { 'watch' }); state = 'idle' }

do {
    # 每次輪詢重新讀取設定，設定頁的修改會在約 5 秒內套用（正在保存中的碟不受影響）
    $prevDest   = $script:DestRoot
    $prevDrives = $script:DriveFilter -join ','
    Set-ActiveConfig
    if ($script:DestRoot -ne $prevDest -or ($script:DriveFilter -join ',') -ne $prevDrives) {
        $drvText = if ($script:DriveFilter.Count) { $script:DriveFilter -join '、' } else { '全部光碟機' }
        Write-Log "設定已更新：保存位置 $($script:DestRoot)，監看 $drvText"
    }

    $present = @{}
    foreach ($disc in Get-OpticalDiscs) {
        $key = '{0}|{1}' -f $disc.DeviceID, $disc.VolumeSerialNumber
        $present[$key] = $true
        if (-not $seen.ContainsKey($key)) {
            $seen[$key] = 'processing'
            $script:DiscStart = $null
            Set-Status @{ state = 'detected'; drive = $disc.DeviceID; label = $disc.VolumeName; message = $null }
            try {
                Invoke-ArchiveDisc -DriveLetter $disc.DeviceID
                $seen[$key] = 'done'
                # 完整保存（done）、先前已完整保存（skipped）、部分保存（partial，方便取出清潔碟面後重插）都會退片；失敗時留在光碟機
                if ($script:AutoEject -and $script:St['state'] -in @('done', 'skipped', 'partial')) {
                    Invoke-EjectDisc -DriveLetter $disc.DeviceID
                }
            }
            catch {
                $seen[$key] = 'failed'
                Write-Log "處理 $($disc.DeviceID) 失敗：$($_.Exception.Message)" 'ERROR'
                if ($script:DiscStart) { Write-DiscTiming '結束保存（失敗）' $disc.VolumeName $script:DiscStart }
                Set-Status @{ state = 'failed'; message = $_.Exception.Message }
            }
        }
    }

    foreach ($k in @($seen.Keys)) {
        if (-not $present.ContainsKey($k)) { $seen.Remove($k) }
    }

    # 沒有光碟時回到待機；有光碟時只更新心跳（讓狀態頁知道監看程式還活著）
    if ($present.Count -eq 0 -and $script:St['state'] -ne 'idle') {
        Set-Status @{ state = 'idle'; drive = $null; label = $null; message = $null; bytes_done = 0; bytes_total = 0 }
    }
    else { Set-Status @{} }

    if ($Once) { break }
    Start-Sleep -Seconds $PollSeconds
} while ($true)

