# v0.5 本機媒體結果、原生另存與系統預覽

基準：`d9e7411e023f4f40777b067f1c2bfb23f1071bb3`；桌面操作功能延續本機模擬驗證，Muse Switcher 正式版本不變。

## 使用方式

- 已成功（succeeded）且仍綁定原供應商的任務顯示「系統預覽」及「另存新檔」。
- 按「另存新檔」：原生層以既有已配置 Provider、原任務 ID／origin、精確同源結果路徑發一次 GET；驗證 HTTP 200、MIME、magic、尺寸後，由作業系統 Save dialog 選取目的地。若取消，沒有寫入新檔（GET 已發出）。只能另存符合類型的副檔名，不可覆寫任何既有檔案或符號連結。
- 按「系統預覽」：同樣執行一次已綁定 GET，將驗證結果寫入 app data 的私有 `provider-media-previews` 目錄，請求 OS 預設媒體檢視器開啟。預覽不是 WebView HTML、任意 URL 或任意執行檔，也不是保證播放器已成功解碼。儲存的媒體只接受 PNG/JPEG/WebP/MP4；影片上限 64 MiB，圖片上限 16 MiB。
- 預覽暫存最多 8 個檔案／128 MiB（完整預覽檔）。使用者可按「清除預覽暫存」，只清除符合 native 產生檔名的 regular file；忽略無關檔案，拒絕可疑 symlink；若 OS 檔案被鎖定回報剩餘數量，不刪除另存新檔或遠端任務。
- 同時只處理一次結果動作。沒有自動下載、生成重送或預覽重試；使用者按預覽／另存即明確要求 GET。本機閘道仍可能轉送到其他服務。
- 原生另存採同目錄 exclusive temporary file + sync + hard link 發布，拒絕既有目的檔。不能建立 hard link 的檔案系統（部分 exFAT、網路磁碟等）會安全失敗，請選其他目錄；沒有覆寫或不安全 fallback。斷電後的目錄 durable fsync、崩潰遺留 part 檔與 stale cache lock 的人工處理仍待完善。Unix 使用私有權限；Windows 使用 app data／選擇目錄繼承的 ACL，尚需實機確認。

## 安全邊界

- 原生 manager 專用的窄 API 新增 `mediaJobSave(id)`、`mediaJobPreview(id)`、`mediaJobClearPreviewCache()`。使用者選擇的路徑、媒體 bytes、憑證不進入 renderer 回傳或任務帳本，不接受任意 URL、路徑或 HTTP 欄位。只回傳動作狀態、MIME、檔案 bytes 數或清除計數。既有 Relay/MCP/普通 dispatch 不新增入口。
- 只允許已配置、同源、數字 HTTP loopback Provider。讀取只使用完成任務綁定的 /v1/media/<file> 或顯式 video content 路徑；不跟隨 redirect，不將外部 URL 正規化為可下載路徑。完整結果要求 HTTP 200（拒絕 206），MIME、標頭簽章與既有大小限制獨立再次檢查。
- MIME/magic 檢查不是完整媒體解碼或防惡意媒體掃描；預覽由系統檢視器處理，建議只使用可信 Provider。Native 以固定安全副檔名寫檔，不將返回內容當可執行程式。沒有下載外部保護內容、真實 Provider 或實際帳號請求。
- Provider 變更 origin 或消失時拒絕操作；同一 origin 的已配置 key 如被使用者變更，仍應由使用者確認該 key 有權查閱原任務。現有 Provider store 的憑證管理未改動。

## 驗收

- Rust：完整 HTTP 回應與 MIME/magic/size、另存不覆寫、錯誤副檔名、已存在 regular file 和 Unix symlink 拒絕、有限預覽暫存及 selective clear、同源完成任務精確 GET、傳入任意路徑被拒絕。
- Swift：新版 loopback fixture 下載原創 1×1 PNG（69 bytes）及 32×32 無聲 MP4（964 bytes），比較儲存 bytes、拒絕 partial content、非媒體、覆寫及 symlink，驗證預覽 quota/清除不影響另存檔。MP4 由 ffmpeg 產生，本機 ffprobe 確認為單一 video stream、0.6 秒、無音軌。CI fixture 精確計數。
- TypeScript：manager bridge 增為十個窄方法；獨立 Chromium browser smoke 納入整合分支，驗證表單、四種操作及 save/preview/clear 的 mock IPC 呼叫。
- 尚待：實體 Windows/Linux/macOS 系統 Save dialog、OS 檢視器開啟與實際播放的操作驗收；完整解碼、安全掃描；較大媒體串流落盤避免整檔記憶體；自動背景 poll、持久化 rate-limit backoff、UsageTracker 計量、授權真實端點測試。CI 並沒有操作真實系統檔案選擇器或播放媒體，也沒有實際 Provider 請求。
