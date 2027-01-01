# MUSE2API v0.5.0-beta.1｜三平台測試版安裝套件

## 目的與範圍

承接 API Pipeline / Gallery 初階整合（`27dfb7fd862bf245b9b28f36f1132b6682cd510c`，前端 144 項、稽核 55 項、Linux / Windows 各 78 項及 macOS Swift loopback smoke 已通過）。本階段新增獨立的 GitHub Actions workflow，將相同原始碼實際打包，不修改原本正式發布及簽章流程。

- 僅 `ccwu0918/muse-switcher` fork 的 `integration/muse2api-media-dev` 分支；指定程式碼／打包檔案變更時觸發。
- Token 僅 `contents: read`，checkout 不保留憑證；只上傳 Actions artifacts，不建立 tag、Release 或上傳到既有 Release。
- 保留原本的 package / native 版本與應用程式識別碼（目前 1.9.13）；檔名另含 `muse2api-v0.5.0-beta.1`、來源 SHA 前 12 碼及平台架構。不是正式版本、不是平行安裝方案。
- 不啟動應用程式、登入使用者帳號或連線真實 Provider。CI 的網路用途限建置依賴和 Actions；原有 native regression 仍使用 loopback fixture。
- 應用程式未使用正式簽章／notarization；macOS 使用既有 ad-hoc codesign。測試 DMG 使用 headless hdiutil，不含正式 DMG 的 Finder 美術佈置。不得將此測試版當成官方更新。

## 產物及驗證

| 平台 | 產物 | 實際安裝包內驗證 |
| --- | --- | --- |
| Ubuntu 24.04 x86-64 | .deb、AppImage | Debian amd64 metadata、解包 app binary、AppImage runtime 僅提取檔案系統、兩者 mobile 資源 bytes |
| Windows x64 | NSIS setup.exe | 7-Zip 解包，檢查完全相同的 app executable SHA-256 與 mobile 資源 |
| macOS Apple Silicon | DMG、ZIP | ad-hoc 簽章檢查，ZIP 解包與 DMG 唯讀掛載，UI 及 mobile 資源逐檔比對 |
 
共同：重新執行 npm audit gate、typecheck、全部 TypeScript 測試、打包驗證器單元測試、UI / mobile build；檢查 compiled JS 內 API Pipeline / Gallery 操作字串；原生應用編譯，平台產物格式檢查、SHA-256、大小及確定的檔案清單。Tauri UI 嵌入原生 binary，因此 Linux / Windows UI marker 檢查屬於打包前的來源 bundle，不能取代實機 UI 驗收。

每個平台的 Actions Artifact 含：
- 明確命名的安裝套件；
- `BUILD-INFO.json`：原始 commit、版本、執行 ID / attempt、平台、架構、工具鏈版本、npm lock SHA-256 / CI 解決的 Cargo.lock SHA-256（Rust 平台）、檔案大小與 SHA-256；
- `SHA256SUMS`：安裝包及 BUILD-INFO 的摘要，供驗證下載完整性。

Artifacts 保留 14 天。摘要不代表正式簽章、來源可信度或可重現性證明。原專案未追蹤 Cargo.lock，仍沿用原工作流程的 Tauri CLI @2 與 Rust stable，因此不同時間重建未必位元相同。

## 下載與驗收

由對應 GitHub Actions 執行頁的 Artifacts 下載平台 ZIP，解開後先驗證 SHA-256（Linux/macOS: `sha256sum -c SHA256SUMS` 或 macOS `shasum -a 256 -c SHA256SUMS`；Windows: `Get-FileHash -Algorithm SHA256 <file>`，與 BUILD-INFO 比對）。

只有在對應 commit 的 native media regression、frontend/browser smoke 與 package job 全部成功時，才進入實機驗收。

建議使用獨立、可還原的測試 VM 或乾淨 OS 使用者，不覆蓋在用版本或真實帳號資料。先保持不連線外部服務；檢查安裝、啟動、設定、既有帳號管理頁與新版 API Pipeline/Gallery；用本地 fixture 測試明確確認、取消、限流、媒體存檔／預覽、回歸測試與卸載。任何真實 API 測試需另有授權與明確設定。

本階段的解包、校驗及 binary 編譯不等於 OS 安裝、GUI 實測、Windows Authenticode、macOS notarization、Intel macOS、Ubuntu 26.04 原生運行或真實 Provider 驗收。未執行者保留待驗收狀態。
