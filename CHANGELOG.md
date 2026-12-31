# 變更紀錄

Woow_podman_code_server_package 的變更。版本號就是 [`VERSION`](VERSION)：`<code-server 版本>-<套件修訂>`，
同時也是本機映像 `localhost/woow-code-server` 的標籤，所以只有映像內容改變時才升版（升版代表每台主機都要重新建置
映像，小主機要 10–15 分鐘）。只改單元檔、腳本或文件的變更記在「未發版」段落，不升版號。這個檔案從 2026-12-09
開始記錄，更早的變更請看 git 紀錄與 PR。

## 4.151.0-1

- code-server 從 4.139.1 升到 **4.151.0**（Code 1.151.0），修正兩個上游安全公告：GHSA-gcvg-jpfh-4xm8（上游 4.141.1
  修正）與 GHSA-rxmr-m2mw-855x（上游 4.151.0 修正）。基底映像 `docker.io/codercom/code-server:4.151.0`（多架構
  index `sha256:b38b1610d4571f3d63ef45ee6382ec5737fc333224f3e2e5a10e53bcead028ea`，2026-12-31 讀回；仍是 Debian
  trixie，ENTRYPOINT、使用者與工作目錄和 4.139.1 相同）。`Containerfile` 照舊只寫標籤、不釘 digest。
- code-server 自帶、只用來執行 IDE 本身的 Node 從 24.20.0 升到 **24.22.3**（上游 4.141.1 起的 Node 24.22.x 修正
  Brotli 解壓的遠端執行漏洞，並拒絕壓縮過的請求內容）。pi、Claude Code、Codex 用的系統 Node 22（NodeSource）不變。
- 上游的 argon2 從 0.44 升到 0.45：升級後原本的登入可能失效，打開 IDE 時要再輸入一次密碼（密碼不變，
  `scripts/show-password.sh` 照舊可以查）。
- 登入 cookie 的 `Secure` 旗標改依 `X-Forwarded-Proto`／`Forwarded` 標頭決定。預設只聽 127.0.0.1 的 HTTP 沒有這些
  標頭，行為和以前一樣；經 tailscale serve 或其他 HTTPS proxy 進來時，proxy 有送 `X-Forwarded-Proto: https` 才會
  加上 `Secure`（tailscale serve 是否送出尚未確認）。
- **日誌遮罩（和 HA 外掛 0.1.28 同一支補丁）：** `CODE_SERVER_LOG_LEVEL` 設成 `trace` 或 `debug` 時，code-server
  原本會把整份環境變數（含額外環境變數的值）、啟動參數（含登入密碼）和終端機裡打的、顯示的內容寫進日誌。映像建置時
  現在會套用 `patches/patch-code-server-log-secrets.mjs`（與 HA 外掛逐位元相同）：環境變數只記名稱；啟動參數裡的
  `password`、`hashed-password`、`github-auth` 顯示成 `<redacted>`；OAuth 登入的 token 請求只記欄位名稱；設定資料庫
  （`trace` 加上 `VSCODE_TRACE_STORAGE`）只記指令和項目名稱；終端機程序最多只記 `info`。補丁只認 code-server
  4.151.0，每一行都要剛好比對到一次，否則建置失敗（`tests/code-server-log-secrets.test.mjs`）。`trace`、`debug`
  仍然很詳細（檔案路徑、擴充功能自己印的內容），只在除錯時用，分享日誌前先看過。
- **4.139.1-14 到 4.139.1-15 期間把日誌等級設成 `trace` 或 `debug` 過的主機請處理：** 用
  `scripts/install.sh --rotate-password` 換登入密碼，換掉當時額外環境變數裡的機密，以及在終端機裡打過或顯示過的
  機密。升級不會清掉主機 journal 裡的舊紀錄（`podman logs`、`journalctl --user`）；容器裡的 IDE 日誌檔不在 volume
  上，容器重建後就沒有了。
- Code 1.151 會把 IDE volume 裡的狀態（`User/globalStorage/state.vscdb` 等）轉成新格式。`scripts/upgrade.sh` 升級失敗時
  會自動換回升級前的映像與單元檔，但不會還原 volume；舊版讀新格式狀態沒有驗證過，需要時用升級前的備份
  （`scripts/restore.sh`）還原。
- 映像內容改變，`VERSION` 升為 `4.151.0-1`（code-server 版本換了，套件修訂從 1 重新算），
  `quadlet/code-server.container` 的 `Image=` 同步。下方「未發版（4.139.1-15 之後）」段落的設定引擎 2.0.8 與文件
  修正也隨這一版一起發布。
