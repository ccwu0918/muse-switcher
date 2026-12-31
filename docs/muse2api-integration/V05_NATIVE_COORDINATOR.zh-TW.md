# v0.5 原生媒體任務協調器與 metadata bridge

基準：`41f6c3456871890248a30e56e8df7113fcd513b5`。本階段保持 Muse Switcher 正式版本不變，只在整合開發分支交付。

## Rust / Swift 原生協調

- `create_draft/createDraft`：原生 UUID、已明確允許的 operation、Provider ID、canonical origin；草稿只儲存 metadata。
- `submit_job/submitJob`：四種操作的型別化輸入（文字、模型、長寬比、影片秒數、受限圖片 bytes），明確 capability config，不從 Provider 名稱、模型列表或現有文字服務猜測能力。
  - 同步文生圖：POST /v1/images/generations；顯式 async image capability 才使用 POST /v1/images/tasks。
  - 圖生圖：multipart POST /v1/images/edits，最多四張 PNG/JPEG/WebP，每張最多 8 MiB、合計 16 MiB。
  - 文生影片、首幀圖生影片：POST /v1/videos，4–30 秒，首幀以驗證後的圖片 data URL 提交。
  - 只在明確 idempotency capability 下附 header；不宣稱 Provider 真正保證去重。原生 CAS 擁有唯一 draft → submitting 提交權，同一 ID 不重送。有效回應解析並 CAS 持久化；非 2xx、丟失回應、異常成功回應等情形視為 uncertain，不重新提交；寫入失敗保留不可重送的 submitting。原生與 TS 預提交 CAS 絕不串聯。
- `poll_job/pollJob`：已知 remote ID 精確 GET、狀態解析、poll HTTP 限流／傳輸錯誤保持原任務、未知狀態或遠端 ID 不符進入 uncertain。只暴露 HTTP status、通用錯誤代碼、受限整數 Retry-After 秒數（HTTP date 尚未解析）。目前沒有自動輪詢、重試、排程或 client 端限流。
- `set_polling/setPolling`：只停止本地後續查詢，並持久化原 queued/running 狀態；重新開啟 ledger 後可以 resume，不會重新 POST；暫停不是遠端取消，也不取消已在進行的 GET。
- `download_job/downloadJob`：只讀已成功的安全同源 /v1/media/<file> 或顯式 video-content capability 的精確 /v1/videos/<id>/content。回傳 bytes 至原生呼叫端；尚無 GUI 預覽、完整解碼、stream-to-disk 或檔案選擇器。
- list 最多 1000 筆，讀取壞記錄回報失敗，不默默遺漏；缺少分頁/封存/人工 reconciliation。metadata 不存 prompt、model、參考圖片、API key 或回應原文。既有 lock 與 CAS 規則不變。

## 桌面橋接第一階段：本機 metadata（不發網路）

- Windows/Linux Tauri 在 `muse_dispatch` 驗證 manager WebView label 及打包來源，攔截 `mediaJob*` namespace，不傳至通用 AppManager dispatch。
- macOS WK handler 在既有 trusted bundled URL、主 frame、唯一 manager webview 驗證後，攔截相同 namespace；不進入一般 dispatch。
- `src/renderer/bridge.ts` 提供獨立 `createNativeMediaJobApi`，只含 list/get/pause/resume。原生儲存在 app data 的 `provider-media-jobs` 子目錄；不接受任意檔案路徑、URL、HTTP method、headers、credentials、remote ID 或 raw body；沒有 submit/poll/download RPC，也沒有 Relay/MCP 暴露。
- 這是受限橋接，不是功能完成的媒體管理 UI。真正的提交橋接尚需原生 Provider 設定與明確使用者確認、持久化的能力設定及憑證綁定。已存在的 native job store 或其他受信任原生 caller 才能建立可由 metadata bridge 顯示的任務；目前 GUI 不會建立此類任務。

## 驗收與剩餘限制

新增 Rust request shape、同一 ID 競爭提交、防 replay、重啟暫停/恢復、HTTP 限流、外部 URL/身份/未知狀態、metadata router 參數拒絕測試。Swift loopback fixture 新增同步/非同步文生圖、multipart 圖生圖、文生影片、首幀影片、429、pause/reopen/resume、精確內容路徑、無 generation RPC 等案例；CI 嚴格比對每個 HTTP route 的請求次數。測試資料只是 synthetic header fixture，不是完整媒體解碼。執行環境沒有 Rust／Swift 工具鏈，原生 CI 結果須獨立確認。

後續：原生 provider consent + submit/poll bridge、媒體介面及本機持久化流程驗收、儲存/預覽、排程退避與重啟恢復、UsageTracker 媒體計量、實體跨平台 GUI E2E、經授權真實端點。此階段沒有發送真實 provider 請求，不發佈 Release。
