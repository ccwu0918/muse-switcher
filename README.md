# Muse Switcher iOS 繁中版下載

## 1.9.13（build 5）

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
