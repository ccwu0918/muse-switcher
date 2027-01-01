# v0.5 API Pipeline / Gallery（第一階段）

基準：`96103e63a4097c637a73a57378fc3fde6425616d`。既有多帳號 Pipeline 不變；同一個 Pipeline modal 新增 API Media 模式。兩種模式的資料與調度互相獨立，不因切換頁面停止既有帳號隊列。

## API 批次規劃
- 沿用 shared/pipeline.ts 的 prompt 拆分（逐行、空行分段、重複），最多 20 項；整批原文 128 KiB、單項仍受 native composition 16 KiB 等限制。第一階段開放文生圖、文生影片；圖生圖與首幀圖生影片仍使用 Muse Code 既有單項媒體介面選擇圖片。
- 固定一個已配置的數字 loopback provider、原生 origin、模型、操作及長寬比，影片秒數與 opt-in 能力欄位。沒有 provider 自動探測、登入、自動換號、隱藏重試或將原有帳號配額當成 API 額度。
- 建立步驟只在 renderer 記憶體規劃；不建立 native draft、不送 HTTP、不持久化原文。每次明確點選「確認下一項生成」，先讀取本機 authoritative list，確認前一項已成功、原 provider 綁定及限流等待，再建立一筆 draft 並交給 native submit 單次確認。每次 POST 都由原本原生同意與 CAS 控制。沒有連續自動 POST；不在同一批次同時送多項。原始提示詞在嘗試後清除，native job record 仍不儲存 prompt。
- 排隊/執行中需要手動查詢一次或在既有媒體介面個別允許自動 GET；僅在原生紀錄成功時允許下一項。提交異常、取消原生確認、非 2xx、結果不明、供應商變更等造成停止或阻擋，不推測是否真的發出 POST。使用者須核對 native records，不會重建同一任務。關閉面板或切換時在 createDraft 前與後再次檢查；如果 native 確認已開始，關閉面板不能代替撤銷原生確認。
- 捨棄本機計畫只移除 renderer 的未送規劃，不刪除或取消原生任務，不影響現有背景 GET 同意。計畫不跨應用程式重啟恢復（故不會重送）；原生 job ID 及已完成成果可於其他既有媒體頁或 Gallery 查閱。並發限制為同一批次，不是全域 Provider quota。也不宣稱已經符合特定服務的費率或所有商業使用條款。

## 成品畫廊
- 從既有原生 mediaJobList 衍生獨立 NativeMediaGalleryEntry：本機 job ID、Provider ID、安全模型識別字、操作類型、建立時間、可否操作狀態。絕不把 URL、遠端 task ID、檔案路徑、提示詞、原始回應或 key 放入畫廊 view model。
- 只展示成功且有合規結果路徑的紀錄，去除重複 ID，依建立時間排序，圖片/影片篩選、最多顯示最新 100 項。原 provider origin 不符的歷史紀錄仍可識別但停用另存/預覽。每次操作重新讀本機紀錄並檢查當前綁定；只傳 job ID 給既有原生 save/preview 方法。使用已驗證的 disk-backed bounded GET，不加入任何自動縮圖下載、不重用 web gallery 的 URL 資料模型、不批量自動下載、不要求存取遠端帳號。
- 顯示之成功為原生生成狀態，並不保證下載資源仍可取得或完整解碼。下載若失敗保留原生任務成功狀態，用量依既有帳本記錄。

## 驗證
- 7 項 TypeScript 純邏輯測試：批次上限和拆分、順序、並發點擊、取消/429、關閉 UI/供應商變更、前序狀態/限流、畫廊投影與過濾。
- 擴充既有 Chromium smoke（mock IPC）：掛載只讀 metadata、規劃零請求、逐次提交、等待前項、手動 poll、原生 ID 預覽/另存、原供應商變更停用操作、取消確認停止及捨棄本機計畫不刪原生資料。非實體 OS dialog、非完整 manager GUI E2E。
- HTTP 真實服務、用量與費用帳單、完整批次持久化、reference batch、跨平台正式安裝套件及真實 GUI 未驗證。仍限定本地模擬端點。