- `PARITY_CONTRACT.md` 升為 1.8：§2.1 `CODE_SERVER_VERSION` 改為 4.151.0（Code 1.151.0）、P01 同步，三個 repo 同一天
  開 PR（§8）。

## 未發版（4.139.1-15 之後）

- 設定引擎 2.0.8（與 Woow_cockpit `app-settings/` 逐位元組相同，測試釘選 SHA-256）：設定變更的 `try-restart` 回報成功後，再觀察服務 15 秒；服務在這段時間停止、失敗，或被 systemd 反覆重新啟動（例如新設定讓應用一啟動就結束），也算套用失敗並自動回退（2.0.7 看不到這種情況）。有服務重新啟動的套用因此多花約 15 秒。設定頁「等待重新啟動」的提示不再列出主機上沒有的服務，也不列計時器執行的一次性工作。從 2.0.5 升上來，一併帶入 2.0.6–2.0.7：首次安裝欄位的保護（2.0.6）、secret 還不存在時 `podman secret create` 不加 `--replace`（podman 4.9.3 會拒絕），以及背景套用失敗時把這次改過的 env 鍵改回原值並重新套用、頁面顯示「已回退」（2.0.7）。需要認得引擎 2.0.8 的 Cockpit（`BOUND_REPLAY_ENGINES` 含 2.0.8），請先更新 Cockpit 再更新這個套件。映像與單元檔都沒有變，所以不升版。
- 修正 Cockpit 與繁中指南的說明。重設會清除本機 Pi 狀態，原本已停止的 code-server 會維持停止。重設行為不變。
- 修正 Cockpit 設定頁在安裝後一直顯示「有服務還在等待重新啟動：code-server-health.service」。這個健康檢查由計時器每 30 秒
  執行一次，不需要重新啟動，`install.sh` 現在會把它從等待清單移除。映像與單元檔都沒有變，所以不升版。
  已經安裝 `4.139.1-15` 的主機：在套件資料夾執行 `git pull` 與 `scripts/install.sh --yes`，再到設定頁按「重新讀取設定」，
  提示就會消失，執行中的 code-server 不會重新啟動（刻意停止的 code-server 會被 `install.sh` 啟動）。
  更舊的版本照平常用 `scripts/upgrade.sh` 升級（升級本身會重新啟動 code-server）。

## 4.139.1-15

- Cockpit 可選填 Git 作者名稱與 Email，讓終端機及 Pi 沿用同一組容器預設。
  清空任一欄即可恢復該欄原本的 Git 取值方式，主機 Git 檔案維持唯讀。
- 此版變更新映像的啟動程式，須建好 `4.139.1-15` 映像並更新 code-server
  才能使用。更新後儲存這兩欄只會重啟執行中的 code-server。

## 4.139.1-14

- Codex 沙箱提示（4.139.1-13 起）不再依賴 bubblewrap 錯誤訊息的確切文字。每次 Codex 要在沙箱裡執行指令前，
  shim 先跑一個很小的 bubblewrap 測試（`LC_ALL=C`）；只要測試失敗、訊息裡有「Permission denied」（EACCES）
  就顯示提示，不管 bubblewrap 前後怎麼寫。EPERM（例如不允許 user namespace）仍不提示。測試不快取。
- `bwrap --help`、`bwrap --version` 與不帶參數的呼叫不再跑這個測試，也不會印提示。
- 呼叫端的 `LC_ALL` 指定的 locale 沒有安裝時，這個測試不會在指令的錯誤輸出多加自己的警告行。
- 提示文字、bubblewrap 自己的錯誤、指令輸出與結束碼都不變。shim 與 HA 外掛（0.1.24）、PaaS（`paas-odoo-ci`）
  逐位元相同（PARITY_CONTRACT §2.4 共用檔，sha256 `cc147b45…`）；`PARITY_CONTRACT.md` 維持 1.5，§9 新增一筆
  變更控管偏差紀錄。
- 映像內容改變，`VERSION` 升為 `4.139.1-14`，`quadlet/code-server.container` 的 `Image=` 同步。下方「未發版」
  段落的單元檔、腳本與文件變更也隨這一版一起發布。

## 未發版（4.139.1-13 之後）

