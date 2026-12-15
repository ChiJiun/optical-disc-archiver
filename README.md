# Optical Disc Archiver

在 Windows 上，光碟機偵測到光碟就自動複製到外接硬碟，逐檔以 SHA256 校驗，並提供 localhost 狀態頁與設定頁。適合一次要保存大量光碟（例如交易所分時資料）的情境。

## 功能

- **自動偵測**：常駐監看所有光碟機（或只監看你勾選的），換碟後自動保存。
- **只讀一次光碟**：邊讀邊寫入並計算來源 SHA256。
- **校驗方式**（設定頁切換）：
  - *快速保存*（預設）：只確認檔案大小，不回讀外接硬碟，完成標記 erified=no。
  - *回讀校驗*：寫入後逐檔回讀外接硬碟比對 SHA256，較慢但能偵測寫入錯誤，完成標記 erified=yes。
- **依類別整理**：依卷標關鍵字分到 `Options`、`Futures`、`Listed`、`OTC`、`Other`，可自行修改。
- **防重複**：同一張碟（檔案清單相同）不會重複保存。判斷依據是指紋，會在整個保存位置找 `*_<指紋>` 資料夾，所以分類或卷標規則改過、資料夾名稱不同也不會重存；之前部分保存的碟會沿用原資料夾續傳。
- **讀取錯誤處理**：單一檔案讀取失敗**不重試，先略過**（壞檔重試會讓光碟機卡很久），其餘檔案照常保存；失敗當下就寫入 `_catalog\errors.csv`（同一檔案一列，含 `Status`）。
- **最後救援（每個失敗檔案只試一次）**：第一輪全部讀完後，對失敗的檔案改用逐磁區容錯讀取（每檔最多 300 秒、整張碟最多 60 分鐘、單檔壞磁區上限 128 個，可在腳本開頭調整）。
  - 完整讀回：放回正式位置並納入校驗（`Status = rescued-full`）。
  - 部分讀回：另存 `<該碟>\_rescue\<檔名>.partial`，壞磁區補 0，並附 `.badranges.txt` 列出壞區偏移與長度；**不納入 manifest、不算完整資料**（`Status = rescued-partial`）。
  - 完全讀不到：記錄為 `unreadable`。
  - 仍失敗的檔案會列在該碟的 `_PARTIAL.txt`，狀態頁可查看。
- **自動退片**（設定頁可關閉，預設開啟）：完整保存成功或該碟已保存過時自動退出光碟，可直接換下一張；部分保存或失敗時不退片。
- **續傳**：部分保存的碟重新插入時，會略過上次已保存的檔案，只補讀失敗的檔案（同樣先略過、最後救援一次）；補齊後刪除 _PARTIAL.txt 並產生 _COMPLETE.txt。
- **總目錄與摘要**：每張碟有 `_manifest.csv`（每檔 SHA256）與 `_summary.txt`，全部碟彙整在 `_catalog\discs.csv` 與 `files.csv`。
- **localhost 頁面**：
  - `http://localhost:8080/`：狀態、進度、換碟提示、已保存清單、今日 log。
  - `http://localhost:8080/settings`：設定保存位置與監看的光碟機。

## 需求

- Windows 10／11
- Windows PowerShell 5.1（Windows 內建即可）；PowerShell 7 也可以用
- 光碟機（USB 或內建皆可）
- 外接硬碟（或任何有足夠空間的磁碟）

## 安裝與使用

1. 把整個資料夾放在任何位置，例如 `C:\Tools\OpticalArchive`。程式會以自己所在的位置找設定檔，不需要固定路徑。
2. 雙擊 `Start-Archive.bat`：啟動監看程式與狀態頁（已在執行則略過）。
3. 打開 `http://localhost:8080/settings`，設定：
   - **保存位置**：填 `F:` 會存到 `F:\OpticalArchive`，或填完整路徑。
   - **監看的光碟機**：勾選要監看的；全部不勾等於監看所有光碟機。
4. 換碟：插入光碟後，依狀態頁提示等待「完成」，光碟會自動退出（若關閉自動退片則手動取出），再換下一張。
5. 結束：雙擊 `Stop-Archive.bat`。

> 保存中停止，該碟會視為未完成，下次插入會整張重新保存。

### 開機自動啟動（選用）

用系統管理員身分開 PowerShell，執行：

```powershell
& 'C:\你的路徑\Setup-AutoStart.ps1'  # 需以系統管理員執行
```

之後每次登入 Windows 會自動啟動監看程式與狀態頁。只需要設定一次。

## 檔案說明

| 檔案 | 用途 |
| --- | --- |
| `Archive-OpticalDisc.ps1` | 監看、複製、校驗、寫入總目錄的主程式 |
| `Serve-Status.ps1` | localhost 狀態頁與設定頁 |
| `Start-Archive.ps1` / `.bat` | 啟動兩個程序（已執行則略過） |
| `Stop-Archive.bat` | 停止兩個程序 |
| `Setup-AutoStart.ps1` | 建立登入時自動啟動的排程（需系統管理員） |
| `config.json` | 本機設定（自動產生，不會上傳） |
| `state\status.json` | 執行狀態（自動產生，不會上傳） |

## 保存結構

```
<保存位置>\
  Options\
    Option2022Ca_52CE52D7\        <卷標>_<指紋8碼>
      <光碟原始檔案與資料夾>
      _manifest.csv               每個檔案的大小與 SHA256
      _summary.txt                內容摘要
      _COMPLETE.txt               校驗通過才會產生
  _catalog\
    discs.csv                     每張碟一列
    files.csv                     每個檔案一列
  _logs\
    archive_yyyyMMdd.log          完成、略過與錯誤的紀錄
```

## 測速

```powershell
powershell -File .\Archive-OpticalDisc.ps1 -Benchmark
```

對光碟上最大的檔案，用不同緩衝大小各讀 32 MB 並顯示 MB/s。

## 已知限制

- SHA256 只能確認「讀到的內容」與「寫入的內容」一致；若光碟本身有讀取錯誤卻未回報，無法偵測。
- 監看程式需要電腦保持開機與登入；睡眠時會停止。
- 光碟讀取速度取決於光碟與光碟機，本程式無法提升硬體上限。
- 分類依卷標關鍵字判斷，卷標命名不符時會歸為 `Other`。
- 目前只在 Windows 上測試過。

## 授權

[MIT License](LICENSE)
