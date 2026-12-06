#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

# All deployment-specific values come from the environment (see .env.example).
# Required: BACKUP_SERVER_NAME, BACKUP_REPOSITORY_ROOT. Others have generic defaults.
readonly SERVER_NAME="${BACKUP_SERVER_NAME:?set BACKUP_SERVER_NAME}"
readonly INSTALL_ROOT="${BACKUP_INSTALL_ROOT:-/opt/vps-backup}"
readonly RESTIC_BIN="${INSTALL_ROOT}/bin/restic"
readonly RCLONE_BIN="${INSTALL_ROOT}/bin/rclone"
# rclone remote + path, e.g. "myremote:VPS-Backup/<host>/restic"
readonly REPOSITORY_ROOT="${BACKUP_REPOSITORY_ROOT:?set BACKUP_REPOSITORY_ROOT}"
readonly RCLONE_REMOTE="${REPOSITORY_ROOT%%:*}:"
readonly REST_PORT="${BACKUP_REST_PORT:-8732}"
[[ "$REST_PORT" =~ ^[0-9]{1,5}$ ]] || { printf '[rcss-vps-gd] invalid BACKUP_REST_PORT\n'; exit 64; }
readonly REST_SERVER="http://127.0.0.1:${REST_PORT}/"
readonly SCRIPT_PATH="${INSTALL_ROOT}/run-backup.sh"
# Optional status dashboard endpoint; leave empty to disable status posting.
readonly WEB_STATUS_URL="${BACKUP_STATUS_URL:-}"
# Optional: space-separated container names to dump.
read -r -a POSTGRES_CONTAINERS <<< "${BACKUP_POSTGRES_CONTAINERS:-}"
readonly MYSQL_CONTAINER="${BACKUP_MYSQL_CONTAINER:-}"
readonly BACKUP_HOST_POSTGRES="${BACKUP_HOST_POSTGRES:-1}"
# Optional: space-separated absolute paths to exclude from the root-filesystem archive.
read -r -a EXTRA_EXCLUDES <<< "${BACKUP_EXTRA_EXCLUDES:-}"
readonly CREDSTORE_NAME="${BACKUP_CREDSTORE_NAME:-vps-backup}"

source_health_state() {
  printf 'SYSTEMD_ACTIVE_SERVICES\n'
  systemctl list-units --type=service --state=active --no-legend --plain --no-pager \
    | sed -E 's/[[:space:]].*$//' \
    | sort
  printf 'SYSTEMD_FAILED_UNITS\n'
  systemctl --failed --no-legend --plain --no-pager \
    | sed -E 's/[[:space:]].*$//' \
    | sort
  printf 'DOCKER_CONTAINER_STATE\n'
  docker ps -aq \
    | xargs -r docker inspect --format '{{.Id}}{{printf "\t"}}{{.Name}}{{printf "\t"}}{{.State.Status}}{{printf "\t"}}{{.State.Running}}{{printf "\t"}}{{.State.Restarting}}{{printf "\t"}}{{.State.Dead}}{{printf "\t"}}{{.State.OOMKilled}}{{printf "\t"}}{{.State.Paused}}{{printf "\t"}}{{.State.ExitCode}}{{printf "\t"}}{{.State.Pid}}{{printf "\t"}}{{.State.StartedAt}}{{printf "\t"}}{{.State.FinishedAt}}{{printf "\t"}}{{.RestartCount}}{{printf "\t"}}{{with index .State "Health"}}{{.Status}}{{printf "\t"}}{{.FailingStreak}}{{else}}none{{printf "\t"}}0{{end}}' \
    | sort
}

source_observation() {
  date -u
  hostnamectl
  uptime
  free -h
  df -hT
  systemctl --failed --no-pager || true
  docker ps -a --no-trunc
}

