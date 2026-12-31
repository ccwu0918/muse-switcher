# v0.5 原生媒體傳輸與任務儲存第一階段

基準：integration/muse2api-media-dev 的 4e90b7c15e1a8f1b97a8855eb45c62a0fc9d55c1。既有 v0.5 TypeScript HTTP 協議測試通過。此變更加入 Rust/Swift 原生基礎，不改主專案版本或正式 Release。

## 實作

- Rust `provider_media.rs`；Swift `ProviderMediaNative.swift`。兩端在原生 app 編譯清單中，但未註冊 renderer command、Relay / MCP API 或背景任務。
- 僅允許已批准的 Provider、固定 /v1 路由，以及特定媒體狀態下的 POST/GET。URL 必須為 HTTPS 或數字 IPv4/IPv6 loopback HTTP；不允許 URL credential、query、fragment、自訂路徑前綴。localhost 可先改用 127.0.0.1。不是任意 HTTP 代理。
- 由上層從既有 Provider 設定安全取得 API key、明確授權能力。原生 transport 只接受可見 ASCII 的 bearer key；不使用 Cookie、不自動跟隨 HTTP redirect、不寫入 key 或回應原文到任務帳本。Rust 明確禁用 reqwest 自動重試及代理；Swift 使用 ephemeral URLSession、空 proxy dictionary 與 no-redirect delegate，實際系統代理／底層連線重試行為仍需實機驗證。
- 本機任務只持久化 id、providerId、operation、state、createdAtMs、經驗證的 origin、remote ID、固定 poll/content/result 路徑與 paused 狀態。禁止任意欄位（讀取時檢查）、路徑 traversal、修改 Provider 或遠端任務身分。
- 每個 job 使用獨立 create-exclusive filesystem lock、CAS expected/next、限制欄位 JSON、同步暫存檔後 atomic rename。取得 draft → submitting 的原生 CAS 才能送一次 POST；請求中斷或程式終止不自動再建。殘留鎖 fail-closed，不能自動刪鎖或重送生成；管理工具與人工 reconciliation 待開發。
- 成功讀取結果限制 JSON 1 MiB、圖片 16 MiB、影片 64 MiB、提交 24 MiB。回應 MIME 和媒體標頭檢查；這不代表完整解碼。非 2xx 僅回傳 status 與受限 Retry-After，不傳錯誤原文。
- POST 結果由上層解析及再以 CAS 設定 queued/failed/succeeded/uncertain；原生模組不自動推論結果。未完成或未確定的任務不可下載／重建。只允許已綁定的 HTTP origin 與 job 所存的精確路徑。
- 目錄限定專案 app data 的信任邊界；類別尚未由 UI 取得路徑。Unix 設 0700/0600，Windows 需在正式產品驗證使用者資料目錄 ACL。CAS 原生鎖防止協作程序重覆提交，不是對同 OS 使用者刻意改檔的安全防線；Windows 電源中斷與實體長期耐久測試尚未完成。
- 過期 draft 的原生 CAS 與現有 TS SaveMediaJob 的提交責任須合併為單一 owner；不能直接將兩個預先寫入機制串聯造成第二次 CAS。最後接入 UI 時需重新驗證。

## 驗收

Rust 單元/本機 socket fixtures：跨重新開啟的持久化、鎖與 stale state、兩個同任務提交只有一個 POST、429 安全錯誤回應處理、redirect 未跟隨、固定 route/identity、下載 MIME/signature/長度限制。Swift 獨立原生 smoke 由 127.0.0.1 Python fixture 驗證 CAS、redirect、429、已完成同源圖片下載、精確請求次數。

測試只用 synthetic fixture，不連真實 Provider。不把 media header fixture 當成完整生成成果。真正的 desktop bridge、前端任務控制、能力／憑證與 explicit consent 的原生接入、背景 poll scheduler、完整重啟恢復管理、串流落盤、GUI 驗收及真實端點仍待下一階段。
