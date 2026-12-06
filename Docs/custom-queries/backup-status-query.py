#!/usr/bin/env python3
"""Read one backup invocation and emit only allowlisted progress summaries."""
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess

# Deployment-specific values come from the environment; defaults are generic.
UNIT = os.environ.get("BACKUP_UNIT", "rcss-vps-gd-backup.service")
SCRIPT = Path(os.environ.get("BACKUP_INSTALL_ROOT", "/opt/vps-backup")) / "run-backup.sh"
STATUS = Path(os.environ.get("BACKUP_STATUS_FILE", "/run/rcss-vps-gd/last-status"))
# SHA-256 of the verified run-backup.sh. Unset => the fingerprint check fails conservatively.
BASELINE_HASH = os.environ.get("BACKUP_BASELINE_SHA256", "").strip().lower()
BASELINE_COMPONENT_COUNT = 64  # Historical reference, never an acceptance rule.
EVENT_LIMIT = 2000
DISCOVERY_LIMIT = 16
TZ = None  # Host local time zone.
ID_RE = re.compile(r"[0-9a-f]{32}")
BEGIN_RE = r"\[rcss-vps-gd\] begin run=([A-Za-z0-9._-]+)"
PROPERTIES = (
    "LoadState", "ActiveState", "SubState", "Result", "ExecMainCode", "ExecMainStatus",
    "ExecMainStartTimestampMonotonic", "ExecMainExitTimestampMonotonic", "InvocationID",
)
PATTERNS = (
    ("begin", re.compile(BEGIN_RE)),
    ("start", re.compile(r"\[rcss-vps-gd\] start component=([A-Za-z0-9._-]+)")),
    ("done", re.compile(r"\[rcss-vps-gd\] done component=([A-Za-z0-9._-]+)")),
    ("failed", re.compile(r"\[rcss-vps-gd\] failed component=([A-Za-z0-9._-]+)")),
    ("retry", re.compile(r"\[rcss-vps-gd\] retry component=([A-Za-z0-9._-]+) next_attempt=(\d+/\d+) delay_seconds=(\d+) reason=transient_repository_write")),
    ("succeeded", re.compile(r"\[rcss-vps-gd\] succeeded run=([A-Za-z0-9._-]+) snapshots=(\d+)")),
)
STATE_NAMES = {
    "active": "啟動中", "activating": "單次工作執行中", "inactive": "目前未執行",
    "failed": "失敗", "deactivating": "結束中", "reloading": "重新載入中",
    "dead": "已結束", "start": "啟動或執行中", "running": "執行中",
    "exited": "主程序已結束", "success": "正常結束", "exit-code": "非零結束碼",
}


def command(args, timeout=30):
    result = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
    if result.returncode:
        raise RuntimeError("查詢指令未正常結束")
    return result.stdout


def properties():
    raw = command(["systemctl", "show", UNIT, "--no-pager", "--property=" + ",".join(PROPERTIES)], 15)
    result = {}
    for line in raw.splitlines():
        key, sep, value = line.partition("=")
        if sep and key in PROPERTIES:
            result[key] = value
    if result.get("LoadState") != "loaded":
        raise RuntimeError("服務設定未載入")
    return result


def journal(limit, invocation=None, discovery=False):
    args = ["journalctl", "-u", UNIT, "--since", "7 days ago", "--no-pager", "-o", "json",
            "--output-fields=MESSAGE,_SYSTEMD_INVOCATION_ID,_BOOT_ID,__REALTIME_TIMESTAMP,__MONOTONIC_TIMESTAMP",
            "-n", str(limit + 1)]
    if invocation:
        args.append("_SYSTEMD_INVOCATION_ID=" + invocation)
    if discovery:
        args.append("--grep=^" + BEGIN_RE + "$")
    lines = command(args).splitlines()
    exceeded = len(lines) > limit
    events = []
    malformed = False
    for line in lines:
        try:
            row = json.loads(line)
            message = row.get("MESSAGE")
            identity = row.get("_SYSTEMD_INVOCATION_ID", "")
            boot = row.get("_BOOT_ID", "")
            if not isinstance(message, str) or not isinstance(identity, str) or not ID_RE.fullmatch(identity):
                continue
            if invocation and identity != invocation:
                continue
            for kind, pattern in PATTERNS:
                match = pattern.fullmatch(message)
                if match:
                    events.append({"kind": kind, "args": match.groups(), "invocation": identity,
                                   "boot": boot, "epoch": int(row["__REALTIME_TIMESTAMP"]) / 1_000_000,
                                   "monotonic": int(row["__MONOTONIC_TIMESTAMP"])})
                    break
        except (ValueError, TypeError, KeyError):
            malformed = True
    return events, exceeded, malformed


