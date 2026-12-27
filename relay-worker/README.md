# Muse Switcher — 免費公網加密中繼（Cloudflare Worker）

如果手機和電腦**不在同一個 Wi-Fi**（例如出門用 4G/5G），可以 1 分鐘將本資料夾部署到你自己的 Cloudflare 帳號（**免費額度每天 10 萬次請求**）。

中繼只負責轉發 **AES-256-GCM 端對端加密後的密文幀**，伺服器看不到任何對話、帳號資訊或 Cookie。

## 一鍵部署步驟

> ⚠️ **注意**：必須先 `cd relay-worker` 進入本資料夾再執行指令！如果在儲存庫根資料夾直接執行，Wrangler 會報 `Could not detect a directory containing static files`。

1. 在電腦終端進入本資料夾並登入 Cloudflare：
   ```bash
   cd relay-worker
   npx wrangler login
   ```
> ⚠️ **請加上 `--config wrangler.toml`**：儲存庫根資料夾也有一份 `wrangler.jsonc`（用來發布官方網站 `docs/`）。實測即使已經進入 `relay-worker`，Wrangler 仍可能讀到根資料夾的設定，把官網當成靜態網站部署成名為 `muse-switcher` 的 Worker，`/health` 會回 404。明確指定設定檔即可避免。

2. 部署 Worker：
   ```bash
   npx wrangler deploy --config wrangler.toml
   ```
3. 部署完成後終端會顯示一個網址，例如：
   `https://muse-switcher-relay.<your-subdomain>.workers.dev`
4. 直接貼到桌面端 **「手機連線 → 公網加密中繼」**（自動相容 `https://` 與 `wss://`），點選 **「儲存並連線」** 會自動執行 3 步實測（位址規範化 + `/health` 檢測 + WebSocket 加密通道握手），綠勾通過後掃描 QR Code 即可在 4G/5G 外網暢聊！

## 常見問題排查

- **部署輸出出現 `Read NN files from the assets directory ...\docs`，或名稱是 `muse-switcher`（沒有 `-relay`）、`/health` 回 404**：部署到的是官網，不是中繼服務。請在 `relay-worker` 資料夾執行 `npx wrangler deploy --config wrangler.toml`，確認輸出有 `RELAY_ROOM` Durable Object 綁定、網址是 `muse-switcher-relay.<你的子網域>.workers.dev`，再用 `npx wrangler delete --name muse-switcher` 刪掉誤部署的 Worker。
- **`Could not detect a directory containing static files`**：未進入 `relay-worker` 資料夾，請先執行 `cd relay-worker` 再執行 `npx wrangler deploy --config wrangler.toml`。
- **不確定是否部署成功**：把終端輸出整段貼到桌面端「手機連線 → 部署報錯一鍵排障」即可自動診斷並實測連通性。
- **從舊版 v1 Worker 升級到 v2（推薦）**：新版 `worker.js` 支援 `Authorization: Bearer` 標頭驗證（不再在 WebSocket URL 查詢參數中暴露 `token`）、房間用戶端上限與頻率限制。已部署舊版 v1 的使用者升級桌面端後會自動以相容模式保持連線，拉取最新程式碼後在 `relay-worker` 資料夾重新執行一次 `npx wrangler deploy --config wrangler.toml` 即可無縫切到 v2。