source_system_inventory() {
  printf 'HOST_AND_KERNEL\n'
  hostnamectl
  uname -a
  printf 'FILESYSTEMS_AND_MOUNTS\n'
  lsblk -o NAME,PATH,TYPE,SIZE,FSTYPE,FSVER,LABEL,UUID,MOUNTPOINTS
  findmnt --real
  df -hT
  printf 'NETWORK\n'
  ip -brief address
  ip route show
  printf 'USERS_AND_GROUPS\n'
  getent passwd
  getent group
  printf 'PACKAGES\n'
  dpkg-query -W
  printf 'MANUAL_PACKAGES\n'
  apt-mark showmanual
  printf 'SNAPS\n'
  snap list || true
  printf 'ENABLED_UNITS\n'
  systemctl list-unit-files --state=enabled --no-pager
  printf 'TIMERS\n'
  systemctl list-timers --all --no-pager
  printf 'FIREWALL_UFW\n'
  ufw status verbose || true
  printf 'FIREWALL_NFT\n'
  nft list ruleset || true
  printf 'FIREWALL_IPTABLES\n'
  iptables-save || true
  printf 'ROOT_CRONTAB\n'
  crontab -l || true
  printf 'DOCKER_VERSION\n'
  docker version
  printf 'DOCKER_INFO\n'
  docker info
}

source_docker_inventory() {
  local object_id
  printf 'DOCKER_PS_ALL\n'
  docker ps -a --no-trunc
  printf 'DOCKER_IMAGES\n'
  docker image ls -a --no-trunc --digests
  printf 'DOCKER_VOLUMES\n'
  docker volume ls
  printf 'DOCKER_NETWORKS\n'
  docker network ls
  printf 'DOCKER_CONTAINER_INSPECT\n'
  while IFS= read -r object_id; do
    [ -n "$object_id" ] || continue
    docker inspect "$object_id" || true
  done < <(docker ps -aq)
  printf 'DOCKER_IMAGE_INSPECT\n'
  while IFS= read -r object_id; do
    [ -n "$object_id" ] || continue
    docker image inspect "$object_id" || true
  done < <(docker image ls -aq --no-trunc | sort -u)
  printf 'DOCKER_VOLUME_INSPECT\n'
  while IFS= read -r object_id; do
    [ -n "$object_id" ] || continue
    docker volume inspect "$object_id" || true
  done < <(docker volume ls -q)
  printf 'DOCKER_NETWORK_INSPECT\n'
  while IFS= read -r object_id; do
    [ -n "$object_id" ] || continue
    docker network inspect "$object_id" || true
  done < <(docker network ls -q)
}

source_postgres_container() {
  local container="$1"
  [[ "$container" =~ ^[A-Za-z0-9_.-]+$ ]]
  exec docker exec -u postgres "$container" sh -lc \
    'exec pg_dumpall -U "${POSTGRES_USER:-postgres}"'
}

source_mysql_container() {
  [[ "$MYSQL_CONTAINER" =~ ^[A-Za-z0-9_.-]+$ ]]
  exec docker exec "$MYSQL_CONTAINER" sh -lc \
    'export MYSQL_PWD="${MYSQL_ROOT_PASSWORD:?}"; exec mysqldump -uroot --all-databases --single-transaction --quick --skip-lock-tables --routines --events --triggers --hex-blob --default-character-set=utf8mb4 --set-gtid-purged=OFF'
}

