# Muse Switcher iOS（iPad／iPhone，台灣繁體中文）

非官方 iOS 移植版，以上游 Android 版（`android/`）的架構改寫成 SwiftUI。iPad 優先，iPhone 也能用，需 iOS／iPadOS 17 以上。

## 功能

- 新增、編輯、置頂、刪除帳號；每個帳號一個獨立的網站資料儲存區（WKWebsiteDataStore），Cookie 互不干擾，切換不需重新登入
- 各帳號的額度與狀態（回覆中、待核准、未登入）
- 一鍵切換到額度最多的帳號
- 跨帳號接續對話：擷取目前對話，填入另一個帳號的輸入欄位，確認後再傳送
- 快捷指令（可自訂）
- 匯入／匯出 `.musebackup` 加密備份（與電腦版、Android 版互通），WebDAV 同步（僅 https，密碼存在鑰匙圈）
- 回覆完成、待核准的通知（App 執行中時）

build 4 加入：自動核准工具權限、多帳號批次產線、背景巡檢。

build 5（1.9.13）跟上上游 v1.9.10～1.9.13 的手機版修正：

- 改用上游最新的 `muse_bridge.js`：閱讀舊訊息時不會被拉回最底部（scroll guard）、深色主題、blob／data 檔案下載
- 下載檔案：存到「檔案」App 的「我的 iPhone › Muse Switcher › Downloads」，並開啟分享選單；https 下載與附件也會存檔（上限 50 MB）
- Muse 語音通話與語音輸入可使用麥克風（只限 muse.ai，第一次會詢問）
- 設定新增「Muse 網頁外觀」：跟隨系統／淺色／深色
- WebDAV 上傳遇到資料夾不存在（HTTP 409／404）時自動建立資料夾後重試
- 繁中轉換改用上游官方的 zh-TW 表（與電腦版、Android 版一致）；快捷指令要求 Muse 用繁體中文回覆

build 9（1.9.14）：

- 多帳號批次產線新增「加入方式」選單，預設改為「整段一筆」：從其他 AI 複製、帶空行的長提示詞不會被拆成很多筆
- 新增「每個帳號各做一次」：同一段提示詞讓勾選的每個帳號各跑一次；某個帳號失敗不影響其他帳號
- 點佇列中的工作可以直接修改提示詞；已完成或失敗的工作修改後會重新排入佇列
- 週額度用完但還有備用額度的帳號仍會派工；頁面上原本就有的「額度已用完」提示不再讓工作判定失敗
- 修正批次產線在非目前畫面的帳號找不到輸入欄位：背景使用的網頁原本大小是 0×0 且不在視窗裡，現在會以全螢幕大小停放在 App 畫面後方再操作；巡檢也一樣
- 所有帳號都失敗時，錯誤訊息會列出每個帳號各自失敗的原因
- 送出後沒偵測到回覆時改派下一個帳號，不再直接失敗；佇列前面的工作卡住時，後面的工作仍會在其他帳號開始
- 批次完成時即使 App 在前景也會跳出系統通知並震動；第一次開始批次時會詢問通知權限
- 帳號清單下方改成三個帶文字的按鈕（最多額度／巡檢／批次產線），平均分布、點擊範圍更大；巡檢進行中按鈕變成「停止巡檢」，再按一次即可停止
- 第一次開啟時顯示使用說明，之後可按右上角 ? 再看；帳號頁面右上角的三個圖示合併成一個「功能」選單，每一項都有文字
- 批次佇列中執行中的工作改顯示轉動的進度圈與已執行時間
- 介面支援繁體中文、简体中文、English：預設跟隨 iPhone 語言，也可在「設定 › 語言 / Language」切換（重新開啟 App 後生效）；介面不是繁體中文時，匯入的帳號名稱與快捷指令不再轉成繁體

build 8（1.9.14）：

- 帳號清單可以長按帳號上下拖曳排序；置頂帳號仍固定在最上方，兩組各自排序。搜尋篩選時不能拖曳。第一次拖曳前維持原本的建立時間排序；排序會保存，匯出備份也保留這個順序
- 同步上游 #67：載入較早的訊息或回覆串流時，閱讀位置不會跳動

build 7（1.9.14）跟上上游 v1.9.14：

- 深色模式：粗體、斜體、程式碼、引用等行內文字也套用深色配色；長對話改從最新訊息往回處理，新訊息不會漏掉（上游 muse_bridge.js 修正）
- 帳號清單右下角的「立即巡檢」與「多帳號批次產線」按鈕左右交換

build 6（1.9.13）修正：

- 可以匯入 Mac 版 Muse Switcher 匯出的備份（Mac 版的備份檔少了 `version`、`cipher` 欄位，舊版 iOS 會在檢查密碼前就判定格式無效）
- 匯入、匯出、WebDAV 的結果改在設定頁內以對話框顯示，處理中會顯示進度；原本訊息被設定頁擋住，看起來像「沒有任何反應」

仍未做：手機中繼主機、MCP 閘道、本機橋接。

注入 Muse 網頁的腳本直接沿用 Android 版的 `muse_bridge.js`，只接受 `https://muse.ai`／`*.muse.ai` 主框架傳來的訊息。

## 建置

推送到 `ios` 分支時，GitHub Actions（`.github/workflows/ios-build.yml`）會在 macOS 機器上：

1. 用 XcodeGen 從 `ios/project.yml` 產生 Xcode 專案
2. 以不簽章方式建置，打包成 `MuseSwitcher-zh-TW-unsigned.ipa`
3. 把建置結果、錯誤與 IPA 推到 `ios-ci` 分支，並上傳成 Actions 成品（artifact）

自己在 Mac 上建置：

```bash
brew install xcodegen
cd ios && xcodegen generate && open MuseSwitcherZhTW.xcodeproj
```

## 用免費 Apple ID 安裝（Sideloadly）

1. 從 `ios-ci` 分支下載 `MuseSwitcher-zh-TW-unsigned.ipa`：
   https://github.com/ccwu0918/muse-switcher/raw/ios-ci/MuseSwitcher-zh-TW-unsigned.ipa
2. 在 Windows 安裝 [Sideloadly](https://sideloadly.io/)，以及 Apple 官網版的 iTunes 與 iCloud（不要用 Microsoft Store 版）。
3. 用傳輸線把 iPad 接到電腦，在 iPad 上按「信任這部電腦」。
4. 開啟 Sideloadly：拖入 IPA，選擇裝置，輸入 Apple ID，按 Start。
5. 第一次安裝後，到 iPad「設定 → 一般 → VPN 與裝置管理」，信任你的 Apple ID 開發者描述檔。
6. iOS 16 以上需開啟「設定 → 隱私權與安全性 → 開發者模式」，重新開機後確認。

限制：

- 免費 Apple ID 簽的 App **7 天後失效**，需要用 Sideloadly 重新安裝（資料會保留）。可在 Sideloadly 勾選自動續簽，並在 iTunes 開啟「透過 Wi-Fi 與這部 iDevice 同步」，電腦開著、在同一個 Wi-Fi 時會自動續簽
- 同時最多 3 個自行簽署的 App
- 建議使用專門的 Apple ID

## 風險

多帳號切換與接續對話可能違反 Meta 的服務條款；本 App 與 Meta 無關，請自行評估。
