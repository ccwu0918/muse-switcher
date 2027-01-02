# Muse Switcher iOS 繁中版下載

## 1.9.14（build 21）— 最新

下載：[MuseSwitcher-zh-TW-1.9.14-build21-unsigned.ipa](https://github.com/ccwu0918/muse-switcher/raw/ios-builds/MuseSwitcher-zh-TW-1.9.14-build21-unsigned.ipa)

SHA-256：`ff1b3df865aceef81a87fdb64c27340bcfa13764cfc35ccbfcdf89b73e8894bf`

更新：

- 連線檢查同時檢查 api.muse.ai、auth.muse.ai、muse.ai，全部連得上才算正常，muse.ai 首頁要完整下載
- 帳號網頁載入 Muse 時 1 分鐘內 2 次網路錯誤，立即重新檢查
- 修正：未開 VPN、auth.muse.ai 連線中斷時，build 20 仍顯示「正常」

建置：ios 分支 commit 966c838，[GitHub Actions 紀錄](https://github.com/ccwu0918/muse-switcher/actions/runs/53294037451)。

---

## 1.9.14（build 20）

下載：[MuseSwitcher-zh-TW-1.9.14-build20-unsigned.ipa](https://github.com/ccwu0918/muse-switcher/raw/ios-builds/MuseSwitcher-zh-TW-1.9.14-build20-unsigned.ipa)

SHA-256：`06400c7b886b74814bf976c69d7c6d07f0120dd1dba557e8680bf641c6108d98`

更新：

- 連線檢查：App 啟動、回到前景、網路改變，以及開始任務或巡檢前，先連線 api.muse.ai。連不上時顯示紅色提示與對話框，並暫停所有帳號的批次任務、巡檢、額度查詢與網頁載入；按「重新檢查」恢復
- 設定頁新增「連線檢查」，使用說明新增對應說明

建置：ios 分支 commit 6dfb445，[GitHub Actions 紀錄](https://github.com/ccwu0918/muse-switcher/actions/runs/53285186526)。

---

## 1.9.14（build 19）

下載：[MuseSwitcher-zh-TW-1.9.14-build19-unsigned.ipa](https://github.com/ccwu0918/muse-switcher/raw/ios-builds/MuseSwitcher-zh-TW-1.9.14-build19-unsigned.ipa)

SHA-256：`5b40b025cd09d82f9e0dc4676dbf47c4d805bebc819597e02934a9fbf7cb0c1c`

更新：

- 工作內容的提示詞下方新增「複製提示詞」
- 佇列沒有待執行的工作時按「開始執行」、或沒輸入提示詞就按「加入佇列」，會跳出提示說明下一步
- 使用說明新增「批次任務頁面」與「設定」兩節，更新後第一次開啟會再顯示一次

建置：ios 分支 commit 1e7ff6b，[GitHub Actions 紀錄](https://github.com/ccwu0918/muse-switcher/actions/runs/53281011387)。

---

## 1.9.14（build 18）

下載：[MuseSwitcher-zh-TW-1.9.14-build18-unsigned.ipa](https://github.com/ccwu0918/muse-switcher/raw/ios-builds/MuseSwitcher-zh-TW-1.9.14-build18-unsigned.ipa)

SHA-256：`6179fa0161f2dc0e61a28203ef25da188489d09dff36f023011dfd0ad24b9d06`

SideStore／AltStore 來源：`https://raw.githubusercontent.com/ccwu0918/muse-switcher/ios-builds/source.json`

更新：

- 重置日期固定顯示為 yyyy/MM/dd，月與日補足兩位數（例如 2027/01/07）
- 按「下載 build N」時同時複製 IPA 下載連結，並在設定頁顯示連結與「再次複製連結」

建置：ios 分支 commit b2f68b2，[GitHub Actions 紀錄](https://github.com/ccwu0918/muse-switcher/actions/runs/53278499392)。用同一個 Apple ID 覆蓋安裝可保留資料。

---

## 1.9.14（build 17）

下載：[MuseSwitcher-zh-TW-1.9.14-build17-unsigned.ipa](https://github.com/ccwu0918/muse-switcher/raw/ios-builds/MuseSwitcher-zh-TW-1.9.14-build17-unsigned.ipa)

SHA-256：`6cff512c37b90ec9415e94a3a80c13e240c2fa96bcd1fdbb08a4dbdabcb25373`

SideStore／AltStore 來源：`https://raw.githubusercontent.com/ccwu0918/muse-switcher/ios-builds/source.json`

更新：

- **修正批次工作誤判為完成**：確認提示詞真的出現在對話中才算送出；Muse 顯示「未確認送達／發生錯誤」判定失敗；「熱身中／連結中」時先等待；必須在提示詞之後有實際回覆且穩定 5 秒才算完成
- 出現「必須完成核可／允許一次」時標為「等待核准」並通知
- 回覆去掉「傳送訊息」「Muse」「連結中……」等介面文字，合併多餘空行
- 修正回到 App 後同時執行的數量超過設定
- 匯出結果存成 Muse-batch-YYYYMMDD-HHmm.md 再分享，並同時複製到剪貼簿（可直接貼到 LINE）
- 介面用語「產線」改為「任務」

建置：ios 分支 commit dcc123c，[GitHub Actions 紀錄](https://github.com/ccwu0918/muse-switcher/actions/runs/53276396111)。用同一個 Apple ID 覆蓋安裝可保留資料。

---

## 1.9.14（build 16）

下載：[MuseSwitcher-zh-TW-1.9.14-build16-unsigned.ipa](https://github.com/ccwu0918/muse-switcher/raw/ios-builds/MuseSwitcher-zh-TW-1.9.14-build16-unsigned.ipa)

SHA-256：`45eadd414262e8ba18e4b1f3e6018ff485b239161b38d5f03f95e33ad76525fe`

SideStore／AltStore 來源：`https://raw.githubusercontent.com/ccwu0918/muse-switcher/ios-builds/source.json`

更新：

- 修正方案名稱與重置日期有時消失（頁面只回報百分比時，原本會蓋掉完整的額度資料）
- 重置日期加上西元年（例如 2027/1/5 重置），以強調色粗體顯示

建置：ios 分支 commit bce2e92，[GitHub Actions 紀錄](https://github.com/ccwu0918/muse-switcher/actions/runs/53259210543)。用同一個 Apple ID 覆蓋安裝可保留資料。

---

## 1.9.14（build 15）

下載：[MuseSwitcher-zh-TW-1.9.14-build15-unsigned.ipa](https://github.com/ccwu0918/muse-switcher/raw/ios-builds/MuseSwitcher-zh-TW-1.9.14-build15-unsigned.ipa)

SHA-256：`b70f727601e7bd46707939e8b963b1ce248741dc00b4e4d6fd1cf51d1e5c34ad`

SideStore／AltStore 來源：`https://raw.githubusercontent.com/ccwu0918/muse-switcher/ios-builds/source.json`

更新：

- 加入佇列後確實收起鍵盤
- 佇列左滑出「刪除」後再多滑一點放開就刪除（有震動提示）
- 回覆只從對話欄位擷取，側邊欄同名的聊天標題不會被誤認
- 回覆最多保存 6,000 字（保留最新部分），舊的超長回覆啟動時自動裁短；工作內容先顯示 1,200 字，長回覆預設「最新在上」

建置：ios 分支 commit f409dce，[GitHub Actions 紀錄](https://github.com/ccwu0918/muse-switcher/actions/runs/53256110094)。用同一個 Apple ID 覆蓋安裝可保留資料。

---

## 1.9.14（build 14）

下載：[MuseSwitcher-zh-TW-1.9.14-build14-unsigned.ipa](https://github.com/ccwu0918/muse-switcher/raw/ios-builds/MuseSwitcher-zh-TW-1.9.14-build14-unsigned.ipa)

SHA-256：`865838f96d62229e2e20c7f73dab78ddfe50dc6a31716a626baccb79894325bc`

SideStore／AltStore 來源：`https://raw.githubusercontent.com/ccwu0918/muse-switcher/ios-builds/source.json`

更新：

- 修正「檢查更新」找到新版本時沒有任何反應（新版本提示被設定頁擋住）；現在設定頁內會跳出提示，按鈕下方也一律顯示檢查結果與時間，有新版本時提供「下載 build N」按鈕
- 自動檢查進行中時按「檢查更新」會等它完成並顯示結果

建置：ios 分支 commit bae12d6，[GitHub Actions 紀錄](https://github.com/ccwu0918/muse-switcher/actions/runs/53253951929)。用同一個 Apple ID 覆蓋安裝可保留資料。

---

## 1.9.14（build 13）

下載：[MuseSwitcher-zh-TW-1.9.14-build13-unsigned.ipa](https://github.com/ccwu0918/muse-switcher/raw/ios-builds/MuseSwitcher-zh-TW-1.9.14-build13-unsigned.ipa)

SHA-256：`61692b5e029d6851e036ab6a7372f23a449040a41dd84c218d54bc561bdc29aa`

SideStore／AltStore 來源：`https://raw.githubusercontent.com/ccwu0918/muse-switcher/ios-builds/source.json`

更新：

- 帳號清單在剩餘額度與方案後方顯示 Meta Muse 的額度重置日期，例如「1/5 重置」／「resets 1/5」，日期格式跟著 App 語言；日期已過時不顯示

建置：ios 分支 commit 7a1de5f，[GitHub Actions 紀錄](https://github.com/ccwu0918/muse-switcher/actions/runs/53252587037)。用同一個 Apple ID 覆蓋安裝可保留資料。

---

## 1.9.14（build 12）

下載：[MuseSwitcher-zh-TW-1.9.14-build12-unsigned.ipa](https://github.com/ccwu0918/muse-switcher/raw/ios-builds/MuseSwitcher-zh-TW-1.9.14-build12-unsigned.ipa)

SHA-256：`4227b51a6d8b2a51171e7adaf0ecd42bc6090a20a8ea426fdcb583224ba6a036`

SideStore／AltStore 來源：`https://raw.githubusercontent.com/ccwu0918/muse-switcher/ios-builds/source.json`（在「來源」按＋貼上，之後有新 build 可在 SideStore 內一鍵更新）

更新：

- 批次產線加入工作後自動收起鍵盤，鍵盤上方也有「收起鍵盤」
- **回覆只記錄這次的內容**：Muse 頁面沒有可辨識的訊息區塊時，改從頁面文字找到這次的提示詞，只取它後面到下一則使用者訊息之前的內容，並去掉頁尾介面文字
- 新增「加入新工作時清除已完成的工作」（預設開啟，失敗的保留）；佇列左滑到底直接刪除
- 方案名稱（免費方案／Free plan 等）跟著 App 語言顯示
- 關於頁新增「複製 SideStore／AltStore 來源網址」

建置：ios 分支 commit 7eef688，[GitHub Actions 紀錄](https://github.com/ccwu0918/muse-switcher/actions/runs/53249876988)。用同一個 Apple ID 覆蓋安裝可保留資料。

---

## 1.9.14（build 11）

下載：[MuseSwitcher-zh-TW-1.9.14-build11-unsigned.ipa](https://github.com/ccwu0918/muse-switcher/raw/ios-builds/MuseSwitcher-zh-TW-1.9.14-build11-unsigned.ipa)

SHA-256：`abd0dd7c068fb557802d3b130c6fc42a326e4effbd85bd976c325f1f2f49ba0d`

更新：

- **快捷指令跟著 App 語言**：App 內建的 4 個，以及電腦版備份帶來的 4 個預設（總結要點、核查來源、轉成表格、繼續深入），只要沒改過，切換繁中／简中／English 就會換成對應語言；自己新增或改過的不動
- **版本顯示 build 編號**：「設定 › 關於」顯示 1.9.14 (11)
- **自動檢查更新**：預設開啟，最多每 12 小時一次；也可按「檢查更新」。有新 build 時提示並可開啟下載連結（只讀取本分支的 `latest.json`，不會自動安裝）
- 簡體翻譯「内核结论」改為「核心结论」；英文介面的語言設定標題改為 Language

建置：ios 分支 commit 0bb148e，[GitHub Actions 紀錄](https://github.com/ccwu0918/muse-switcher/actions/runs/53245083760)。用同一個 Apple ID 覆蓋安裝可保留資料。

---

## 1.9.14（build 10）

下載：[MuseSwitcher-zh-TW-1.9.14-build10-unsigned.ipa](https://github.com/ccwu0918/muse-switcher/raw/ios-builds/MuseSwitcher-zh-TW-1.9.14-build10-unsigned.ipa)

SHA-256：`fbd7614c37a9a35d8f7d9d5652c78a77e27972c72216f240787e132e3c922aac`

更新：

- **不再重送**：已送出的工作會記住帳號與對話網址；暫停後接續時，先開回該對話確認提示詞已經在裡面，再繼續監看回覆。確認不到回覆時標為失敗、請你到帳號內查看，不會自動重送
- **截圖不再暫停**：截圖、控制中心、通知不算進入背景；真的切到其他 App 時先等約 20 秒，回來就不中斷；暫停後回到 App 會自動繼續
- 修正「只使用勾選的 N 個帳號」數字多 1（清掉殘留的已刪除帳號）；勾選多個帳號但每筆只派給 1 個時會提示，並可一鍵改用「每個帳號各做一次」
- 回覆只記錄這筆提示詞之後的內容；工作詳情開啟更快（長回覆先顯示前 2,000 字）；已完成的工作在佇列中直接顯示回覆開頭
- 內建快捷指令沒改過時會跟著 App 語言顯示

建置：ios 分支 commit c6c9d98，[GitHub Actions 紀錄](https://github.com/ccwu0918/muse-switcher/actions/runs/53240670531)。用同一個 Apple ID 覆蓋安裝可保留資料。

---

## 1.9.14（build 9）

下載：[MuseSwitcher-zh-TW-1.9.14-build9-unsigned.ipa](https://github.com/ccwu0918/muse-switcher/raw/ios-builds/MuseSwitcher-zh-TW-1.9.14-build9-unsigned.ipa)

SHA-256：`63fcda6f54ef08b67146bdfe9f9f855726e0c285f6cb809a259685b8c7faaaa0`

更新：

- **批次產線修正**：不在畫面上的帳號原本找不到 Muse 的輸入欄位，訊息沒有送出；現在背景使用的網頁會以全螢幕大小停放在 App 畫面後方再操作。所有帳號都失敗時，會列出每個帳號各自的失敗原因
- **加入方式**：預設「整段一筆」，帶空行的長提示詞不會被拆開；新增「每個帳號各做一次」，讓多個帳號同時做同一件事
- **可修改工作**：點佇列中的工作即可修改提示詞，已完成或失敗的會重新排入
- 週額度用完但有備用額度的帳號仍會派工；失敗時改派下一個帳號；執行中的工作顯示轉動圈與已執行時間；完成時跳出通知並震動
- **介面**：帳號清單下方改成三個帶文字的按鈕（最多額度／巡檢／批次產線），巡檢中可按「停止巡檢」；第一次開啟顯示使用說明（右上角 ? 可再看）；帳號頁右上角合併成「功能」選單
- **多國語言**：繁體中文、简体中文、English，預設跟隨 iPhone 語言，可在「設定 › 語言 / Language」切換

建置：ios 分支 commit 67a72e4，[GitHub Actions 紀錄](https://github.com/ccwu0918/muse-switcher/actions/runs/53180200720)。用同一個 Apple ID 覆蓋安裝可保留資料。

---

## 1.9.14（build 8）

下載：[MuseSwitcher-zh-TW-1.9.14-build8-unsigned.ipa](https://github.com/ccwu0918/muse-switcher/raw/ios-builds/MuseSwitcher-zh-TW-1.9.14-build8-unsigned.ipa)

SHA-256：`cf306f7353da2b86348bd4e3f1cf611a67754514b9315ffea907174317b04a48`

更新：

- **帳號排序**：在帳號清單長按帳號、上下拖曳即可排序。置頂帳號固定在最上方，置頂與未置頂各自排序；搜尋篩選時不能拖曳。排序會保存，匯出備份也會保留順序
- 同步上游 #67：載入較早的訊息或回覆串流時，閱讀位置不會跳動
- 包含 build 7 的修正（深色模式、右下角按鈕交換）

建置：ios 分支 commit 9dd1d45，[GitHub Actions 紀錄](https://github.com/ccwu0918/muse-switcher/actions/runs/53159066343)。用同一個 Apple ID 覆蓋安裝可保留資料。

---


## 1.9.14（build 7）

下載：[MuseSwitcher-zh-TW-1.9.14-build7-unsigned.ipa](https://github.com/ccwu0918/muse-switcher/raw/ios-builds/MuseSwitcher-zh-TW-1.9.14-build7-unsigned.ipa)

SHA-256：`fcd69f25ce5ed58bf115a4399670a6e77745891991214c8495323cd837269ce1`

更新：

- 跟上上游 v1.9.14：深色模式下，粗體、斜體、程式碼、引用等文字也套用深色配色；長對話改從最新訊息往回處理，新訊息不會漏掉
- 帳號清單右下角的「立即巡檢」與「多帳號批次產線」按鈕左右交換
- 包含 build 6 的修正（可匯入 Mac 版備份、匯入結果在設定頁內顯示）

建置：ios 分支 commit 432c144，[GitHub Actions 紀錄](https://github.com/ccwu0918/muse-switcher/actions/runs/53022044000)。用同一個 Apple ID 覆蓋安裝可保留資料。

---


## 1.9.13（build 6）

下載：[MuseSwitcher-zh-TW-1.9.13-build6-unsigned.ipa](https://github.com/ccwu0918/muse-switcher/raw/ios-builds/MuseSwitcher-zh-TW-1.9.13-build6-unsigned.ipa)

SHA-256：`2e09e19f186425c0afbec94e5d97e4b2b603f635df5eafe24b1e8d45b0c22747`

修正：

- **可以匯入 Mac 版 Muse Switcher 匯出的備份。** Mac 版的備份檔沒有 `version`、`cipher` 欄位，舊版 iOS 在檢查密碼之前就判定「格式無效」，所以不論密碼對錯結果都一樣。
- **匯入、匯出、WebDAV 的結果改在設定頁內以對話框顯示，處理中會顯示進度。** 舊版的訊息畫在被設定頁蓋住的主畫面上，看起來像「輸入密碼後沒有任何反應」。
- 錯誤訊息更清楚：不是備份檔、密碼錯誤分開說明。

建置：ios 分支 commit 2c07510，[GitHub Actions 紀錄](https://github.com/ccwu0918/muse-switcher/actions/runs/52977150299)。用同一個 Apple ID 覆蓋安裝可保留資料。

---


## 1.9.13（build 5）— 舊版

下載：[MuseSwitcher-zh-TW-1.9.13-build5-unsigned.ipa](https://github.com/ccwu0918/muse-switcher/raw/ios-builds/MuseSwitcher-zh-TW-1.9.13-build5-unsigned.ipa)

Muse Switcher 臺灣繁體中文 iOS／iPadOS 版 1.9.13（build 5），未簽章 IPA，需自行用 Sideloadly 等工具以自己的 Apple ID 簽章安裝。

這是 [ccwu0918/muse-switcher](https://github.com/ccwu0918/muse-switcher) fork 的 `ios` 分支（commit 3700de7）由 GitHub Actions 建置的非官方版本，不是上游 [lucaisgrowing/muse-switcher](https://github.com/lucaisgrowing/muse-switcher) 的正式發行。

## build 5 更新
- 改用上游最新的 muse_bridge.js：閱讀舊訊息時不會被拉回最底部、深色主題、blob／data 檔案下載
- 下載的檔案存到「檔案」App 的「我的 iPhone › Muse Switcher › Downloads」，並開啟分享選單（上限 50 MB）
- muse.ai 語音通話與語音輸入可使用麥克風（第一次會詢問）
- 設定新增「Muse 網頁外觀」：跟隨系統／淺色／深色
- WebDAV 上傳遇到資料夾不存在時自動建立後重試
- 繁中轉換改用上游官方 zh-TW 表；快捷指令要求 Muse 以繁體中文回覆

## 安裝
- 最低 iOS／iPadOS 17；iPhone 與 iPad 皆可
- 用 Sideloadly 以 Apple ID 簽章安裝；安裝後到「設定 › 一般 › VPN 與裝置管理」信任開發者，並開啟「開發者模式」
- 免費 Apple ID 簽的 App 7 天後失效，用同一個 Apple ID 重新安裝可保留資料；可在 Sideloadly 勾選自動續簽
- 已安裝舊版者直接覆蓋安裝即可

SHA-256：`5e83071dda1d95c157e8064991d96562714d71b36b1ce324239bdaa078e7dd66`

建置紀錄：https://github.com/ccwu0918/muse-switcher/actions/runs/52762996526
