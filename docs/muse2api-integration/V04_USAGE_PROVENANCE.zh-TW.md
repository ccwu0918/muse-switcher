# v0.4 用量來源與手動健康檢測
以已通過的 v0.3 本機原生回歸結果作為開發基礎；不改原專案版本、不發布 Release。

## 實作範圍
- 沿用 Swift UsageTracker、Rust UsageTracker、原有日/時 UsageLedger，不另建平行計費帳本。新增 exactTokens、estimatedTokens、estimatedRequests、unknownRequests；歷史資料缺少欄位時不回填猜測值。
- 新完成的 BYOK 記錄：有正數且 native usage.exact 為 true 才列入精確；非精確正數為估算；全零為未知。既有 exactRequests 保留，但歷史總 Token 不被分配到新增金額桶。未分類 = 總數減可分類量。未知與歷史未分類分開。
- 桌面用量頁及 CSV 顯示精確、估算、未知、未分類。原本 API 來源 ID 不變，Group Chat 與 Muse Code 分開。時段彙總不應把同一天及其時間明細重覆計入。
- Muse Code 原先使用者按下「測速／拉模型」才會發送 GET /models；新介面只在應用會話中保留測試結果的狀態碼、延遲、觀測時間與配置版本。相同 Provider 不能同時發送兩個手動檢測。未測、授權失敗、429、連線失敗、逾 5 分鐘過期都與可達分開。
- 手動 GET /models 不寫入用量帳本，不能推斷文字生成成功率、TTFT、媒體或訂閱配額；不新增背景網路探測、帳號切換或速率限制繞過功能。應用重啟後手動檢測結果重置。過期狀態在畫面重繪時重新判斷。
- 憑證沿用專案已有配置方法，檢測紀錄不納入 API Key、Cookie、完整瀏覽器 Session、提示詞、回覆或錯誤原文。

## 驗收
- Rust：歷史 JSON 反序列化、既有行資料增量更新、每日／每小時計數、磁碟重新載入。
- Swift：舊 Codable 資料、新計數、日/時資料、序列化 round-trip，透過原生煙霧測試。
- TypeScript：歷史來源不冒充估算、惡意／錯誤計數範圍限制、24h/all、CSV、手動檢測狀態與最小欄位。
- 新增 Windows、macOS core jobs；只有實際成功日誌能標記平台已驗證。
- 未完成：實際生成請求的 HTTP 結果與 TTFT、P95 採集及持久化健康歷程；真實 API、完整 UI E2E、v0.5 真實媒體傳輸；不宣稱 v0.4 正式發布完成。
