# FR-20261206-public-sanitize『公開版去敏』

## 1. 改了什麼
- `run-backup.sh`：主機名稱、備份倉庫位置（含雲端遠端名稱）、安裝目錄、本機轉送連接埠、狀態回報網址、要備份的 PostgreSQL／MySQL 容器名稱、根目錄封裝的額外排除路徑與憑證資料夾名稱，全部改由環境變數提供；資料庫項目名稱改成依設定產生（MySQL 項目由 `database-mysql-1panel` 改為 `database-mysql`，PostgreSQL 項目改為 `database-postgresql-<容器名>`）。未設定 `BACKUP_STATUS_URL` 時不回報狀態。
- `Docs/custom-queries/backup-status-query.py`：服務名稱、腳本路徑、狀態檔路徑與部署指紋改讀環境變數；時間改用主機本地時區（原本固定 UTC+8）；未設定指紋時保守判為不符。
- `Docs/custom-queries/backup-status.md`、`Docs/FR/ARCHIVE-2026.md`：移除主機商、主機名稱、本機個人路徑、部署指紋值、同主機其他服務與容器的細節，改成通用說法。
- 移除 `run-backup.sh.before-retry-fix-20261022T014126Z`（修改前的舊腳本備份，含內部網域與主機路徑）與 `NOTE-RETIRED.md`（含主機商與雲端備份位置）。
- 新增 `README.md`、`LICENSE`（MIT）、`.env.example`，更新 `.gitignore`。

## 2. 為什麼要改
準備以全新歷史公開為 `rabbitvillage/rcss-vps-gd-clean`，必須移除主機、網域、路徑與維運細節，讓別人可用自己的環境變數部署。

## 3. 修改前行為
腳本把主機名稱、雲端倉庫、安裝目錄、連接埠、狀態網址與四個特定資料庫容器寫死；狀態一律回報到固定網址。查詢程式寫死路徑、指紋與 UTC+8。

## 4. 修改後行為
備份流程、重試規則、快照核驗邏輯不變；差別只在設定來源改為環境變數。缺少必要變數（`BACKUP_SERVER_NAME`、`BACKUP_REPOSITORY_ROOT`）時腳本立即結束。資料庫項目由設定決定，預期項目清單也由同一份設定獨立推導。若沿用舊備份倉庫，MySQL 與容器資料庫的項目標籤名稱會與舊快照不同（不影響還原，只影響依標籤比對歷史）。

## 5. 影響檔案
`run-backup.sh`、`Docs/custom-queries/backup-status-query.py`、`Docs/custom-queries/backup-status.md`、`Docs/FR/ARCHIVE-2026.md`、`run-backup.sh.before-retry-fix-20261022T014126Z`（移除）、`NOTE-RETIRED.md`（移除）、`README.md`、`LICENSE`、`.env.example`、`.gitignore`、本檔。

## 6. 對交易、下單、風控、資料判斷的影響
無交易／下單／風控程式。備份範圍改為依設定決定：若部署時漏設資料庫容器變數，該資料庫不會被備份（腳本會照設定推導預期清單，因此不會報錯），部署時需確認設定完整。
