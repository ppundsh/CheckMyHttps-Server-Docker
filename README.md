# CheckMyHTTPS API Server (Docker)

> Docker Compose setup for self-hosting a [CheckMyHTTPS](https://github.com/checkmyhttps/checkmyhttps) API server using Caddy and PHP-FPM Alpine (~65 MB RAM idle). Supports both direct auto-HTTPS and Cloudflare Proxy.

本專案提供基於 Docker Compose 的 **CheckMyHTTPS 自建驗證伺服器（API Server）** 部署配置，適用於 1 GB RAM 等較低記憶體規格的 VPS 環境。

---

## CheckMyHTTPS 原理與自建伺服器運作機制

### 1. CheckMyHTTPS 專案檢測原理

一般瀏覽器的 HTTPS 驗證僅檢查網站憑證是否由系統或瀏覽器信任的根憑證機構（Root CA）簽發。若本機或網路閘道（例如企業 SSL 檢測代理、防毒軟體 HTTPS 掃描，或遭植入惡意根憑證的環境）使用已受信任的自簽根憑證動態簽發假憑證並進行中間人攔截（MITM），瀏覽器仍會顯示連線安全。

[CheckMyHTTPS](https://checkmyhttps.net/) 採用**雙視角憑證指紋比對**來偵測此類攔截：

1. **用戶端採集**：瀏覽器擴充套件（或行動端 App）取得當前連線網站的 TLS 憑證鏈與葉節點憑證 `SHA-256` 指紋。
2. **第三方伺服器查詢**：擴充套件向外部的 Check Server 發送查詢請求，提供目標網域（`host`）、埠號（`port`）與（選填）用戶端解析到的 `ip`。
3. **獨立取證回傳**：Check Server 從另一條獨立網路路徑直接連線至目標站點，擷取其看到的憑證鏈 `SHA-256` 指紋並簽章回傳。
4. **指紋比對判定**：用戶端驗證伺服器簽章無誤後，比對兩端看到的憑證指紋（或憑證鏈簽發者指紋）。若不一致，即提示連線可能存在中間人攔截或代理替換。

### 2. 自建 Check Server 運作機制

上游 `server-php/www/api.php` 接收來自擴充套件的請求後，依序執行以下處理流程：

1. **API 端點與健康檢查**：
   * `GET /api.php?info`：回傳伺服器版本與名稱並附帶簽章，供擴充套件在啟動或儲存設定時驗證公鑰與伺服器連線狀態。
   * `GET` / `POST /api.php`：接收 `host`、`port` 與選填的 `ip` 參數以查詢目標憑證。
2. **網域正規化與內網防護（SSRF 防護）**：
   * 透過 PHP `intl` 擴充（`Normalizer` 與 `idn_to_ascii`）將國際化網域（IDN）正規化並轉換為 Punycode。
   * 解析或驗證目標 IP 時，透過 `FILTER_FLAG_NO_PRIV_RANGE | FILTER_FLAG_NO_RES_RANGE` 拒絕所有私有與保留網段（回傳 `PRIVATE_HOST`），防止伺服器被利用作為內網掃描跳板；僅當目標網域列於 `$TRUSTED_HOSTS`（直連模式下的自身主機）時，才會改連 `127.0.0.1` 進行本機自我檢測。
3. **記憶體快取（`tmpfs`）**：
   * 若 `$use_cache = true`，伺服器會在 `/var/tmp/cmh_cache/` 以檔案快取目標網域解析出的 IP 與憑證指紋（預設 TTL 為 `21600` 秒 / 6 小時），減少重複對同一站點發起 TLS 握手。
   * 預設 `$LOG_REQS = false`，伺服器不保存用戶端來源 IP 或瀏覽紀錄。
4. **憑證鏈擷取**：
   * 未命中快取時，使用 `stream_socket_client` 搭配 `SNI_enabled => true` 與目標 `host:port` 建立 TLS 連線，擷取完整 `peer_certificate_chain` 並逐層計算 `SHA-256` 指紋。
5. **RSA-4096 回應簽章驗證**：
   * 伺服器將回傳 JSON 欄位依序串接後，以 `/etc/cmh_key/private_key` 計算 `RSA-SHA256` 簽章並寫入 `signature` 欄位。
   * 用戶端以預先設定的 `public_key` 驗證該簽章。即使查詢流量本身經過受監控網路或 CDN 代理，第三方亦無法在沒有私鑰的情況下偽造或竄改檢查結果（驗簽失敗會被擴充套件以 `SIGNATURE` 錯誤攔截）。

---

## 與上游 Dockerfile 的架構差異

相較於上游 `checkmyhttps/checkmyhttps` 專案內的 `server-php/Dockerfile`，本配置做出以下調整：

* **降低記憶體佔用（實測待機約 65 MB RAM）**：以 `caddy:2-alpine` 搭配 `php:8.3-fpm-alpine`（`pm = ondemand`）取代 `php:apache`，並將 `tmpfs` 快取上限設為 `32 MB`。
* **憑證與映像檔解耦**：支援 Caddy 自動申請／續期 Let's Encrypt 憑證，也支援搭配 **Cloudflare 橘雲（Proxy）+ 15 年 Origin 憑證 + Origin Rules**（隱藏源站 IP 且不佔用主機 `443` Port）。
* **最小權限與安全隔離**：
  * `www/` 與憑證採唯讀掛載（`:ro`）。
  * API 回應簽章用的 RSA-4096 私鑰放在 Webroot 之外，並鎖定僅容器內 `www-data`（`UID 82`）可唯讀讀取（`chmod 400`）。
  * Caddy 主動攔截 `/config.php`（回傳 `403`）；`php-fpm` 不對宿主機暴露任何 Port。
* **移除建置期依賴**：`Dockerfile` 在編譯安裝完 PHP `intl` 擴充套件後即移除編譯工具（`g++`、`icu-dev`）。
* **不綁定上游 GPL 程式碼**：Repo 內不直接打包 `api.php`，由 `init.sh` 在初始化或更新時直接從官方 GitHub 下載最新版本。

---

## 系統架構

### 模式 A：直連自動 HTTPS（`docker-compose.yml`）
```text
Browser Extension (CheckMyHTTPS)
  │ HTTPS (443)
  ▼
cmh-caddy (caddy:2-alpine, Auto Let's Encrypt)
  │ 127.0.0.1:9000 (network_mode: "service:caddy")
  ▼
cmh-php (php:8.3-fpm-alpine)
  ├── /var/www/cmh_api/api.php      (ro)
  ├── /etc/cmh_key/private_key      (ro, UID 82)
  └── /var/tmp/cmh_cache            (32MB tmpfs)
```

### 模式 B：Cloudflare 橘雲代理 + Origin 憑證（`docker-compose.cloudflare.yml`）
```text
Browser Extension (CheckMyHTTPS)
  │ HTTPS (443)
  ▼
Cloudflare Proxy (Origin Rule -> rewrite port e.g. 8443)
  │ HTTPS (8443, Cloudflare Origin CA Cert)
  ▼
cmh-caddy (caddy:2-alpine)
  │ Docker bridge network (php:9000)
  ▼
cmh-php (php:8.3-fpm-alpine)
  ├── /var/www/cmh_api/api.php      (ro)
  ├── /etc/cmh_key/private_key      (ro, UID 82)
  └── /var/tmp/cmh_cache            (32MB tmpfs)
```

---

## 檔案結構

```text
.
├── Caddyfile.cloudflare.example  # Cloudflare 橘雲模式 Caddy 設定範本
├── Caddyfile.direct.example      # 直連自動 HTTPS 模式 Caddy 設定範本
├── Dockerfile                    # php:8.3-fpm-alpine 建置檔（安裝 intl 擴充）
├── LICENSE
├── README.md
├── config.php.example            # CheckMyHTTPS 設定檔範本
├── docker-compose.cloudflare.yml # Cloudflare 橘雲模式 Compose 檔
├── docker-compose.yml            # 直連自動 HTTPS 模式 Compose 檔
├── init.sh                       # 一鍵下載 api.php、生成 RSA-4096 金鑰與設定檔
└── zz-ondemand.conf              # PHP-FPM ondemand 程序池設定
```

---

## 兩種部署模式比較

| 比較項目 | 模式 A：直連自動 HTTPS (`direct`) | 模式 B：Cloudflare 橘雲 (`cloudflare`) |
| :--- | :--- | :--- |
| **適用情境** | 不經過第三方代理，避免第三方記錄查詢網域 | 希望**隱藏主機真實 IP**，或不想佔用主機 `80` / `443` Port |
| **TLS 憑證** | Caddy 自動申請並續期 Let's Encrypt | Cloudflare 15 年免費 Origin Certificate |
| **需開放埠號** | `80/tcp`、`443/tcp` | 自訂埠號（預設 `8443/tcp`），搭配 Origin Rule 對外仍走 `443` |
| **DNS 設定** | A / AAAA 記錄直指主機（無 CDN 代理） | A / AAAA 記錄開啟橘雲（Proxied） |
| **Compose 檔案** | `docker-compose.yml` | `docker-compose.cloudflare.yml` |

> **註**：在模式 B 下，雖然流量經過 Cloudflare，但 **RSA-4096 簽章私鑰只存在你的主機容器內**，Cloudflare 無法偽造或竄改檢查結果（一旦竄改會立即被瀏覽器擴充套件的簽章驗證攔截）。

---

## 快速開始

### 前置需求
* Linux 伺服器，已安裝 `docker`、`docker compose`、`curl`、`openssl`
* 一個指向該伺服器的網域名稱（以下以 `cmh.example.com` 為例）

### 1. 下載專案並執行初始化腳本

```bash
git clone https://github.com/ppundsh/CheckMyHttps-Server-Docker.git
cd CheckMyHttps-Server-Docker
chmod +x init.sh
./init.sh
```

`init.sh` 支援互動式輸入，也可用命令列參數直接執行：

* **模式 A（直連自動 HTTPS）**：
  ```bash
  ./init.sh --mode direct --domain cmh.example.com --ip 203.0.113.10
  ```
* **模式 B（Cloudflare 橘雲）**：
  ```bash
  ./init.sh --mode cloudflare --domain cmh.example.com
  ```

腳本會自動完成：
1. 從官方 GitHub 下載最新 `www/api.php`
2. 產生一組 RSA-4096 簽章金鑰（`keys/private_key` 與 `www/download/public_key`），並鎖定私鑰權限為 `82:82`、`400`
3. 依所選模式產生 `Caddyfile` 與 `www/config.php`

---

### 2. 啟動服務

#### 若選擇模式 A（直連自動 HTTPS）

1. 確認網域 DNS 已直指主機 IP（不可開啟 CDN 代理）。
2. 開放防火牆 `80` 與 `443` 埠：
   ```bash
   sudo ufw allow 80/tcp
   sudo ufw allow 443/tcp
   ```
3. 建置並啟動：
   ```bash
   docker compose up -d --build
   ```

#### 若選擇模式 B（Cloudflare 橘雲）

1. 到 Cloudflare 後台 **SSL/TLS → 源伺服器 (Origin Server) → 建立憑證**：
   * 保留預設 15 年有效期與 `*.example.com` / `cmh.example.com` 產出憑證。
   * 將 **源憑證 (Origin Certificate)** 存為 `origin/cert.pem`。
   * 將 **私鑰 (Private Key)** 存為 `origin/key.pem`，並執行 `chmod 600 origin/key.pem`。
2. 在 Cloudflare **DNS** 確認 `cmh.example.com` 為 **已代理（橘雲）**。
3. 在 Cloudflare **SSL/TLS → 概覽** 維持 **完整 (Full)** 即可；若想單獨對這個子網域啟用嚴格驗證，可到 **規則 → 組態規則** 針對 `Hostname eq "cmh.example.com"` 單獨設定 SSL 為 **完整（嚴格）**，不會影響其他子網域。
4. 在 Cloudflare **規則 → 源站規則 (Origin Rules)** 建立規則（讓外部擴充套件一樣連標準 `443` 網址）：
   * 條件：`主機名稱` `等於` `cmh.example.com`
   * 動作：**目的地連接埠 (Destination Port) → 重寫為 `8443`**
5. 開放防火牆 `8443` 埠並啟動：
   ```bash
   sudo ufw allow 8443/tcp
   docker compose -f docker-compose.cloudflare.yml up -d --build
   ```

---

## 測試驗證與客戶端設定

### 1. 驗證伺服器 API

```bash
curl -s "https://cmh.example.com/api.php?info"; echo
curl -s "https://cmh.example.com/api.php?host=example.com&port=443"; echo
```

* 第一條應回傳包含 `"version"`、`"title"` 與 `"signature"` 的 JSON。
* 第二條應回傳 `example.com` 的 `"sha256"` 憑證指紋鏈與 `"signature"`（沒有出現 `ENCRYPTION_IMPOSSIBLE` 代表私鑰讀取與簽章皆正常）。

### 2. 設定 CheckMyHTTPS 瀏覽器擴充套件

印出伺服器的 RSA 公鑰：
```bash
cat www/download/public_key
```

打開瀏覽器的 **CheckMyHTTPS** 擴充套件設定頁面：
* **Check server URL**：填入 `https://cmh.example.com/`（注意結尾需加上 `/`）
* **Public key**：完整貼上包含 `-----BEGIN PUBLIC KEY-----` 至 `-----END PUBLIC KEY-----` 的內容
* 按下儲存，顯示驗證成功即可使用。

---

## 維護與常見問題 (FAQ)

### 1. 如何更新上游 `api.php`？
只會重新下載 `www/api.php`，不會覆蓋你現有的 `Caddyfile`、`config.php` 與 RSA 金鑰：
```bash
./init.sh --update-api
docker compose restart php   # 若使用 Cloudflare 模式請加上 -f docker-compose.cloudflare.yml
```

### 2. Cloudflare 模式想改用 `8443` 以外的 Port 怎麼設定？
在專案目錄建立 `.env` 填入你想映射的宿主機 Port（例如 `CMH_HTTPS_PORT=28443`），同步修改 Cloudflare Origin Rule 的目的地連接埠與防火牆規則，再重跑 `docker compose -f docker-compose.cloudflare.yml up -d` 即可，不需修改 `Caddyfile`。

### 3. 為什麼檢查部分套用 Cloudflare CDN 的網站會亮紅燈（`invalid`）？
這通常是 **CDN 造成的正常誤報**，不一定代表遭到中間人攻擊：
* **ECDSA / RSA 雙憑證差異**：Cloudflare 常為同一個網域同時配備 ECDSA 與 RSA 兩張合法憑證。瀏覽器與 PHP 後端握手的加密套件不同時，會拿到不同指紋的合法憑證。
* **Anycast 節點地區差異**：若你的裝置與自建伺服器位於不同國家／地區，連線到同一個 Cloudflare Anycast IP 會由不同邊緣節點回應，在憑證輪換期間也可能出現指紋差異。
* **確認方式**：點擊瀏覽器網址列鎖頭查看憑證「簽發者 (Issuer)」，若仍是 Google Trust Services、Let's Encrypt、Cloudflare、DigiCert 等正規 CA 且網域相符即屬安全。

---

## 安全提醒

* `keys/private_key` 與 `origin/key.pem` 切勿上傳至公開 Git 倉庫（已列入 `.gitignore`）。
* 僅用於個人或受信任環境，請勿將本自建端點公開大量分享，以免主機頻寬或 IP 遭濫用。

---

## 致謝與授權

* 核心驗證程式 `api.php` 來自官方專案：[checkmyhttps/checkmyhttps](https://github.com/checkmyhttps/checkmyhttps)（採用 **GPL-3.0** 授權）。
* 本倉庫內之 Docker 設定檔、Caddy 範本與 `init.sh` 腳本採用 **MIT** 授權。