source_volume() {
  local volume="$1"
  local mountpoint
  [[ "$volume" =~ ^[A-Za-z0-9_.-]+$ ]]
  mountpoint="$(docker volume inspect --format '{{.Mountpoint}}' "$volume")"
  case "$mountpoint" in
    /var/lib/docker/volumes/*/_data) ;;
    *) return 70 ;;
  esac
  test -d "$mountpoint"
  exec tar \
    --format=pax \
    --one-file-system \
    --numeric-owner \
    --acls \
    --xattrs \
    --xattrs-include='*' \
    --sparse \
    --sort=name \
    --atime-preserve=system \
    --warning=no-file-changed \
    --ignore-failed-read \
    -C "$mountpoint" \
    -cf - \
    .
}

source_images() {
  local image_id
  local image_ids=()
  shift
  if [ "$#" -lt 1 ] || [ "$#" -gt 10 ]; then
    return 64
  fi
  for image_id in "$@"; do
    [[ "$image_id" =~ ^sha256:[0-9a-f]{64}$ ]]
    image_ids+=("$image_id")
  done
  exec docker image save "${image_ids[@]}"
}

source_container() {
  local container_id="$1"
  [[ "$container_id" =~ ^[0-9a-f]{64}$ ]]
  docker container inspect "$container_id" >/dev/null
  exec docker export "$container_id"
}

source_root_filesystem() {
  local path
  local -a extra=()
  for path in ${EXTRA_EXCLUDES[@]+"${EXTRA_EXCLUDES[@]}"}; do
    [[ "$path" == /* ]] || return 64
    extra+=("--exclude=.${path}")
  done
  exec tar \
    --format=pax \
    --one-file-system \
    --numeric-owner \
    --acls \
    --xattrs \
    --xattrs-include='*' \
    --sparse \
    --sort=name \
    --atime-preserve=system \
    --warning=no-file-changed \
    --ignore-failed-read \
    --exclude=./proc \
    --exclude=./sys \
    --exclude=./dev \
    --exclude=./run \
    --exclude=./tmp \
    --exclude=./lost+found \
    --exclude=./swapfile \
    --exclude=./swap.img \
    --exclude=./var/lib/docker \
    --exclude=./var/lib/containerd \
    --exclude=./var/lib/postgresql \
    --exclude=./var/cache \
    --exclude=./var/lib/apt/lists \
    --exclude=./var/lib/snapd/cache \
    --exclude=./var/lib/systemd/coredump \
    --exclude=./var/crash \
    --exclude=./var/log \
    "--exclude=.${INSTALL_ROOT}" \
    "--exclude=./etc/credstore.encrypted/${CREDSTORE_NAME}" \
    ${extra[@]+"${extra[@]}"} \
    -C / \
    -cf - \
    .
}

source_dispatch() {
  local source_name="${1:-}"
  shift || true
  case "$source_name" in
    health-state) source_health_state ;;
    observation) source_observation ;;
    system-inventory) source_system_inventory ;;
    docker-inventory) source_docker_inventory ;;
    journal-tail) exec journalctl --no-pager -n 2000 --output=short-iso-precise ;;
    db-postgresql-host) exec runuser -u postgres -- pg_dumpall ;;
    db-postgresql-container) source_postgres_container "$@" ;;
    db-mysql) source_mysql_container ;;
    volume) source_volume "$@" ;;
    images) source_images "$source_name" "$@" ;;
    container) source_container "$@" ;;
    root-filesystem) source_root_filesystem ;;
    *) return 64 ;;
  esac
}

if [ "${1:-}" = "__source" ]; then
  shift
  source_dispatch "$@"
  exit 0
fi

safe_log() {
  printf '[rcss-vps-gd] %s\n' "$1"
}

write_status() {
  printf '%s\t%s\t%s\n' "$1" "$2" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    > "${RUNTIME_DIRECTORY}/last-status"
}

web_component() {
  case "$1" in
    repository-open) printf 'repository_open' ;;
    pre-health-state) printf 'pre_health' ;;
    pre-observation) printf 'pre_observation' ;;
    system-inventory) printf 'system_inventory' ;;
    docker-inventory) printf 'docker_inventory' ;;
    journal-tail) printf 'journal_tail' ;;
    database-*) printf 'databases' ;;
    docker-volume-*) printf 'docker_volumes' ;;
    docker-container-*) printf 'docker_containers' ;;
    docker-images-*) printf 'docker_images' ;;
    root-filesystem) printf 'root_filesystem' ;;
    post-*) printf 'post_state' ;;
    snapshot-confirmation) printf 'verification' ;;
    *) printf 'verification' ;;
  esac
}

web_phase() {
  case "$1" in
    docker-images|root_filesystem) printf 'uploading' ;;
    verification) printf 'verifying' ;;
    *) printf 'collecting' ;;
  esac
}

post_web_status() {
  local status="$1"
  local component="$2"
  local phase="$3"
  local completed_at="$4"
  local token payload
  if [ -z "${STATUS_RUN_ID:-}" ] ||
     [ -z "$WEB_STATUS_URL" ] ||
     [ ! -s "${CREDENTIALS_ROOT}/web-status-token" ] ||
     ! command -v curl >/dev/null 2>&1; then
    return 0
  fi
  token="$(tr -d '\r\n' < "${CREDENTIALS_ROOT}/web-status-token")" || return 0
  [ "${#token}" -eq 64 ] || return 0
  payload="$(jq -nc \
    --arg runId "$STATUS_RUN_ID" \
    --arg status "$status" \
    --arg phase "$phase" \
    --arg component "$component" \
    --argjson startedAt "$STATUS_STARTED_AT_MS" \
    --argjson completedAt "$completed_at" \
    --argjson snapshotsCreated "${SNAPSHOT_COUNT:-0}" \
    --argjson storageTotalBytes "${STORAGE_TOTAL_BYTES:-null}" \
    --argjson storageUsedBytes "${STORAGE_USED_BYTES:-null}" \
    --argjson storageFreeBytes "${STORAGE_FREE_BYTES:-null}" \
    '{runId:$runId,status:$status,phase:$phase,startedAt:$startedAt,completedAt:$completedAt,snapshotsCreated:$snapshotsCreated,currentComponent:$component,storageTotalBytes:$storageTotalBytes,storageUsedBytes:$storageUsedBytes,storageFreeBytes:$storageFreeBytes}')" || return 0
  {
    printf 'silent\n'
    printf 'show-error\n'
    printf 'fail\n'
    printf 'connect-timeout = 8\n'
    printf 'max-time = 15\n'
    printf 'retry = 2\n'
    printf 'retry-delay = 1\n'
    printf 'request = "POST"\n'
    printf 'url = "%s"\n' "$WEB_STATUS_URL"
    printf 'header = "Authorization: Bearer %s"\n' "$token"
    printf 'header = "Content-Type: application/json"\n'
  } | curl --config - --data-binary "$payload" >/dev/null 2>&1 || true
  token=''
  return 0
}

collect_storage_observation() {
  local about_json quota_line total_bytes free_bytes
  about_json="$("$RCLONE_BIN" about "$RCLONE_REMOTE" --json 2>/dev/null)" || return 0
  quota_line="$(jq -er '
    if ((.total | type) == "number") and
       ((.free | type) == "number") and
       (.total > 0) and
       (.free >= 0) and
       (.free <= .total) and
       (.total == (.total | floor)) and
       (.free == (.free | floor))
    then [.total, .free] | @tsv
    else error("invalid quota")
    end
  ' <<< "$about_json")" || return 0
  IFS=$'\t' read -r total_bytes free_bytes <<< "$quota_line"
  [[ "$total_bytes" =~ ^[0-9]+$ ]] || return 0
  [[ "$free_bytes" =~ ^[0-9]+$ ]] || return 0
  STORAGE_TOTAL_BYTES="$total_bytes"
  STORAGE_FREE_BYTES="$free_bytes"
  STORAGE_USED_BYTES=$((total_bytes - free_bytes))
  return 0
}

update_web_progress() {
  local component phase
  component="$(web_component "$1")"
  if [ "$component" = "${LAST_WEB_COMPONENT:-}" ]; then
    return 0
  fi
  LAST_WEB_COMPONENT="$component"
  phase="$(web_phase "$component")"
  post_web_status running "$component" "$phase" null
}

cleanup() {
  if [ -n "${RCLONE_PID:-}" ] && kill -0 "$RCLONE_PID" 2>/dev/null; then
    kill "$RCLONE_PID" 2>/dev/null || true
    wait "$RCLONE_PID" 2>/dev/null || true
  fi
}

unexpected_error() {
  local exit_code="$?"
  trap - ERR
  write_status failed "${CURRENT_COMPONENT:-internal}"
  if [ -n "${STATUS_RUN_ID:-}" ]; then
    local component phase
    component="$(web_component "${CURRENT_COMPONENT:-internal}")"
    phase="$(web_phase "$component")"
    post_web_status failed "$component" "$phase" "$(date +%s%3N)"
  fi
  safe_log "failed component=${CURRENT_COMPONENT:-internal}"
  exit "$exit_code"
}

trap cleanup EXIT
trap unexpected_error ERR

readonly CREDENTIALS_ROOT="${CREDENTIALS_DIRECTORY:?missing systemd credentials}"
readonly RUNTIME_ROOT="${RUNTIME_DIRECTORY:?missing systemd runtime directory}"
STATUS_RUN_ID=""
STATUS_STARTED_AT_MS=0
LAST_WEB_COMPONENT=""
SNAPSHOT_COUNT=0
COMPLETED_COMPONENTS=()
ACCEPTED_SNAPSHOT_IDS=()
STORAGE_TOTAL_BYTES=null
STORAGE_USED_BYTES=null
STORAGE_FREE_BYTES=null

for required_file in rclone.conf rclone-config.pass restic-repository.pass; do
  if [ ! -s "${CREDENTIALS_ROOT}/${required_file}" ]; then
    safe_log "missing credential=${required_file}"
    exit 78
  fi
done

exec 9> "${RUNTIME_ROOT}/backup.lock"
if ! flock -n 9; then
  safe_log 'another local backup is active'
  exit 75
fi

JOB_ID="${RCSS_BACKUP_JOB_ID:-$(date -u +%Y%m%dT%H%M%SZ)}"
if [[ ! "$JOB_ID" =~ ^[A-Za-z0-9._-]+$ ]]; then
  safe_log 'invalid job identifier'
  exit 64
fi
STATUS_RUN_ID="$(< /proc/sys/kernel/random/uuid)"
STATUS_STARTED_AT_MS="$(date +%s%3N)"

RCLONE_RUNTIME_CONFIG="${RUNTIME_ROOT}/rclone.conf"
if [ ! -s "$RCLONE_RUNTIME_CONFIG" ]; then
  install -m 0600 "${CREDENTIALS_ROOT}/rclone.conf" "$RCLONE_RUNTIME_CONFIG"
fi
export RCLONE_CONFIG="$RCLONE_RUNTIME_CONFIG"
export RCLONE_PASSWORD_COMMAND="cat ${CREDENTIALS_ROOT}/rclone-config.pass"
export RCLONE_BWLIMIT="8M"
export RESTIC_PASSWORD_FILE="${CREDENTIALS_ROOT}/restic-repository.pass"
export RESTIC_CACHE_DIR="${RUNTIME_ROOT}/restic-cache"
export PATH="${INSTALL_ROOT}/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

mkdir -p -m 0700 "$RESTIC_CACHE_DIR"

"$RCLONE_BIN" serve restic \
  --addr="127.0.0.1:${REST_PORT}" \
  --append-only \
  --cache-objects=false \
  --log-level=ERROR \
  "$REPOSITORY_ROOT" &
RCLONE_PID=$!

REPOSITORY_READY=0
for _ in {1..100}; do
  if ! kill -0 "$RCLONE_PID" 2>/dev/null; then
    break
  fi
  if nc -z -w 1 127.0.0.1 "$REST_PORT" >/dev/null 2>&1; then
    REPOSITORY_READY=1
    break
  fi
  sleep 0.1
done
if [ "$REPOSITORY_READY" -ne 1 ]; then
  safe_log 'repository transport unavailable'
  exit 69
fi

RESTIC=(
  nice -n 15
  ionice -c3
  "$RESTIC_BIN"
  --no-lock
  -r "rest:${REST_SERVER}"
  -o rest.connections=2
)

CURRENT_COMPONENT="repository-open"
write_status running "$CURRENT_COMPONENT"
update_web_progress "$CURRENT_COMPONENT"
"${RESTIC[@]}" snapshots --latest 1 >/dev/null

retryable_backup_error() {
  # A fresh restic process reloads committed indexes. Never relax append-only.
  python3 - "$1" "$2" <<'PY_RETRY'
import re
import sys
from pathlib import Path

if sys.argv[2] != "1":
    raise SystemExit(1)
with Path(sys.argv[1]).open("rb") as stream:
    stream.seek(0, 2)
    if stream.tell() > 1024 * 1024:
        raise SystemExit(1)  # Do not classify a truncated diagnostic log.
    stream.seek(0)
    text = stream.read().decode("utf-8", errors="replace")
# Source errors, authentication errors and integrity errors are not transient.
permanent = re.compile(
    r"wrong password|no key found|password is incorrect|permission denied|"
    r"access denied|unauthorized|invalid credentials|invalid_grant|"
    r"subprocess.*(?:failed|exit)|command.*(?:failed|exit status)|"
    r"unable to read|files could not be read|read errors|"
    r"hash mismatch|checksum.*(?:mismatch|invalid)|ciphertext|corrupt|"
    r"no space left|input/output error|context canceled",
    re.IGNORECASE,
)
if permanent.search(text):
    raise SystemExit(1)
# Only retry a failed repository flush, not unknown fatal outcomes.
fatal_lines = [line for line in text.splitlines() if line.startswith("Fatal:")]
if not fatal_lines or any(not line.startswith(
    "Fatal: unable to save snapshot: error flushing repository:"
) for line in fatal_lines):
    raise SystemExit(1)
transient = re.compile(
    r"unexpected HTTP response \((?:429|500|502|503|504)\)|"
    r"connection reset by peer|connection refused|i/o timeout|"
    r"TLS handshake timeout|unexpected EOF|temporary failure in name resolution",
    re.IGNORECASE,
)
prior_transient = set()
qualified_collision = False
failures = 0
for line in text.splitlines():
    match = re.search(r"^Save\(<(index/[0-9a-f]+)>\) returned error, retrying .*unexpected HTTP response \((500|502|503|504)\)", line)
    if match:
        prior_transient.add(match.group(1))
    match = re.search(r"^Save\(<([^>]+)>\) failed:(.*)$", line)
    if not match:
        continue
    object_id, error = match.groups()
    failures += 1
    if not re.fullmatch(r"(?:index|data)/[0-9a-f]+", object_id):
        raise SystemExit(1)
    if "unexpected HTTP response (403)" in error:
        # SAME index, with its own preceding ambiguous 5xx write.
        if object_id not in prior_transient:
            raise SystemExit(1)
        qualified_collision = True
    elif not transient.search(error):
        raise SystemExit(1)
# The terminal reason must also agree with the approved write failures.
for line in fatal_lines:
    if "unexpected HTTP response (403)" in line:
        if not qualified_collision:
            raise SystemExit(1)
    elif not transient.search(line):
        raise SystemExit(1)
# A collision must not mask a separate permission error or unknown request.
for line in text.splitlines():
    if "unexpected HTTP response (401)" in line:
        raise SystemExit(1)
    if "unexpected HTTP response (403)" in line and not (
        re.match(r"^Save\(<index/[0-9a-f]+>\) failed:", line) or
        line.startswith("Fatal: unable to save snapshot: error flushing repository:")
    ):
        raise SystemExit(1)
raise SystemExit(0 if failures else 1)
PY_RETRY
}

backup_component() {
  local component="$1"
  local destination="$2"
  local attempt=1 max_attempts=3 attempt_log exit_code delay snapshot_id
  local -a pipeline_status
  shift 2
  CURRENT_COMPONENT="$component"
  write_status running "$component"
  update_web_progress "$component"
  safe_log "start component=${component}"
  while :; do
    attempt_log="$(mktemp "${RUNTIME_ROOT}/backup-attempt-${JOB_ID}-${attempt}.XXXXXX")"
    if "${RESTIC[@]}" backup \
      --host "$SERVER_NAME" \
      --tag "run=${JOB_ID}" \
      --tag "invocation=${STATUS_RUN_ID}" \
      --tag 'mode=incremental' \
      --tag "component=${component}" \
      --stdin-from-command \
      --stdin-filename "$destination" \
      -- "$@" 2>&1 | tee "$attempt_log"; then
      pipeline_status=("${PIPESTATUS[@]}")
    else
      pipeline_status=("${PIPESTATUS[@]}")
    fi
    if [ "${pipeline_status[1]}" -ne 0 ]; then
      safe_log "attempt log failed component=${component} attempt=${attempt}"
      return 74
    fi
    exit_code="${pipeline_status[0]}"
    if [ "$exit_code" -eq 0 ]; then
      snapshot_id="$(sed -nE 's/^snapshot ([0-9a-f]{8,64}) saved$/\1/p' "$attempt_log")"
      if [[ ! "$snapshot_id" =~ ^[0-9a-f]{8,64}$ ]]; then
        safe_log "snapshot receipt missing or ambiguous component=${component}"
        return 65
      fi
      SNAPSHOT_COUNT=$((SNAPSHOT_COUNT + 1))
      COMPLETED_COMPONENTS+=("$component")
      ACCEPTED_SNAPSHOT_IDS+=("$snapshot_id")
      safe_log "done component=${component}"
      return 0
    fi
    if [ "$attempt" -ge "$max_attempts" ] ||
       ! retryable_backup_error "$attempt_log" "$exit_code"; then
      safe_log "attempt failed component=${component} attempt=${attempt} exit=${exit_code} log=${attempt_log##*/}"
      return "$exit_code"
    fi
    if [ "$attempt" -eq 1 ]; then delay=30; else delay=90; fi
    safe_log "retry component=${component} next_attempt=$((attempt + 1))/${max_attempts} delay_seconds=${delay} reason=transient_repository_write"
    sleep "$delay"
    attempt=$((attempt + 1))
  done
}

