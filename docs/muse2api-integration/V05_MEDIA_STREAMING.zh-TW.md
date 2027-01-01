# v0.5 媒體下載磁碟串流

基準：`b26aefe3c7aa50fd788762d29644bd7fc43a47f5`（三平台原生 CI 通過）。限定既有配置及明確授權的 loopback Provider，CI 只使用隔離本機 fixture。

## 流程
- 桌面 manager 的 mediaJobSave / mediaJobPreview 現在使用原生 file-backed downloadResultFile；IPC、既有選檔／預覽、用量欄位、Provider/route/狀態驗證均不變。沒有新增網路路徑、重試、回頭生成、跨源存取或任意檔案路徑。
- 完成工作的一次 GET。建立 app 私有 job root 的 download-staging 子目錄；獨占建立檔案後，在接收任何媒體資料前，POSIX unlink 檔名、Windows 使用 FILE_FLAG_DELETE_ON_CLOSE，由開啟的 descriptor/handle 持有資料直到最後關閉。不支援/建立失敗則停止，不降級到一般暫存檔。POSIX 私有權限 0700/0600，Windows 繼承 app data ACL；未單獨驗證 OS ACL。
- Rust 直接把 HTTP stream chunk 寫入檔案；Swift AsyncBytes 聚合最多 64 KiB buffer 寫入。只保留最多 12 bytes 檔頭及計數。未知長度也受既有 16 MiB 圖片／64 MiB 影片上限約束。維持 HTTP 200 / 無 Content-Range / MIME / 長度 / 檔頭驗證，寫入並 sync 後才回傳 disk-backed result。JSON POST、poll、隔離測試的低層 bounded read 不變。
- 原生另存/預覽用同一 handle 從頭有界 copy；目標同目錄獨占 .part、sync、hard-link 發布，不覆蓋現有檔案或連結。不把來源路徑、資料或目標路徑交給 renderer。保留預覽 8 檔 / 128 MiB 及現有單一媒體結果動作 gate。取消另存時釋放 handle。無須掃描 user 目錄，避免刪除不相關檔案。
- usage 的 accepted bytes 由成功 staging 的實際大小取得，不因 buffer 切換成空 JSON/body 而錯計為零；失敗、部分回應、超大和 IO 錯誤不計 accepted bytes。程序取消或崩潰可能沒有終局觀測，仍不是供應商帳單。
- 私有 staging 的檔案生命週期由 OS 管理，不等同安全抹除。POSIX open/unlink 的極短時間窗若突然崩潰，可能留下空檔，但在 unlink 前從不寫入媒體；現有使用者選定目標目錄 .part 發布階段若 process 遭硬終止，仍可能有殘留，故不自動掃描、刪除使用者資料。普通錯誤使用 RAII/defer 清除。沒有斷點續傳或完整媒體解碼／checksum 驗證。

## 驗收
- Linux/Windows Rust：4 MiB 未預告總長度的 chunked transport-only synthetic MP4，disk backing、兩次獨立另存、bytes 精確、usage bytes、drop 後 staging 空；取消 in-flight GET、部份／截斷／過大回應、no replay，staging 空；既有安全檔案及所有原生測試。
- macOS Swift：4 MiB chunked fixture（不含 Content-Length；原有原創無聲 MP4 加 filler，非可播放影片)、disk backing、兩次完整 copy 比對、staging 無可見檔案、失敗不改 job state、10 個下載觀測中 6 accepted/4 unconfirmed 且 bytes 精確；fixture GET count 精確。
- 不提供實測 RSS benchmark、實體 GUI、hard-kill 測試、Windows ACL、真實 Provider 能力或費用保證。原生 IO 仍同步寫入 chunk；尚未獨立量測 UI 反應時間。
