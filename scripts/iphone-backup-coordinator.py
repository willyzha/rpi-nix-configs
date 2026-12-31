import datetime
import hmac
import http.server
import json
import os
import re
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import zoneinfo


DEVICE_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")

DEFAULT_ENV_FILE = "/persist/secrets/iphone-backup.env"
DEFAULT_STATE_DIR = "/persist/var/cache/iphone-backup"
DEFAULT_LISTEN_PORT = 9197
DEFAULT_VIP_IP = "192.168.1.9"
DEFAULT_WOL_PROXY_URL = "http://127.0.0.1:9198"
DEFAULT_WORKER_URL = "http://192.168.1.10:9872"
DEFAULT_TIMEZONE = "America/Los_Angeles"

HARD_FAILURE_CODES = {
    "pairing_expired",
    "backup_failed",
    "export_failed",
    "restic_failed",
    "hard_timeout",
    "config_error",
    "worker_error",
    "unknown_device",
}


def log(msg: str) -> None:
    ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    print(f"[{ts}] {msg}", flush=True)


def validate_device_name(name: str) -> bool:
    if not name or ".." in name:
        return False
    return bool(DEVICE_NAME_RE.fullmatch(name))


def parse_devices_str(raw: str) -> dict[str, str]:
    devices: dict[str, str] = {}
    if not raw:
        return devices
    for item in raw.split(","):
        entry = item.strip().strip('"').strip("'")
        if not entry or "=" not in entry:
            continue
        name, ip = entry.split("=", 1)
        name = name.strip()
        ip = ip.strip()
        if not validate_device_name(name):
            log(f"WARN: ignoring invalid device name in DEVICES: {name!r}")
            continue
        if not ip:
            log(f"WARN: ignoring device {name!r} with empty IP")
            continue
        devices[name] = ip
    return devices


def parse_env_file(path: str) -> dict[str, str]:
    values: dict[str, str] = {}
    if not path or not os.path.exists(path):
        return values
    try:
        with open(path, "r", encoding="utf-8") as fh:
            for raw_line in fh:
                line = raw_line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                key, val = line.split("=", 1)
                key = key.strip()
                val = val.strip()
                if len(val) >= 2 and ((val[0] == '"' and val[-1] == '"') or (val[0] == "'" and val[-1] == "'")):
                    val = val[1:-1]
                values[key] = val
    except OSError as exc:
        log(f"WARN: failed reading env file {path}: {exc}")
    return values


def _int_setting(raw: str, default: int, minimum: int = 0) -> int:
    try:
        val = int(raw)
        return max(minimum, val)
    except (TypeError, ValueError):
        return default


def _float_setting(raw: str, default: float, minimum: float = 0.0) -> float:
    try:
        val = float(raw)
        return max(minimum, val)
    except (TypeError, ValueError):
        return default


class CoordinatorConfig:
    def __init__(self, env: dict[str, str]) -> None:
        self.env_file = env.get("ENV_FILE", "").strip() or DEFAULT_ENV_FILE
        self.state_dir = env.get("STATE_DIR", "").strip() or DEFAULT_STATE_DIR
        self.listen_port = _int_setting(env.get("LISTEN_PORT", str(DEFAULT_LISTEN_PORT)), DEFAULT_LISTEN_PORT, 1)
        self.vip_ip = env.get("VIP_IP", DEFAULT_VIP_IP).strip()
        self.wol_proxy_url = (env.get("WOL_PROXY_URL", "").strip() or DEFAULT_WOL_PROXY_URL).rstrip("/")
        self.worker_url = (env.get("WORKER_URL", "").strip() or DEFAULT_WORKER_URL).rstrip("/")
        self.worker_auth_token = env.get("WORKER_AUTH_TOKEN", "").strip()
        coord_tok = env.get("COORDINATOR_AUTH_TOKEN", "").strip()
        self.coordinator_auth_token = coord_tok if coord_tok else self.worker_auth_token
        self.discord_webhook_url = env.get("DISCORD_WEBHOOK_URL", "").strip()
        self.node_name = env.get("NODE_NAME", "").strip() or socket.gethostname()
        self.timezone = env.get("TIMEZONE", env.get("TZ", DEFAULT_TIMEZONE)).strip() or DEFAULT_TIMEZONE
        self.devices = parse_devices_str(env.get("DEVICES", ""))
        self.awake_window_start = env.get("AWAKE_WINDOW_START", "09:00").strip() or "09:00"
        self.awake_window_end = env.get("AWAKE_WINDOW_END", "22:30").strip() or "22:30"
        self.opportunistic_cooldown_hours = _float_setting(
            env.get("OPPORTUNISTIC_COOLDOWN_HOURS", "24"), 24.0, 0.1
        )
        self.overdue_wol_hours = _float_setting(
            env.get("OVERDUE_WOL_HOURS", "72"), 72.0, 0.1
        )
        self.passcode_wait_timeout_seconds = _int_setting(
            env.get("PASSCODE_WAIT_TIMEOUT_SECONDS", "300"), 300, 30
        )
        self.failure_backoff_hours = _float_setting(
            env.get("FAILURE_BACKOFF_HOURS", "3"), 3.0, 0.0
        )
        self.overdue_alert_days = _float_setting(
            env.get("OVERDUE_ALERT_DAYS", "7"), 7.0, 0.1
        )
        self.poll_interval_seconds = _int_setting(
            env.get("POLL_INTERVAL_SECONDS", "30"), 30, 5
        )
        self.presence_dwell_polls = _int_setting(
            env.get("PRESENCE_DWELL_POLLS", "2"), 2, 1
        )
        self.job_hard_timeout_seconds = _int_setting(
            env.get("JOB_HARD_TIMEOUT_SECONDS", "5400"), 5400, 60
        )