safe_log "begin run=${JOB_ID}"

backup_component pre-health-state manifests/pre-health-state.txt \
  "$SCRIPT_PATH" __source health-state
backup_component pre-observation manifests/pre-observation.txt \
  "$SCRIPT_PATH" __source observation
backup_component system-inventory manifests/system-inventory.txt \
  "$SCRIPT_PATH" __source system-inventory
backup_component docker-inventory manifests/docker-inventory.txt \
  "$SCRIPT_PATH" __source docker-inventory
backup_component journal-tail manifests/journal-tail.txt \
  "$SCRIPT_PATH" __source journal-tail

if [ "$BACKUP_HOST_POSTGRES" = "1" ]; then
  backup_component database-postgresql-host databases/postgresql-host/cluster.sql \
    "$SCRIPT_PATH" __source db-postgresql-host
fi
for pg_container in ${POSTGRES_CONTAINERS[@]+"${POSTGRES_CONTAINERS[@]}"}; do
  [[ "$pg_container" =~ ^[A-Za-z0-9_.-]+$ ]]
  backup_component "database-postgresql-${pg_container}" "databases/postgresql-${pg_container}/cluster.sql" \
    "$SCRIPT_PATH" __source db-postgresql-container "$pg_container"
done
if [ -n "$MYSQL_CONTAINER" ]; then
  backup_component database-mysql databases/mysql/all-databases.sql \
    "$SCRIPT_PATH" __source db-mysql