def status_record():
    if not STATUS.is_file() or STATUS.stat().st_size > 1024:
        return None
    values = STATUS.read_text().strip().split("\t")
    if len(values) != 3 or values[0] not in {"running", "failed", "succeeded"}:
        return None
    if not re.fullmatch(r"[A-Za-z0-9._-]{1,200}", values[1]):
        return None
    try:
        timestamp = dt.datetime.strptime(values[2], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc).timestamp()
    except ValueError:
        return None
    return {"state": values[0], "value": values[1], "epoch": timestamp}


def local_time(epoch):
    return dt.datetime.fromtimestamp(epoch, TZ).astimezone().isoformat(timespec="seconds")


def integer(value):
    return int(value) if isinstance(value, str) and value.isdigit() else -1


def main():
    before = properties()
    invocation = before.get("InvocationID", "")
    exceeded = malformed = False
    if invocation and not ID_RE.fullmatch(invocation):
        raise RuntimeError("服務執行識別碼格式不符")
    if not invocation:
        if before.get("ActiveState") not in {"inactive", "failed"}:
            raise RuntimeError("工作仍啟動但缺少執行識別碼")
        discovered, exceeded, malformed = journal(DISCOVERY_LIMIT, discovery=True)
        if not discovered:
            raise RuntimeError("受限日誌內沒有批次開始紀錄")
        invocation = max(discovered, key=lambda event: event["epoch"])["invocation"]

    events, target_exceeded, target_malformed = journal(EVENT_LIMIT, invocation=invocation)
    exceeded = exceeded or target_exceeded
    malformed = malformed or target_malformed
    begins = [event for event in events if event["kind"] == "begin"]
    successes = [event for event in events if event["kind"] == "succeeded"]
    done = [event["args"][0] for event in events if event["kind"] == "done"]
    retries = [event for event in events if event["kind"] == "retry"]
    failures = [event for event in events if event["kind"] == "failed"]
    status = status_record()
    after = properties()
    current_boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip().replace("-", "")
    digest = hashlib.sha256(SCRIPT.read_bytes()).hexdigest()
    source_matches = bool(BASELINE_HASH) and digest == BASELINE_HASH
    start_mono = integer(after.get("ExecMainStartTimestampMonotonic"))
    exit_mono = integer(after.get("ExecMainExitTimestampMonotonic"))
    same_service_execution = (
        before.get("ExecMainStartTimestampMonotonic") == after.get("ExecMainStartTimestampMonotonic")
        and after.get("InvocationID", "") in {"", invocation}
        and start_mono > 0
    )
    begin = begins[0] if len(begins) == 1 else None
    success = successes[0] if len(successes) == 1 else None
    selected_matches_service = bool(begin and same_service_execution and begin["boot"] == current_boot
                                    and begin["monotonic"] >= start_mono)
    declared_count = int(success["args"][1]) if success else None
    completed_sequence_valid = bool(
        begin and success and success["epoch"] >= begin["epoch"]
        and success["args"][0] == begin["args"][0]
        and declared_count > 0 and len(done) == len(set(done)) == declared_count
        and not failures
        and all(begin["epoch"] <= event["epoch"] <= success["epoch"]
                for event in events if event["kind"] in {"start", "done", "retry"})
    )
    # State timestamps have second precision; allow one second at the boundaries.
    status_fresh = bool(begin and status and status["epoch"] + 1 >= begin["epoch"]
                        and status["epoch"] <= (success["epoch"] + 1 if success else dt.datetime.now().timestamp() + 1))
    final_status_matches = bool(status_fresh and success and status["state"] == "succeeded"
                               and status["value"].isdigit() and int(status["value"]) == declared_count)
    service_finished = (
        after.get("ActiveState") == "inactive" and after.get("SubState") == "dead"
        and after.get("Result") == "success" and after.get("ExecMainStatus") == "0"
        and after.get("ExecMainCode") == "1" and exit_mono >= start_mono > 0
        and bool(success and success["monotonic"] <= exit_mono)
    )
    verified = bool(service_finished and selected_matches_service and completed_sequence_valid
                    and final_status_matches and not exceeded and not malformed and source_matches)
    if verified:
        conclusion = "整輪備份已正常結束，且本輪核驗紀錄一致"
    elif after.get("ActiveState") in {"active", "activating", "deactivating", "reloading"}:
        conclusion = "工作仍在執行或結束中，尚不能判定整輪成功"
    elif after.get("ActiveState") == "failed":
        conclusion = "服務仍為失敗狀態，不能判定整輪成功"
    else:
        conclusion = "證據不足或紀錄不一致，不能判定整輪成功"
    latest = [event for event in events if event["kind"] in {"start", "done", "failed", "retry"}]
    latest = max(latest, key=lambda event: event["epoch"]) if latest else None
    labels = {"start": "開始", "done": "完成", "failed": "失敗", "retry": "準備重試"}
    summary = {
        "判定": conclusion,
        "選定服務執行識別碼": invocation,
        "服務狀態": {"主要狀態": STATE_NAMES.get(after.get("ActiveState"), "未識別狀態"),
                     "細部狀態": STATE_NAMES.get(after.get("SubState"), "未識別狀態"),
                     "結果": ("尚未形成最終結果" if after.get("ActiveState") in
                              {"active", "activating", "deactivating", "reloading"}
                              else STATE_NAMES.get(after.get("Result"), "其他結果")),
                     "主程序結束碼": integer(after.get("ExecMainStatus"))},
        "本輪摘要": {"開始時間": local_time(begin["epoch"]) if begin else None,
                     "完成時間": local_time(success["epoch"]) if success else None,
                     "已記錄完成項目數": len(done), "重試次數": len(retries),
                     "最終宣告完成數": declared_count,
                     "最新項目": {"狀態": labels[latest["kind"]], "項目": latest["args"][0],
                                 "時間": local_time(latest["epoch"])} if latest else None},
        "證據檢查": {"開始紀錄唯一": begin is not None, "選定輪次符合服務執行": selected_matches_service,
                     "日誌未超過讀取上限": not exceeded, "日誌格式未損壞": not malformed,
                     "完成進度與本輪總數一致": completed_sequence_valid,
                     "狀態檔屬於選定時間範圍": status_fresh,
                     "最終狀態與本輪完成數一致": final_status_matches},
        "部署參考基準": {"日期": "2026-10-22", "曾盤點項目數，非固定門檻": BASELINE_COMPONENT_COUNT,
                         "正式腳本符合本次部署指紋": source_matches,
                         "正式腳本權限": oct(SCRIPT.stat().st_mode & 0o777)},
        "限制": "核對保存與程序紀錄，未執行還原或全資料讀回驗證；不可作為下單依據",
    }
    print(json.dumps(summary, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, TypeError, KeyError, RuntimeError, subprocess.SubprocessError):
        # Never print raw stderr, journal messages, command environments or tracebacks.
        print(json.dumps({"判定": "查詢未完成，不能宣告備份成功",
                          "處理方式": "檢查連線、服務權限、讀取上限及是否存在本輪開始紀錄；未輸出原始錯誤內容"},
                         ensure_ascii=False))
        raise SystemExit(2)