def load_config() -> CoordinatorConfig:
    env_file = os.environ.get("ENV_FILE", DEFAULT_ENV_FILE)
    merged = dict(os.environ)
    file_vals = parse_env_file(env_file)
    merged.update(file_vals)
    return CoordinatorConfig(merged)


def is_vip_master(vip_ip: str) -> bool:
    if not vip_ip:
        return True
    try:
        res = subprocess.run(
            ["ip", "-4", "-o", "addr", "show", "to", vip_ip],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    if res.returncode != 0 or not res.stdout:
        return False
    return bool(re.search(rf"\binet\s+{re.escape(vip_ip)}/", res.stdout))


def is_clock_synced() -> bool:
    try:
        res = subprocess.run(
            ["timedatectl", "show", "-p", "NTPSynchronized", "--value"],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
        if res.returncode == 0 and res.stdout.strip().lower() == "yes":
            return True
    except OSError:
        pass
    if os.path.exists("/.dockerenv") and time.time() > 1704067200:
        return True
    return False


def _parse_hhmm(raw: str, default: tuple[int, int]) -> tuple[int, int]:
    parts = raw.split(":", 1)
    if len(parts) != 2:
        return default
    try:
        hour = int(parts[0])
        minute = int(parts[1])
    except ValueError:
        return default
    if 0 <= hour <= 23 and 0 <= minute <= 59:
        return (hour, minute)
    return default


def get_zoneinfo(tz_name: str) -> datetime.tzinfo:
    try:
        return zoneinfo.ZoneInfo(tz_name)
    except Exception:
        return datetime.timezone(datetime.timedelta(hours=-8))


def is_in_awake_window(
    now_utc: datetime.datetime,
    tz_name: str,
    start_str: str,
    end_str: str,
) -> bool:
    tz = get_zoneinfo(tz_name)
    local_dt = now_utc.astimezone(tz)
    sh, sm = _parse_hhmm(start_str, (9, 0))
    eh, em = _parse_hhmm(end_str, (22, 30))
    cur_mins = local_dt.hour * 60 + local_dt.minute
    start_mins = sh * 60 + sm
    end_mins = eh * 60 + em
    if start_mins == end_mins:
        return True
    if start_mins < end_mins:
        return start_mins <= cur_mins < end_mins
    return cur_mins >= start_mins or cur_mins < end_mins


def parse_iso_utc(raw: str | None) -> datetime.datetime | None:
    if not raw or not isinstance(raw, str):
        return None
    text = raw.strip()
    if not text:
        return None
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        dt = datetime.datetime.fromisoformat(text)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    return dt.astimezone(datetime.timezone.utc)


def format_iso_utc(dt: datetime.datetime | None) -> str | None:
    if dt is None:
        return None
    return dt.astimezone(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _neigh_reachable(ip: str) -> bool:
    try:
        res = subprocess.run(
            ["ip", "-4", "neigh", "show", "dev", "eth0", "to", ip],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
    except OSError:
        return False
    if res.returncode != 0:
        return False
    for line in res.stdout.splitlines():
        tokens = line.split()
        if not tokens or tokens[0] != ip:
            continue
        if "lladdr" not in tokens:
            continue
        for state in ("REACHABLE", "DELAY", "STALE", "PERMANENT"):
            if state in tokens:
                return True
    return False


def _probe_tcp_62078(ip: str, timeout: float = 1.0) -> bool:
    try:
        with socket.create_connection((ip, 62078), timeout=timeout):
            return True
    except OSError:
        return False


def _probe_ping_eth0(ip: str) -> bool:
    try:
        res = subprocess.run(
            ["ping", "-c", "1", "-W", "1", "-I", "eth0", ip],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
        return res.returncode == 0
    except OSError:
        return False


def _avahi_ips() -> set[str]:
    ips: set[str] = set()
    for svc in ("_apple-mobdev2._tcp", "_remotepairing._tcp"):
        try:
            res = subprocess.run(
                ["avahi-browse", "-t", "-p", "-r", svc],
                capture_output=True,
                text=True,
                timeout=4,
                check=False,
            )
        except OSError:
            continue
        if res.returncode != 0:
            continue
        for line in res.stdout.splitlines():
            if not line.startswith("="):
                continue
            parts = line.split(";")
            if len(parts) >= 8 and parts[2] == "IPv4" and parts[7]:
                ips.add(parts[7].strip())
    return ips


def check_device_presence_l2(ip: str, avahi_cache: set[str] | None = None) -> bool:
    if _neigh_reachable(ip):
        return True
    if _probe_tcp_62078(ip, timeout=1.0):
        return True
    if _probe_ping_eth0(ip):
        return True
    if _neigh_reachable(ip):
        return True
    if avahi_cache is not None and ip in avahi_cache:
        return True
    return False


def http_json_request(
    url: str,
    method: str = "GET",
    headers: dict[str, str] | None = None,
    body: dict | None = None,
    timeout: float = 10.0,
) -> tuple[int, dict]:
    data_bytes = None
    req_headers = dict(headers or {})
    if body is not None:
        data_bytes = json.dumps(body).encode("utf-8")
        req_headers.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(url, data=data_bytes, headers=req_headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace").strip()
            parsed = json.loads(raw) if raw else {}
            return resp.status, parsed if isinstance(parsed, dict) else {}
    except urllib.error.HTTPError as exc:
        raw = exc.read().decode("utf-8", errors="replace").strip()
        try:
            parsed = json.loads(raw) if raw else {}
        except ValueError:
            parsed = {"error": raw}
        return exc.code, parsed if isinstance(parsed, dict) else {}
    except (urllib.error.URLError, OSError, TimeoutError, ValueError) as exc:
        return 0, {"error": str(exc)}


def http_health_ok(url: str, timeout: float = 5.0) -> bool:
    req = urllib.request.Request(url, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return 200 <= resp.status < 300
    except (urllib.error.HTTPError, urllib.error.URLError, OSError, TimeoutError):
        return False


def send_discord_alert(webhook_url: str, title: str, message: str) -> bool:
    if not webhook_url:
        return False
    payload = {
        "embeds": [
            {
                "title": title[:256],
                "description": message[:4000],
                "color": 15158332,
                "timestamp": format_iso_utc(datetime.datetime.now(datetime.timezone.utc)),
            }
        ]
    }
    data_bytes = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        webhook_url,
        data=data_bytes,
        headers={
            "Content-Type": "application/json",
            "User-Agent": "ios-backup-vault-coordinator/1.0",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=10.0) as resp:
            return 200 <= resp.status < 300
    except (urllib.error.HTTPError, urllib.error.URLError, OSError, TimeoutError) as exc:
        log(f"WARN: failed sending Discord webhook alert: {exc}")
        return False


def run_persist_save() -> None:
    try:
        res = subprocess.run(
            ["rpi-persist-save", "iphone-backup"],
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        if res.returncode != 0:
            log(f"WARN: rpi-persist-save exited {res.returncode}: {res.stderr.strip()}")
        else:
            log("Persisted backup state via rpi-persist-save iphone-backup")
    except OSError as exc:
        log(f"WARN: rpi-persist-save unavailable: {exc}")


class CoordinatorService:
    def __init__(
        self,
        config_loader=load_config,
        vip_checker=None,
        clock_checker=is_clock_synced,
        presence_checker=check_device_presence_l2,
        avahi_fetcher=_avahi_ips,
        http_client=http_json_request,
        health_client=http_health_ok,
        discord_sender=send_discord_alert,
        persist_saver=run_persist_save,
        now_fn=None,
        sleep_fn=time.sleep,
        monotonic_fn=time.monotonic,
    ) -> None:
        self._config_loader = config_loader
        self._vip_checker = vip_checker or is_vip_master
        self._clock_checker = clock_checker
        self._presence_checker = presence_checker
        self._avahi_fetcher = avahi_fetcher
        self._http_client = http_client
        self._health_client = health_client
        self._discord_sender = discord_sender
        self._persist_saver = persist_saver
        self._now_fn = now_fn or (lambda: datetime.datetime.now(datetime.timezone.utc))
        self._sleep_fn = sleep_fn
        self._monotonic_fn = monotonic_fn

        self._lock = threading.Lock()
        self._queue_cv = threading.Condition(self._lock)
        self._queue: list[tuple[str, bool]] = []
        self._active_device: str | None = None
        self._stop_event = threading.Event()

        self._presence_streaks: dict[str, int] = {}
        self._present_map: dict[str, bool] = {}
        self._state_data: dict[str, dict] = {}
        self._last_state_path: str | None = None
        self._load_state_from_disk()

    def _state_file_path(self, cfg: CoordinatorConfig) -> str:
        return os.path.join(cfg.state_dir, "state.json")

    def _load_state_from_disk(self) -> None:
        cfg = self._config_loader()
        path = self._state_file_path(cfg)
        self._last_state_path = path
        if not os.path.exists(path):
            return
        try:
            with open(path, "r", encoding="utf-8") as fh:
                raw = json.load(fh)
            if isinstance(raw, dict) and isinstance(raw.get("devices"), dict):
                self._state_data = raw["devices"]
        except (OSError, ValueError) as exc:
            log(f"WARN: could not load state file {path}: {exc}")

    def _save_state_to_disk(self, cfg: CoordinatorConfig) -> None:
        path = self._state_file_path(cfg)
        os.makedirs(cfg.state_dir, exist_ok=True)
        tmp_path = f"{path}.tmp.{os.getpid()}"
        payload = {
            "version": 1,
            "updated_at": format_iso_utc(self._now_fn()),
            "devices": self._state_data,
        }
        with open(tmp_path, "w", encoding="utf-8") as fh:
            json.dump(payload, fh, indent=2, sort_keys=True)
            fh.write("\n")
        os.replace(tmp_path, path)

    def _ensure_device_entry_locked(self, name: str, now: datetime.datetime) -> dict:
        entry = self._state_data.get(name)
        if not isinstance(entry, dict):
            entry = {}
            self._state_data[name] = entry
        if "first_seen_at" not in entry:
            entry["first_seen_at"] = format_iso_utc(now) if is_clock_synced_fast(now) else None
        entry.setdefault("last_success_at", None)
        entry.setdefault("last_attempt_at", None)
        entry.setdefault("last_error_code", None)
        entry.setdefault("last_error_message", None)
        entry.setdefault("consecutive_failures", 0)
        entry.setdefault("backoff_until", None)
        entry.setdefault("last_failure_alert_key", None)
        entry.setdefault("last_failure_alert_at", None)
        entry.setdefault("last_overdue_alert_at", None)
        return entry

    def get_status_snapshot(self) -> dict:
        cfg = self._config_loader()
        master = self._vip_checker(cfg.vip_ip)
        now = self._now_fn()
        clock_synced = self._clock_checker()
        with self._lock:
            if not master:
                # Reload disk state on backup nodes so cached info reflects latest save
                self._load_state_from_disk()
            devices_out: dict[str, dict] = {}
            overdue_devices: list[str] = []
            ok_count = 0
            error_count = 0
            latest_success_dt: datetime.datetime | None = None

            for name, ip in cfg.devices.items():
                entry = dict(self._state_data.get(name, {}))
                last_success_str = entry.get("last_success_at")
                last_success_dt = parse_iso_utc(last_success_str)
                if last_success_dt is not None:
                    if latest_success_dt is None or last_success_dt > latest_success_dt:
                        latest_success_dt = last_success_dt

                hours_since_success: float | None = None
                overdue = False
                if clock_synced and last_success_dt is not None:
                    hours_since_success = round(
                        max(0.0, (now - last_success_dt).total_seconds() / 3600.0), 2
                    )
                    if hours_since_success >= cfg.overdue_alert_days * 24.0:
                        overdue = True
                        overdue_devices.append(name)
                elif clock_synced and last_success_dt is None:
                    first_seen_dt = parse_iso_utc(entry.get("first_seen_at"))
                    if first_seen_dt is not None:
                        since_first_h = (now - first_seen_dt).total_seconds() / 3600.0
                        if since_first_h >= cfg.overdue_alert_days * 24.0:
                            overdue = True
                            overdue_devices.append(name)

                last_err = entry.get("last_error_code")
                backoff_dt = parse_iso_utc(entry.get("backoff_until"))
                in_backoff = backoff_dt is not None and now < backoff_dt

                if self._active_device == name:
                    dev_status = "running"
                elif last_err and last_err != "passcode_timeout":
                    dev_status = "error"
                    error_count += 1
                elif overdue:
                    dev_status = "overdue"
                elif in_backoff:
                    dev_status = "backoff"
                else:
                    dev_status = "ok"
                    ok_count += 1

                devices_out[name] = {
                    "ip": ip,
                    "present": bool(self._present_map.get(name, False)),
                    "status": dev_status,
                    "last_success_at": last_success_str,
                    "last_attempt_at": entry.get("last_attempt_at"),
                    "last_error_code": last_err,
                    "last_error_message": entry.get("last_error_message"),
                    "consecutive_failures": entry.get("consecutive_failures", 0),
                    "backoff_until": entry.get("backoff_until"),
                    "overdue": overdue,
                    "hours_since_success": hours_since_success,
                }

            queue_names = [item[0] for item in self._queue]
            total = len(cfg.devices)
            if self._active_device is not None:
                top_state = "running"
                summary = f"Backing up {self._active_device}"
            elif total == 0:
                top_state = "idle"
                summary = "No devices configured"
            elif error_count > 0:
                top_state = "error"
                summary = f"{error_count} error(s) ({ok_count}/{total} OK)"
            elif overdue_devices:
                top_state = "error"
                summary = f"{len(overdue_devices)} overdue ({ok_count}/{total} OK)"
            else:
                top_state = "idle"
                if latest_success_dt is not None and clock_synced:
                    ago_h = round(max(0.0, (now - latest_success_dt).total_seconds() / 3600.0), 1)
                    summary = f"{ok_count}/{total} OK ({ago_h}h ago)"
                else:
                    summary = f"{ok_count}/{total} OK"

            return {
                "role": "master" if master else "backup",
                "vip": cfg.vip_ip,
                "node": cfg.node_name,
                "state": top_state,
                "queue": queue_names,
                "active_device": self._active_device,
                "last_backup": format_iso_utc(latest_success_dt) or "never",
                "summary": summary,
                "overdue_devices": overdue_devices,
                "devices": devices_out,
            }

    def enqueue_devices(self, device_names: list[str], force: bool = False) -> list[str]:
        queued: list[str] = []
        with self._lock:
            existing_names = {item[0] for item in self._queue}
            for name in device_names:
                if name == self._active_device and not force:
                    continue
                if name in existing_names:
                    if force:
                        self._queue = [
                            (q_name, q_force or (q_name == name))
                            for q_name, q_force in self._queue
                        ]
                        queued.append(name)
                    continue
                self._queue.append((name, force))
                existing_names.add(name)
                queued.append(name)
            if queued:
                self._queue_cv.notify_all()
        return queued

    def poll_once(self) -> None:
        cfg = self._config_loader()
        if not self._vip_checker(cfg.vip_ip):
            with self._lock:
                self._presence_streaks.clear()
                self._present_map.clear()
            return

        if not cfg.devices:
            return

        now = self._now_fn()
        clock_synced = self._clock_checker()
        avahi_cache = self._avahi_fetcher()

        present_now: dict[str, bool] = {}
        for name, ip in cfg.devices.items():
            seen = self._presence_checker(ip, avahi_cache)
            with self._lock:
                if seen:
                    streak = self._presence_streaks.get(name, 0) + 1
                else:
                    streak = 0
                self._presence_streaks[name] = streak
                is_present = streak >= cfg.presence_dwell_polls
                self._present_map[name] = is_present
                present_now[name] = is_present
                if clock_synced:
                    entry = self._ensure_device_entry_locked(name, now)
                    if entry.get("first_seen_at") is None:
                        entry["first_seen_at"] = format_iso_utc(now)

        if not clock_synced:
            return

        # 7-day overdue alerting (independent of awake window or presence)
        self._check_overdue_alerts(cfg, now)

        if not is_in_awake_window(now, cfg.timezone, cfg.awake_window_start, cfg.awake_window_end):
            return

        wol_status, wol_body = self._http_client(
            f"{cfg.wol_proxy_url}/status?port=80",
            method="GET",
            timeout=5.0,
        )
        unraid_awake = wol_status == 200 and wol_body.get("online") is True and wol_body.get("tcp_open", True) is True

        to_queue: list[str] = []
        for name in cfg.devices:
            if not present_now.get(name, False):
                continue
            with self._lock:
                entry = self._ensure_device_entry_locked(name, now)
                backoff_dt = parse_iso_utc(entry.get("backoff_until"))
                if backoff_dt is not None and now < backoff_dt:
                    continue
                if name == self._active_device or any(q[0] == name for q in self._queue):
                    continue
                last_success_dt = parse_iso_utc(entry.get("last_success_at"))

            if last_success_dt is None:
                hours_since = float("inf")
            else:
                hours_since = max(0.0, (now - last_success_dt).total_seconds() / 3600.0)

            if unraid_awake and hours_since >= cfg.opportunistic_cooldown_hours:
                to_queue.append(name)
            elif not unraid_awake and hours_since >= cfg.overdue_wol_hours:
                to_queue.append(name)

        if to_queue:
            self.enqueue_devices(to_queue, force=False)

    def _check_overdue_alerts(self, cfg: CoordinatorConfig, now: datetime.datetime) -> None:
        threshold_hours = cfg.overdue_alert_days * 24.0
        for name in cfg.devices:
            should_alert = False
            hours_overdue = 0.0
            with self._lock:
                entry = self._ensure_device_entry_locked(name, now)
                last_success_dt = parse_iso_utc(entry.get("last_success_at"))
                ref_dt = last_success_dt or parse_iso_utc(entry.get("first_seen_at"))
                if ref_dt is not None:
                    hours_overdue = (now - ref_dt).total_seconds() / 3600.0
                    if hours_overdue >= threshold_hours:
                        last_alert_dt = parse_iso_utc(entry.get("last_overdue_alert_at"))
                        if last_alert_dt is None or (now - last_alert_dt).total_seconds() >= 86400:
                            should_alert = True
                            entry["last_overdue_alert_at"] = format_iso_utc(now)
                            self._save_state_to_disk(cfg)

            if should_alert:
                days = round(hours_overdue / 24.0, 1)
                self._discord_sender(
                    cfg.discord_webhook_url,
                    f"iOS Backup Vault Overdue: {name}",
                    f"Device `{name}` has not completed a successful encrypted backup in {days} days.",
                )

    def _ensure_worker_awake(self, cfg: CoordinatorConfig, allow_wake: bool = True, max_wait_s: int = 120) -> bool:
        if self._health_client(f"{cfg.worker_url}/health", timeout=3.0):
            return True

        wol_status, wol_body = self._http_client(
            f"{cfg.wol_proxy_url}/status?port=80",
            method="GET",
            timeout=5.0,
        )
        if wol_status != 200 or wol_body.get("online") is not True:
            if not allow_wake:
                return False
            wake_status, _ = self._http_client(
                f"{cfg.wol_proxy_url}/wake-async?service=iphone-backup",
                method="GET",
                timeout=5.0,
            )
            if wake_status not in (200, 202):
                log(f"WARN: wake-async returned {wake_status}")
                return False

        start = self._monotonic_fn()
        simulated_elapsed = 0.0
        while max(self._monotonic_fn() - start, simulated_elapsed) < max_wait_s and not self._stop_event.is_set():
            if self._health_client(f"{cfg.worker_url}/health", timeout=3.0):
                return True
            self._sleep_fn(3)
            simulated_elapsed += 3.0
        return False

    def process_next_job(self) -> bool:
        with self._lock:
            if not self._queue:
                return False
            device_name, force = self._queue.pop(0)
            self._active_device = device_name

        try:
            self._run_device_backup(device_name, force)
        finally:
            with self._lock:
                self._active_device = None
        return True

    def _run_device_backup(self, device_name: str, force: bool) -> None:
        cfg = self._config_loader()
        if not self._vip_checker(cfg.vip_ip):
            log(f"INFO: skipping job for {device_name}; no longer VIP master")
            return

        ip = cfg.devices.get(device_name)
        if not ip:
            log(f"WARN: device {device_name} no longer in DEVICES; skipping")
            return

        now = self._now_fn()
        if not force:
            if not is_in_awake_window(now, cfg.timezone, cfg.awake_window_start, cfg.awake_window_end):
                log(f"INFO: skipping non-forced backup for {device_name} outside awake window")
                return
            with self._lock:
                entry = self._ensure_device_entry_locked(device_name, now)
                backoff_dt = parse_iso_utc(entry.get("backoff_until"))
                if backoff_dt is not None and now < backoff_dt:
                    log(f"INFO: skipping non-forced backup for {device_name}; in backoff until {entry.get('backoff_until')}")
                    return
                last_success_dt = parse_iso_utc(entry.get("last_success_at"))
            hours_since = float("inf") if last_success_dt is None else max(0.0, (now - last_success_dt).total_seconds() / 3600.0)
            wol_status, wol_body = self._http_client(
                f"{cfg.wol_proxy_url}/status?port=80",
                method="GET",
                timeout=5.0,
            )
            unraid_awake = wol_status == 200 and wol_body.get("online") is True and wol_body.get("tcp_open", True) is True
            if unraid_awake and hours_since < cfg.opportunistic_cooldown_hours:
                log(f"INFO: skipping non-forced backup for {device_name}; within opportunistic cooldown ({hours_since:.1f}h)")
                return
            if not unraid_awake and hours_since < cfg.overdue_wol_hours:
                log(f"INFO: skipping non-forced backup for {device_name}; Unraid asleep and not overdue ({hours_since:.1f}h)")
                return

        with self._lock:
            entry = self._ensure_device_entry_locked(device_name, now)
            entry["last_attempt_at"] = format_iso_utc(now)
            self._save_state_to_disk(cfg)

        if not cfg.worker_auth_token or cfg.worker_auth_token == "changeme":
            self._record_failure(
                cfg,
                device_name,
                "config_error",
                "WORKER_AUTH_TOKEN is missing or set to placeholder 'changeme'",
            )
            return

        if not self._ensure_worker_awake(cfg, allow_wake=True):
            self._record_failure(
                cfg,
                device_name,
                "worker_error",
                "Unraid iOS Backup Vault worker did not become healthy after wake",
            )
            return

        headers = {"Authorization": f"Bearer {cfg.worker_auth_token}"}
        req_body = {
            "device": device_name,
            "ip": ip,
            "passcode_wait_timeout": cfg.passcode_wait_timeout_seconds,
        }

        status_code, resp = self._http_client(
            f"{cfg.worker_url}/backup",
            method="POST",
            headers=headers,
            body=req_body,
            timeout=15.0,
        )

        if status_code == 409:
            log(f"INFO: worker busy when requesting {device_name}; waiting briefly")
            self._sleep_fn(10)
            status_code, resp = self._http_client(
                f"{cfg.worker_url}/backup",
                method="POST",
                headers=headers,
                body=req_body,
                timeout=15.0,
            )

        if status_code != 202:
            if status_code == 0:
                err_code = "worker_error"
                err_msg = resp.get("error") or "Worker connection error"
            else:
                err_code = resp.get("error", "worker_error")
                if status_code == 404:
                    err_code = "unknown_device"
                err_msg = resp.get("message") or f"POST /backup returned HTTP {status_code}"
            self._record_failure(cfg, device_name, err_code, err_msg)
            return

        job_id = resp.get("job_id")
        log(f"Started backup job {job_id} for {device_name} (force={force})")

        poll_start = self._monotonic_fn()
        poll_elapsed = 0.0
        max_poll_s = cfg.job_hard_timeout_seconds + 120
        while max(self._monotonic_fn() - poll_start, poll_elapsed) < max_poll_s and not self._stop_event.is_set():
            self._sleep_fn(5)
            poll_elapsed += 5.0
            st_code, st_body = self._http_client(
                f"{cfg.worker_url}/status",
                method="GET",
                headers=headers,
                timeout=10.0,
            )
            if st_code != 200:
                continue
            last_job = st_body.get("last_job")
            is_idle_matching_job = st_body.get("state") == "idle" and isinstance(last_job, dict) and (not job_id or last_job.get("job_id") == job_id)
            if is_idle_matching_job:
                job_status = last_job.get("status")
                if job_status == "succeeded":
                    self._record_success(cfg, device_name)
                else:
                    err_code = last_job.get("error_code") or "backup_failed"
                    err_msg = last_job.get("error_message") or f"Backup ended with status {job_status}"
                    self._record_failure(cfg, device_name, err_code, err_msg)
                return

        self._record_failure(
            cfg,
            device_name,
            "hard_timeout",
            f"Coordinator timed out waiting for worker job {job_id}",
        )

    def _record_success(self, cfg: CoordinatorConfig, device_name: str) -> None:
        now = self._now_fn()
        with self._lock:
            entry = self._ensure_device_entry_locked(device_name, now)
            entry["last_success_at"] = format_iso_utc(now)
            entry["last_error_code"] = None
            entry["last_error_message"] = None
            entry["consecutive_failures"] = 0
            entry["backoff_until"] = None
            entry["last_failure_alert_key"] = None
            entry["last_failure_alert_at"] = None
            self._save_state_to_disk(cfg)
        log(f"Backup succeeded for {device_name}")
        self._persist_saver()

    def _record_failure(
        self,
        cfg: CoordinatorConfig,
        device_name: str,
        error_code: str,
        error_message: str,
    ) -> None:
        now = self._now_fn()
        backoff_dt = now + datetime.timedelta(hours=cfg.failure_backoff_hours)
        should_alert = False

        with self._lock:
            entry = self._ensure_device_entry_locked(device_name, now)
            entry["last_error_code"] = error_code
            entry["last_error_message"] = error_message
            entry["backoff_until"] = format_iso_utc(backoff_dt)

            if error_code not in ("passcode_timeout", "cancelled"):
                entry["consecutive_failures"] = int(entry.get("consecutive_failures", 0)) + 1

            is_hard = error_code in HARD_FAILURE_CODES or (
                error_code not in ("passcode_timeout", "device_unreachable", "cancelled")
            )
            if is_hard:
                alert_key = f"{device_name}:{error_code}"
                last_alert_key = entry.get("last_failure_alert_key")
                last_alert_dt = parse_iso_utc(entry.get("last_failure_alert_at"))
                alert_stale = last_alert_key != alert_key or last_alert_dt is None or (now - last_alert_dt).total_seconds() >= 86400
                if alert_stale:
                    should_alert = True
                    entry["last_failure_alert_key"] = alert_key
                    entry["last_failure_alert_at"] = format_iso_utc(now)

            self._save_state_to_disk(cfg)

        log(f"Backup ended for {device_name}: error_code={error_code} msg={error_message}")

        if should_alert:
            hint = ""
            if error_code == "pairing_expired":
                hint = "\nAction required: Re-pair the device over USB on Unraid (`iphone-backup pair --name " + device_name + "`)."
            self._discord_sender(
                cfg.discord_webhook_url,
                f"iOS Backup Vault Failed: {device_name} ({error_code})",
                f"Device: `{device_name}`\nError: `{error_code}`\nDetails: {error_message}{hint}",
            )

    def poll_loop(self) -> None:
        while not self._stop_event.is_set():
            cfg = self._config_loader()
            try:
                self.poll_once()
            except Exception as exc:
                log(f"ERROR in poll_loop: {exc}")
            self._stop_event.wait(cfg.poll_interval_seconds)

    def worker_loop(self) -> None:
        while not self._stop_event.is_set():
            with self._lock:
                while not self._queue and not self._stop_event.is_set():
                    self._queue_cv.wait(timeout=2.0)
                if self._stop_event.is_set():
                    return
            try:
                self.process_next_job()
            except Exception as exc:
                log(f"ERROR in worker_loop: {exc}")

    def stop(self) -> None:
        self._stop_event.set()
        with self._lock:
            self._queue_cv.notify_all()


def is_clock_synced_fast(now: datetime.datetime) -> bool:
    return now.timestamp() > 1704067200


def make_handler(service: CoordinatorService, config_loader=load_config, vip_checker=is_vip_master):
    class CoordinatorHandler(http.server.BaseHTTPRequestHandler):
        def _send_bytes(
            self,
            code: int,
            content_type: str,
            body: bytes,
            send_body: bool = True,
        ) -> None:
            try:
                self.send_response(code)
                self.send_header("Content-Type", content_type)
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                if send_body:
                    self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def _send_json(self, code: int, payload: dict, send_body: bool = True) -> None:
            body = (json.dumps(payload) + "\n").encode("utf-8")
            self._send_bytes(code, "application/json", body, send_body=send_body)

        def do_GET(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            path = parsed.path.rstrip("/")
            if path in ("", "/health"):
                self._send_bytes(200, "text/plain", b"ok\n", send_body=True)
                return
            if path == "/status":
                snapshot = service.get_status_snapshot()
                self._send_json(200, snapshot, send_body=True)
                return
            self._send_json(404, {"error": "not_found"}, send_body=True)

        def do_HEAD(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            path = parsed.path.rstrip("/")
            if path in ("", "/health"):
                self._send_bytes(200, "text/plain", b"ok\n", send_body=False)
                return
            if path == "/status":
                snapshot = service.get_status_snapshot()
                self._send_json(200, snapshot, send_body=False)
                return
            self._send_json(404, {"error": "not_found"}, send_body=False)

        def do_POST(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            path = parsed.path.rstrip("/")
            if path != "/trigger":
                self._send_json(404, {"error": "not_found"})
                return

            cfg = config_loader()
            token = cfg.coordinator_auth_token
            if not token or token == "changeme":
                self._send_json(503, {"error": "coordinator_auth_unconfigured"})
                return

            auth_header = self.headers.get("Authorization", "")
            prefix = "Bearer "
            if not auth_header.startswith(prefix):
                self._send_json(401, {"error": "unauthorized"})
                return
            supplied = auth_header[len(prefix):].strip()
            if not hmac.compare_digest(supplied, token):
                self._send_json(401, {"error": "unauthorized"})
                return

            if not vip_checker(cfg.vip_ip):
                self._send_json(409, {"error": "not_vip_master", "role": "backup"})
                return

            qs = urllib.parse.parse_qs(parsed.query)
            device_param = qs.get("device", [""])[0].strip()
            force_raw = qs.get("force", ["false"])[0].strip().lower()
            force = force_raw in ("true", "1", "yes")

            if device_param:
                if not validate_device_name(device_param):
                    self._send_json(400, {"error": "invalid_device", "device": device_param})
                    return
                if device_param not in cfg.devices:
                    self._send_json(404, {"error": "unknown_device", "device": device_param})
                    return
                targets = [device_param]
            else:
                targets = list(cfg.devices.keys())
                if not targets:
                    self._send_json(404, {"error": "no_devices_configured"})
                    return

            queued = service.enqueue_devices(targets, force=force)
            self._send_json(
                202,
                {
                    "status": "queued",
                    "queued": queued,
                    "force": force,
                },
            )

        def log_message(self, format: str, *args) -> None:
            pass

    return CoordinatorHandler


def main() -> int:
    cfg = load_config()
    service = CoordinatorService()
    handler_cls = make_handler(service)
    server = http.server.ThreadingHTTPServer(("0.0.0.0", cfg.listen_port), handler_cls)

    def _handle_signal(signum: int, _frame) -> None:
        log(f"Received signal {signum}; shutting down")
        service.stop()
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGINT, _handle_signal)
    signal.signal(signal.SIGTERM, _handle_signal)

    threading.Thread(target=service.poll_loop, daemon=True).start()
    threading.Thread(target=service.worker_loop, daemon=True).start()

    log(f"iOS Backup Vault coordinator listening on 0.0.0.0:{cfg.listen_port} (vip={cfg.vip_ip}, node={cfg.node_name})")
    try:
        server.serve_forever()
    finally:
        service.stop()
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
