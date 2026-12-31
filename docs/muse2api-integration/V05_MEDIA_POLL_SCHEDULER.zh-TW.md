# v0.5 媒體背景查詢與持久化限流

基準：6944e46f40d16ee8ed46f10e83919bb8505b406f。仍是 fork 中的本機模擬整合，不變更正式發版。

## 操作與安全範圍
- 生成工作預設僅手動查詢；已建立遠端 ID 且 queued/running 時，使用者可按「允許自動查詢」，原生 OS 警告視窗明確顯示工作 ID、已配置 loopback origin、自動 GET 及重啟後恢復的授權範圍。拒絕/取消不寫入 opt-in。允許後可關閉；暫停停止此工作查詢，恢復保留先前 opt-in 及限流期限。無法取消已在傳輸的 GET；原生管理層在該次操作完成前拒絕並行暫停／恢復／關閉，再試即可。
- 管理 WebView 每約 15 秒呼叫窄的 `mediaJobPollDue()`，不需留在媒體頁。原生讀取既有紀錄、依期限及建立時間排序、至多一個合格工作、至少 15 秒全局自動查詢間隔。同一程序手動/自動 GET 互斥；不接受任意 ID（自動 tick）、URL、key、方法或請求內容。僅原有本機 Manager namespace，不開放 Relay/MCP。原生端不會自動 POST、不會自動下載結果。已終止／不確定／提交中／草稿均不查詢。
- 四個選用的原生欄位：`autoPoll`、`pollNotBeforeMs`、`pollFailures`、`pollError`；舊紀錄省略這些欄位等同預設手動。狀態以既有原子 CAS 保存。GET 前先寫入 150 秒的 claim deadline（超過 120 秒傳輸 timeout）。程式異常中止後等期限再查詢，不立即重複；遺留檔案鎖仍 fail closed，需人工處理。終止狀態清除排程 metadata。
- 429 數字秒數 Retry-After：以較長的伺服器要求與指數退避為準，儲存絕對 UTC 毫秒期限；手動查詢同樣檢查，該 Provider ID + origin 的其他工作同等待。無 header 預設至少 60 秒；非數字（包括 HTTP-date）或無法解析時停止自動查詢並至少等待 60 秒，請人工核對伺服器要求後才重新操作。408/5xx 或傳輸錯誤：15/30/60/120/240/300 秒退避，上限 300 秒（若有效數字 Retry-After 更長則遵從）；8 次連續失敗停用自動查詢。非暫時 HTTP 錯誤停用自動查詢。成功非終止 GET 後至少等待 15 秒。
- 不是 OS 背景服務：需要桌面 Manager WebView 及 app 正在執行，視窗卸載、OS 休眠、計時器節流或 app 完全關閉時不保證查詢。下次開啟可恢復已允許任務。若 Provider 被移除、origin 變更或 auth 不合法，跳過、不發請求；同一 origin 更換憑證前應先關閉舊任務自動查詢。使用者仍可手動關閉 consent。系統時鐘變更可能影響期限。
- 真實 Provider 未驗證；測試只使用隔離 loopback fixture，沒有 Cookie/Session 抽取、帳號池切換、真實服務請求。

## 驗收
- Rust：持久化限流與重新開啟、同一 Provider 等待、默認不允許自動查詢、native claim CAS、退避上限、停止條件、paused 篩選、終止清除。舊有生成不重送 regression 繼續運行。
- Swift：本機 429 7200 秒，用測試時鐘驗證禁止提前 GET；重新開啟、暫停、恢復及 terminal 排除；fixture HTTP 精確計數不增加。
- Chromium：真實 DOM 配合 mock IPC，驗證預設不自動請求、明確 opt-in/opt-out、pause/resume、tick、手動查詢以及既有多媒體操作。不是原生 OS 授權彈窗或真實服務的 E2E。