fi

VOLUMES_LIST="$(docker volume ls --format '{{.Name}}' | sort)"
mapfile -t VOLUMES <<< "${VOLUMES_LIST}"
if [ -z "${VOLUMES_LIST}" ]; then
  safe_log 'no Docker volumes found'
  exit 66
fi
for volume in "${VOLUMES[@]}"; do
  [[ "$volume" =~ ^[A-Za-z0-9_.-]+$ ]]
  backup_component "docker-volume-${volume}" "docker-volumes/${volume}.tar" \
    "$SCRIPT_PATH" __source volume "$volume"
done

CONTAINERS_LIST="$(docker container ls -aq --no-trunc | sort -u)"
mapfile -t CONTAINERS <<< "${CONTAINERS_LIST}"
if [ -z "${CONTAINERS_LIST}" ]; then
  safe_log 'no Docker containers found'
  exit 66
fi
for container_id in "${CONTAINERS[@]}"; do
  [[ "$container_id" =~ ^[0-9a-f]{64}$ ]]
  backup_component "docker-container-${container_id}" "docker-containers/${container_id}.tar" \
    "$SCRIPT_PATH" __source container "$container_id"
done

IMAGES_LIST="$(docker image ls -aq --no-trunc | sort -u)"
mapfile -t IMAGES <<< "${IMAGES_LIST}"
if [ -z "${IMAGES_LIST}" ]; then
  safe_log 'no Docker images found'
  exit 66
