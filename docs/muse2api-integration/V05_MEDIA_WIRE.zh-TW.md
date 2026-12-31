# v0.5.0 多媒體 HTTP 傳輸協議與本機驗證

基準：v0.4 開發分支 c5d4c8c9e926303c4998ac2147149780485b0af4。此為獨立媒體開發分支，不修改原專案版本或發佈 Release。

## 已實作（可注入傳輸層）
- `providerMediaWire.ts` 在原有能力宣告、路由、任務狀態機上實作請求序列化、回應解析與下載檢查。
- 文生圖：JSON `POST /v1/images/generations`；可選非同步 `POST /v1/images/tasks` → `GET /v1/images/tasks/{id}`。
- 圖生圖：`POST /v1/images/edits` multipart，支援多個 `image` 欄位與選用 `async=true`。
- 文生影片／首幀圖片影片：`POST /v1/videos`，傳送 model、prompt、duration、aspect_ratio，首幀經 MIME／檔案標頭檢查後轉為 data URL；保存 remote ID 並 GET /v1/videos/{id}，完成後使用 /content 或同源媒體路徑。
- 傳輸函數由呼叫端提供；本模組不內建 fetch、API Key、Cookie、遠端背景存取。正式桌面端須使用 Rust／Swift native bridge、既有可信 Provider 設定與安全憑證管理；傳輸不得自動跟隨 redirect、不得跨來源發送認證、不得自動重試 POST。
- 注入具備原子 compare-and-set 的持久化函數，在 POST 前先儲存 submitting；結果不明時保留 uncertain，不主動重建。重複提交同一份過期 draft 由 CAS 阻擋。跨程序原子性仍須正式 job store 實作。
- 任務綁定已驗證 Provider 的 origin；完成後保存同源 resultPath，不記錄帶憑證或 query 的 URL。輪詢錯誤保留已知 remote ID；429 回傳 Retry-After 給上層，模組不主動輪詢或重試。
- 保守限制：參考圖每張 8 MiB、合計 16 MiB、編輯最多四張、首幀恰一張；影片 4–30 秒；JSON 1 MiB、圖片下載 16 MiB、影片下載 64 MiB。只接受指定 MIME 和檔案 magic bytes，並非完整媒體解碼或惡意內容掃描；大檔串流到磁碟留待原生端實作。這些是客戶端第一階段限制，不是服務商宣稱的最大配額。
- API base 路徑限制為 / 或 /v1，不能靜默改寫其他代理前綴。

## 11 組新增 HTTP 回歸測試
使用 127.0.0.1 隨機埠 Node HTTP 模擬服務、合成 PNG／MP4 signature 與本機暫存 JSON CAS。驗證 JSON、multipart、影片兩種模式、實際 GET 與下載、429、傳輸中斷、錯 ID、跨來源 URL、重導向、超大回應、錯 MIME、提交前儲存失敗，以及同 draft 的並行提交。測試無真實 Provider、無憑證或外部生成請求，影片 fixture 不代表可播放影片。

## 尚待完成
原生安全 HTTP bridge、具備跨程序 CAS 的本機持久化任務儲存、排程/退避、取消及重啟恢復、串流到磁碟、圖片及影片預覽、UI E2E，以及授權後的真實 MUSE2API 端點測試。此模組不等於 v0.5 正式版本完成。
