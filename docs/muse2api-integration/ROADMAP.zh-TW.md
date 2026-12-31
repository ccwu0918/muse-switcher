# Muse Switcher × MUSE2API 整合里程碑

基準：Muse Switcher upstream main `851e5a2fc9fa7b270fa3aa7d2d8c53561fd17bc0`（PR #63 已合併）。本文件的 v0.x 為整合專案里程碑；不改寫 upstream 的 v1.9.x 版本號，不建立正式 Release。

目標：在現有 Group Chat、Commander、Muse Code Provider、UsageTracker 與 Pipeline 中使用明確授權的 OpenAI-compatible API。MUSE2API 是外部 Provider 參考案例，不將其伺服器、帳號池或瀏覽器登入流程嵌入客戶端。

## v0.2.0-beta.1 — 原生編譯及跨平台驗證

- 基準鎖定 Git SHA；原生 Rust、Swift 與前端測試；所有新測試使用 127.0.0.1 隨機連接埠及 synthetic fixture，無真實 Provider 憑證。
- Ubuntu 24.04 x86_64：cargo test --all-targets；.deb 與 AppImage；套件資源、SHA-256、全新 profile 下 Xvfb .deb 與 AppImage 啟動。
- Windows x64：cargo test --all-targets、NSIS 建置及 SHA-256；macOS：原生 Swift app bundle 與獨立 Swift transport smoke。
- 驗收：每個實際 runner、commit、job、測試數與 artifact 可追溯；未執行實際 Windows/macOS GUI、Ubuntu 26.04 Wayland、Android/iOS native，不可視為通過。
- 發布閘門：所有適用 CI 通過；失敗或未跑項目保留明確狀態，禁止自動發布 upstream Release。

## v0.3.0 — Group Chat 與 Commander 整合驗收

- 沿用既有 ExternalAgentRecord、MuseCodeProviderRecord、GroupChatRecord、GroupWorkflowMode 與 native group_engine / GroupEngine。
- 登錄經授權 API provider、模型探索、同步至 API member；現有 Muse account/CLI member 保持不變。
- Commander 鏈：dispatch → 明確 worker assignment → execute → synthesis；本機 mock 驗證 plan/worker/result 的傳遞、失敗/取消時不得假裝成果。限制呼叫數與並發，CLI 工具需既有授權。
- 並行、Review Pipeline、A2A Relay、多輪討論、停止、重試、附件、使用量來源 attribution；不可自動切換帳號去規避配額或 entitlement。
- 驗收：獨立 Rust/Swift transport fixtures、實際 native workflow 測試與 UI E2E（mock server），每階段最多一次 POST、HTTP 400/401/429 不重送、不製造虛假成功；強制人工取消可回到終態。
- 未通過 live provider 驗證前，不宣稱 MUSE2API 商業服務、延遲或完整 agent/tool-calling 相容。

## v0.4.0 — API 用量與健康監控

- 延伸既有 UsageTracker / UsageLedger，不新建平行帳本；以 providerId/model/source/requestId 記錄已完成請求、延遲、狀態碼、來源、時間。
- 計量 provenance：EXACT（實測 provider token）、ESTIMATED（明確 response header 或本機估算）、UNKNOWN（沒有數據）。零 usage 不等同精確零；媒體與文字分開。
- 健康指標：最近成功時間、連續失敗、延遲/TTFT、HTTP 401/403/429/5xx、取消；只使用已有 API 呼叫或使用者明確啟用的限頻 GET /v1/models 探測；預設不做真實生成探測。
- 429 尊重 Retry-After；健康狀態不自動繞過限額或變更帳號；無授權不探測私有服務。任何代價、配額、重設時間僅在來源可驗證時顯示。
- UI：既有用量頁的健康/來源標籤、歷史窗口與紅acted JSON/CSV；加密或 OS credential store 管理密鑰；記錄不含 Authorization、Cookie、提示詞、完整回覆或帶密鑰 URL。
- 驗收：duplicate requestId 去重、取消/失敗不冒充成功、估算/未知不可升格成精確、health window/retry-after 測試、跨平台遷移與前端 typecheck。

## v0.5.0 — 多媒體 API 整合

- 能力矩陣須按 provider 宣告/測試，不由模型名稱猜測。OpenAI-compatible 通用 text、image generation/edit、video create/poll/content adapters；MUSE2API 路徑參考 README，只有實際授權版本驗證後啟用。
- 文生圖 POST /v1/images/generations；圖生圖 POST /v1/images/edits（multipart）。MUSE2API 可選非同步 POST /v1/images/tasks → GET /v1/images/tasks/{id}；不能假設所有 provider 支援。
- 影片 POST /v1/videos → GET /v1/videos/{id} → 受支援時 GET /v1/videos/{id}/content；不得因輪詢失敗或等待時間長再 POST；unknown state 需手動確認。建立穩定本地 jobId/persist remoteId；Idempotency-Key 僅在 provider 明確支援時送。
- 媒體 bytes 或同源 HTTPS/loopback URL；不把 endpoint 認證 header 發給跨源 URL；無自動 redirect；限制 MIME、大小、數量、時間，檔案路徑安全、取消本地輪詢不等同伺服器取消。
- 既有 Pipeline/Gallery 對接：排程、進度、結果連結、匯出；不要以 HTML/暗中瀏覽器 session 操作代替標準 API。啟用前有明確授權與成本提示。
- 驗收：fixture image JSON/multipart、queued/running/completed/failed/unknown 狀態、poll backoff、斷線恢復、相同 remoteId 不重建、MIME/跨源拒絕、資源清理；live 測試另外取得端點/模型及安全配置憑證。

## 共通交付及界線

每一版本獨立分支與驗收清單：設計、source diff、測試日誌、artifact checksum、維護者審查。只在測試通過後標記版本可驗收，不自動合併 upstream、發布、寫入主分支。實際外部 API 預設關閉；不擷取 Cookie/Session、不嵌入自動登入或利用未授權端點、不將真實 API key 寫入 repo/CI logs。作者後續 SSE 與私有 IP HTTP 更新需重新同步及回歸驗證。

參考：PR #63 https://github.com/lucaisgrowing/muse-switcher/pull/63；已完成的 Linux 獨立 CI https://github.com/ccwu0918/muse-switcher/actions/runs/52978578823；MUSE2API https://github.com/czg86389-hub/muse2api。