fi
IMAGE_BATCH=()
IMAGE_BATCH_NUMBER=1
for image_id in "${IMAGES[@]}"; do
  [[ "$image_id" =~ ^sha256:[0-9a-f]{64}$ ]]
  IMAGE_BATCH+=("$image_id")
  if [ "${#IMAGE_BATCH[@]}" -eq 10 ]; then
    printf -v BATCH_LABEL '%02d' "$IMAGE_BATCH_NUMBER"
    backup_component "docker-images-batch-${BATCH_LABEL}" "docker-images/batch-${BATCH_LABEL}.tar" \
      "$SCRIPT_PATH" __source images "${IMAGE_BATCH[@]}"
    IMAGE_BATCH=()
    IMAGE_BATCH_NUMBER=$((IMAGE_BATCH_NUMBER + 1))
  fi
done
if [ "${#IMAGE_BATCH[@]}" -gt 0 ]; then
  printf -v BATCH_LABEL '%02d' "$IMAGE_BATCH_NUMBER"
  backup_component "docker-images-batch-${BATCH_LABEL}" "docker-images/batch-${BATCH_LABEL}.tar" \
    "$SCRIPT_PATH" __source images "${IMAGE_BATCH[@]}"
fi

backup_component root-filesystem system/root-filesystem.tar \
  "$SCRIPT_PATH" __source root-filesystem
