# rcss-vps-gd

A hardened, single-file **VPS full-backup script** that streams everything worth keeping on
a Docker host into an append-only [restic](https://restic.net/) repository stored on Google
Drive (or any [rclone](https://rclone.org/) remote), plus a read-only status checker.

> Status: the original deployment has been retired. This repository is a sanitized public
> copy of the scripts and documentation.

## What it backs up

Each item is streamed with `restic backup --stdin-from-command` (no full temp copies):

- Host health / observation / system inventory / Docker inventory / journal tail (text manifests)
- Host PostgreSQL (`pg_dumpall`), configurable PostgreSQL containers, an optional MySQL container
- Every Docker volume (`tar`), every container (`docker export`), all images (`docker image save`, batches of 10)
- Root filesystem (`tar`, excluding volatile paths, Docker data, the install dir and credentials)

## Architecture

| Path | Role |
|---|---|
| `run-backup.sh` | Backup runner (meant to be a systemd oneshot service). Starts `rclone serve restic --append-only` on loopback, backs up each component, retries only strictly classified transient repository write errors (max 3 attempts), verifies the snapshot set against an independently planned component list, writes a status file and optionally posts progress to a status endpoint. |
| `Docs/custom-queries/backup-status-query.py` | Read-only checker for one backup invocation (systemd + journal + status file), prints an allow-listed JSON summary. |
| `Docs/custom-queries/backup-status.md` | How to run and interpret the checker (Traditional Chinese). |
| `Docs/FR/` | Feature refinement records (Traditional Chinese). |

## Requirements

Linux with systemd, bash, Docker, `jq`, `curl`, `nc`, `python3`, plus `restic` and `rclone`
binaries in `$BACKUP_INSTALL_ROOT/bin/`.

## Configuration

Secrets are passed as **systemd credentials** (`LoadCredentialEncrypted=` / `$CREDENTIALS_DIRECTORY`), never as environment variables:

| Credential file | Purpose |
|---|---|
| `rclone.conf` | rclone config (encrypted) |
| `rclone-config.pass` | password for the encrypted rclone config |
| `restic-repository.pass` | restic repository password |
| `web-status-token` | optional 64-char bearer token for the status endpoint |

Environment variables (see `.env.example`):

| Variable | Required | Default | Description |
|---|---|---|---|
| `BACKUP_SERVER_NAME` | yes | – | Host name recorded in snapshots |
| `BACKUP_REPOSITORY_ROOT` | yes | – | `remote:path` of the restic repo |
| `BACKUP_INSTALL_ROOT` | no | `/opt/vps-backup` | Script + `bin/` location |
| `BACKUP_REST_PORT` | no | `8732` | Loopback port for `rclone serve restic` |
| `BACKUP_STATUS_URL` | no | empty (disabled) | Progress POST endpoint |
| `BACKUP_HOST_POSTGRES` | no | `1` | Dump host PostgreSQL |
| `BACKUP_POSTGRES_CONTAINERS` | no | empty | Space-separated PostgreSQL container names |
| `BACKUP_MYSQL_CONTAINER` | no | empty | MySQL container name |
| `BACKUP_EXTRA_EXCLUDES` | no | empty | Extra absolute paths excluded from the root FS archive |
| `BACKUP_CREDSTORE_NAME` | no | `vps-backup` | Credstore folder excluded from the root FS archive |
| `BACKUP_UNIT`, `BACKUP_STATUS_FILE`, `BACKUP_BASELINE_SHA256` | no | see script | Used by the status checker |

## Run

Install as a systemd oneshot service with `RuntimeDirectory=` and encrypted credentials, then:

```bash
systemctl start <your-backup-unit>.service
journalctl -u <your-backup-unit>.service
```

Read-only check (on the host):

```bash
BACKUP_BASELINE_SHA256=<sha256-of-verified-script> python3 Docs/custom-queries/backup-status-query.py
```

Backups are append-only; the script never prunes, unlocks or restores. A successful run is
**not** a restore test.

## License

MIT — see [LICENSE](LICENSE).

---

## 繁體中文說明

rcss-vps-gd『VPS 主機整機備份腳本』把 Docker 主機上的系統資訊、資料庫、資料卷、容器、映像與根目錄檔案，以串流方式送進僅可新增（append-only）的 restic 備份倉庫，倉庫放在 Google Drive 或任何 rclone 遠端。另附一支唯讀狀態查詢程式。

- 密碼與設定檔一律用 systemd credentials『系統服務憑證』傳入，不放環境變數。
- 主機名稱、備份倉庫位置、要備份的資料庫容器、狀態回報網址等都由環境變數提供，見 `.env.example`。
- 只會在嚴格判定為暫時性寫入錯誤時重試（最多三次），結束前比對預期項目與快照是否一一對應。
- 備份成功不等於已做還原驗證，也不可當成交易訊號。原部署已退役，本 repo 為去敏後的公開版。授權：MIT。
