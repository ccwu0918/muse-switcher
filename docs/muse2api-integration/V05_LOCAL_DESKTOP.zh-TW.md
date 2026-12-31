# v0.5 本機媒體操作分頁與原生 Provider 授權

基準：`70e9086c80ba9f5ec9ffae03721c9115087849cb`；在獨立整合開發分支交付，不變更 Muse Switcher 正式版本。

## 使用方式（本機測試）

1. Muse Code → 我的供應商：新增自己控制、已授權的數字 loopback HTTP 服務，例如 `http://127.0.0.1:8000/v1` 或 `http://[::1]:8000/v1`，設定模型，明確選擇 none 或配置 Bearer API Key。
2. 切至「多媒體任務（本機測試）」分頁，選擇供應商、操作、模型、提示詞、長寬比；影片支援 4–30 秒。圖生圖選 1–4 張圖片，首幀影片選 1 張；每張 8 MiB、總計 16 MiB 上限，PNG/JPEG/WebP；原生再做 MIME/magic 檢查。
3. 若供應商明確支援相應能力，使用者可勾選非同步圖片、影片 content 端點或 Idempotency-Key。預設不勾；不依據模型名稱或 Provider 名稱猜測。Idempotency header 不等於遠端保證去重。
4. 按建立任務並確認生成。Native adapter 由既有 Provider store 取出設定，獨立檢查數字 HTTP loopback、auth、job binding、typed request；先建立 metadata 草稿，原生顯示單次確認，取消不 POST；確認後再檢查供應商 key/base URL/auth 和草稿沒有變更，最後才由原生 CAS 提交。
5. 任務紀錄可手動更新，queued/running 可查詢一次、暫停、恢復。暫停只阻止本機後續查詢，不是遠端取消。HTTP 429 數字 Retry-After 由目前 UI 會話阻擋過早手動查詢；沒有原生持久化退避或背景排程。未確定或提交中不自動重送，請人工核對。

## 信任邊界

- 只有打包 manager 的既有受信任 Tauri/WK 路由可調用七個 narrow 方法（list/get/pause/resume/createDraft/submit/poll）；沒有 arbitrary URL、HTTP method、raw headers、API Key、Cookie、Session、remote ID、檔案系統路徑或結果下載的 RPC。一般 dispatch、Relay、MCP、帳號 webview 不能呼叫。沒有擷取瀏覽器帳號憑證。
- UI 過濾僅供提示，native 再獨立限制。此階段刻意只准數字 HTTP loopback，不允許 localhost hostname、LAN、HTTPS 或其他外部 Provider（即使原生底層協議可支援 HTTPS）。不使用 META_API_KEY 環境變數回退；Bearer 必須已設定有效非空 key；none 不帶 key。選擇本機閘道不保證它不把資料轉送外部，原生確認明確提示。
- Rust 單一提交 semaphore；Swift 單一 confirmation gate。每次原生 dialog 獨立同意，不接受 renderer 傳入的 confirmed 布林值。若草稿或設定在同意時變動，拒絕提交。資料僅在此次請求記憶體，不另存 prompt、model、圖片 bytes、授權憑證。原生任務 ledger 只存 metadata（原本 Provider store 的憑證管理機制未改動）。
- 本階段不提供持久化 Provider 能力設定、背景 poll、自動重試、預覽/儲存、完整解碼、媒體用量計量或外部端點直連。UI 測試資料為合成圖片/MP4 signature，不是實際生成成果。
- 真實 Provider URL、key、帳號、服務均未使用。CI fixture 只使用 loopback、合成 Bearer key。測試驗證 adapter/preflight、request body、拒絕任意欄位與每個 HTTP 請求次數；不在 CI 自動按下真正授權視窗。實體 OS dialog、GUI 手動全流程、較大圖片 IPC 邊界尚待實機驗證。

## 驗收

- TypeScript：Provider 過濾、四種 composition 規則、參考圖型別/大小/不傳檔名、兩種 native bridge 七個 method mock。
- Rust/Swift：本機 Provider 限制、auth fail closed、reject unknown fields、provider origin/change binding、預先驗證不寫入或發送請求、同 ID 單次 POST 及本機 metadata router 回歸。
- 三平台原生 CI 與獨立媒體協議回歸；結果以 GitHub Actions 為準。