- Settings engine 2.0.5 (Woow_cockpit release 2026.12.12.2, commit `6cb2ca08b58e2d4d27f44c7518c0da51796421b4`; byte-identical, pinned by SHA-256): extra environment variables also refuse other spellings of a protected name, i.e. another case or extra `__` around it (`tz`, `__CODE_SERVER_TZ__`, `npm_config_prefix`); names refused before keep the same error, and `config/settings.json` is unchanged. Requires Cockpit 2026.12.12.2 or later for bound replay: older Cockpit binds replays only for engines 2.0.3 and 2.0.4.

- Settings engine 2.0.4 candidate: refuse settings, actions and retries when systemd state cannot be confirmed, before writing settings or starting a job; pinned by SHA-256.

- Settings engine 2.0.3 candidate (Woow_cockpit commit `07c1731e0087e78274d846d540e377fc8159e379`): bound replay checks the observed run ID under the settings lock; new run IDs include random entropy. Legacy unbound replay remains available to old clients.

### 新增：Cockpit「應用軟體」設定頁（三平台設定對齊）

- 採用 WOOWTECH 應用設定引擎（協定 v2，引擎 2.0.1，與 Woow_cockpit `app-settings/` 逐位元相同）：
  `scripts/settings.py`、`scripts/lib/woow_app_settings.py`、`config/settings.json`。Cockpit「工具 → 應用軟體 →
  code-server → 設定」依這份清單顯示表單，項目與文字和 HA 外掛、PaaS 對齊。
- 設定引擎更新為 2.0.2（與 Woow_cockpit `app-settings/` 逐位元相同，測試釘住新的 SHA-256）：超過 2^53 的數字直接拒絕，不會再讓設定頁讀取失敗；podman 出錯時密碼欄顯示「無法確認」（`secret-unknown`），不再當成未設定，清除時也會拒絕；套用前先檢查整個請求與每個要改寫的 env 檔，之後的步驟失敗時逐項說明哪些已保存（`partial`），已保存的部分按「重新套用」即可生效；「重新套用」會再問一次原本要確認的事（`{"confirm": true}`）。測試用的假 podman 對不存在的 secret 改用 podman 自己的「no such secret」訊息回答。
- 設定項目：時區、日誌等級、pi 預設 provider／模型（只在第一次安裝時使用）；進階：工作目錄、Tailscale 前門開關、
  節點名稱與 auth key、額外環境變數。
- 維護動作「重設 pi 狀態（一次性）」：`scripts/reset-pi-state.sh` 刪除並重建 pi 狀態 volume
  `woow-code-server-pi-data`（`/data/pi-agent`），範圍與 HA 外掛的 `reset_pi_state` 相同；code-server 執行中時
  會先停止、清空後再啟動並重新初始化。
- 新的 env 鍵：`CODE_SERVER_TZ`（預設 `Asia/Taipei`，原本寫死在單元檔）與 `CODE_SERVER_LOG_LEVEL`（預設 `info`，
  也就是 code-server 原本的預設）。舊的 env 檔沒有這兩個鍵時照舊渲染（`scripts/render-args.sh`），
  `install.sh` 只會提醒範例裡有新的鍵。
- 額外環境變數存在 `~/.config/woow-code-server/woow-code-server-extra.env`（0600），單元以 `EnvironmentFile=`
  讀取；`install.sh` 在檔案不存在時建立空檔。單元或映像固定的變數、登入密碼、AI 金鑰與 Token 都不能在這裡設定。
- `install.sh` 每次執行都寫入 `~/.config/woow-code-server/package-dir`（0600），Cockpit 由此找到套件；
  `uninstall.sh` 會移除它。
- 在設定頁換了 Tailscale auth key 之後，`install.sh` 會重新啟動 sidecar，讓還沒登入的節點使用新的 key。

### 不變

- 映像內容不變，`VERSION` 仍是 `4.139.1-13`。
- `PARITY_CONTRACT.md` 不變：時區預設仍是 §2.3 釘選的 `Asia/Taipei`；改成其他時區是那台主機自己的選擇（HA
  外掛與 PaaS 也都能改時區）。

## 4.139.1-13（#35）

- 容器的安全政策（例如 Docker 預設的 AppArmor profile）擋掉 bubblewrap 需要的 mount 時，沙箱裡的 Codex 指令
  錯誤開頭會多一行，說明原因與該讀哪份文件（`security/codex/README.md`）。
- bubblewrap 自己的錯誤、指令輸出與結束碼不變；沙箱正常或因其他原因失敗時不多印任何東西。
- bwrap shim 與 HA 外掛（0.1.20）、PaaS 逐位元相同（PARITY_CONTRACT §2.4 共用檔）。