backup_component post-health-state manifests/post-health-state.txt \
  "$SCRIPT_PATH" __source health-state
backup_component post-observation manifests/post-observation.txt \
  "$SCRIPT_PATH" __source observation

CURRENT_COMPONENT="snapshot-confirmation"
write_status running "$CURRENT_COMPONENT"
update_web_progress "$CURRENT_COMPONENT"
# Derive coverage independently from the successfully enumerated sources.
PLANNED_COMPONENTS=(
  pre-health-state pre-observation system-inventory docker-inventory journal-tail
)
# Planned database components are derived from the configuration, not from successes.
if [ "$BACKUP_HOST_POSTGRES" = "1" ]; then PLANNED_COMPONENTS+=(database-postgresql-host); fi
for pg_container in ${POSTGRES_CONTAINERS[@]+"${POSTGRES_CONTAINERS[@]}"}; do PLANNED_COMPONENTS+=("database-postgresql-${pg_container}"); done
if [ -n "$MYSQL_CONTAINER" ]; then PLANNED_COMPONENTS+=(database-mysql); fi
for volume in "${VOLUMES[@]}"; do PLANNED_COMPONENTS+=("docker-volume-${volume}"); done
for container_id in "${CONTAINERS[@]}"; do PLANNED_COMPONENTS+=("docker-container-${container_id}"); done
for ((batch=1; batch<=(${#IMAGES[@]} + 9)/10; batch++)); do
  printf -v BATCH_LABEL '%02d' "$batch"
  PLANNED_COMPONENTS+=("docker-images-batch-${BATCH_LABEL}")
done
PLANNED_COMPONENTS+=(root-filesystem post-health-state post-observation)
PLANNED_COMPONENTS_JSON="$(printf '%s\n' "${PLANNED_COMPONENTS[@]}" | jq -R . | jq -s .)"
EXPECTED_COMPONENTS_JSON="$(printf '%s\n' "${COMPLETED_COMPONENTS[@]}" | jq -R . | jq -s .)"
ACCEPTED_SNAPSHOT_IDS_JSON="$(printf '%s\n' "${ACCEPTED_SNAPSHOT_IDS[@]}" | jq -R . | jq -s .)"
"${RESTIC[@]}" snapshots --tag "invocation=${STATUS_RUN_ID}" --json \
  | jq -e --arg host "$SERVER_NAME" --arg run "run=${JOB_ID}" \
      --arg invocation "invocation=${STATUS_RUN_ID}" \
      --argjson expected "$EXPECTED_COMPONENTS_JSON" \
      --argjson planned "$PLANNED_COMPONENTS_JSON" \
      --argjson ids "$ACCEPTED_SNAPSHOT_IDS_JSON" \
      --argjson count "$SNAPSHOT_COUNT" '
    . as $snapshots |
    $count > 0 and
    ($planned | sort) == ($expected | sort) and
    ($expected | length) == $count and ($expected | unique | length) == $count and
    ($ids | length) == $count and ($ids | unique | length) == $count and
    all(range(0; $count); . as $i |
      ($snapshots | map(select(
        (.id | startswith($ids[$i])) and .hostname == $host and
        (.tags | index($run)) != null and
        (.tags | index($invocation)) != null and
        (.tags | index("component=" + $expected[$i])) != null
      )) | length) == 1
    )
  ' >/dev/null

write_status succeeded "$SNAPSHOT_COUNT"
collect_storage_observation
post_web_status succeeded verification completed "$(date +%s%3N)"
safe_log "succeeded run=${JOB_ID} snapshots=${SNAPSHOT_COUNT}"
