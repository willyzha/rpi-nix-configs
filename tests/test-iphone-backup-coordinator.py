import datetime
import http.server
import importlib.util
import json
import os
import pathlib
import socket
import subprocess
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from unittest import mock


SCRIPT_PATH = (
    pathlib.Path(__file__).resolve().parent.parent
    / "scripts"
    / "iphone-backup-coordinator.py"
)


def load_coordinator_module():
    spec = importlib.util.spec_from_file_location(
        "iphone_backup_coordinator", str(SCRIPT_PATH)
    )
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


coord = load_coordinator_module()


def make_config(state_dir: str, **overrides) -> object:
    env = {
        "ENV_FILE": os.path.join(state_dir, "iphone-backup.env"),
        "STATE_DIR": state_dir,
        "LISTEN_PORT": "9197",
        "VIP_IP": "192.168.1.9",
        "WOL_PROXY_URL": "http://127.0.0.1:9198",
        "WORKER_URL": "http://192.168.1.10:9872",
        "WORKER_AUTH_TOKEN": "super-secret-worker-token",
        "COORDINATOR_AUTH_TOKEN": "super-secret-coord-token",
        "DISCORD_WEBHOOK_URL": "https://discord.example/webhook",
        "NODE_NAME": "kir-pi-primary",
        "TIMEZONE": "America/Los_Angeles",
        "DEVICES": "willy-iphone=192.168.1.50",
        "AWAKE_WINDOW_START": "09:00",
        "AWAKE_WINDOW_END": "22:30",
        "OPPORTUNISTIC_COOLDOWN_HOURS": "24",
        "OVERDUE_WOL_HOURS": "72",
        "PASSCODE_WAIT_TIMEOUT_SECONDS": "300",
        "FAILURE_BACKOFF_HOURS": "3",
        "OVERDUE_ALERT_DAYS": "7",
        "POLL_INTERVAL_SECONDS": "30",
        "PRESENCE_DWELL_POLLS": "2",
        "JOB_HARD_TIMEOUT_SECONDS": "5400",
    }
    env.update(overrides)
    return coord.CoordinatorConfig(env)


def http_call(
    base_url: str,
    path: str,
    method: str = "GET",
    headers: dict[str, str] | None = None,
) -> tuple[int, str]:
    req = urllib.request.Request(
        f"{base_url}{path}",
        headers=headers or {},
        method=method,
    )
    try:
        with urllib.request.urlopen(req, timeout=5.0) as resp:
            return resp.status, resp.read().decode("utf-8")
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read().decode("utf-8")


class TestVipAndValidation(unittest.TestCase):
    def test_is_vip_master_active_vs_backup(self) -> None:
        cp_vip = subprocess.CompletedProcess(
            args=[],
            returncode=0,
            stdout="2: eth0    inet 192.168.1.9/24 brd 192.168.1.255 scope global secondary eth0\n",
            stderr="",
        )
        with mock.patch.object(coord.subprocess, "run", return_value=cp_vip) as m_run:
            self.assertTrue(coord.is_vip_master("192.168.1.9"))
            m_run.assert_called_once_with(
                ["ip", "-4", "-o", "addr", "show", "to", "192.168.1.9"],
                capture_output=True,
                text=True,
                timeout=3,
                check=False,
            )

        cp_prefix_collision = subprocess.CompletedProcess(
            args=[],
            returncode=0,
            stdout="2: eth0    inet 192.168.1.90/24 brd 192.168.1.255 scope global eth0\n",
            stderr="",
        )
        with mock.patch.object(coord.subprocess, "run", return_value=cp_prefix_collision):
            self.assertFalse(coord.is_vip_master("192.168.1.9"))

        cp_empty = subprocess.CompletedProcess(args=[], returncode=0, stdout="", stderr="")
        with mock.patch.object(coord.subprocess, "run", return_value=cp_empty):
            self.assertFalse(coord.is_vip_master("192.168.1.9"))

        cp_err = subprocess.CompletedProcess(args=[], returncode=1, stdout="", stderr="err")
        with mock.patch.object(coord.subprocess, "run", return_value=cp_err):
            self.assertFalse(coord.is_vip_master("192.168.1.9"))

        with mock.patch.object(
            coord.subprocess,
            "run",
            side_effect=subprocess.TimeoutExpired(cmd="ip", timeout=3),
        ):
            self.assertFalse(coord.is_vip_master("192.168.1.9"))

        self.assertTrue(coord.is_vip_master(""))

    def test_validate_device_name(self) -> None:
        cases = [
            ("willy-iphone", True),
            ("ipad_pro.1", True),
            ("A" * 64, True),
            ("A" * 65, False),
            ("..", False),
            (".", False),
            (".hidden", False),
            ("../etc/passwd", False),
            ("foo/bar", False),
            ("foo..bar", False),
            ("bad name", False),
            ("", False),
        ]
        for name, expected in cases:
            with self.subTest(name=name):
                self.assertEqual(coord.validate_device_name(name), expected)

    def test_parse_devices_str_filters_invalid(self) -> None:
        parsed = coord.parse_devices_str(
            "willy-iphone=192.168.1.50, ../evil=192.168.1.99, .=1.2.3.4, empty=, ipad=192.168.1.51"
        )
        self.assertEqual(
            parsed,
            {
                "willy-iphone": "192.168.1.50",
                "ipad": "192.168.1.51",
            },
        )


class TestHttpEndpoints(unittest.TestCase):
    def setUp(self) -> None:
        self.tmpdir = tempfile.TemporaryDirectory()
        self.cfg = make_config(self.tmpdir.name)
        self.is_master = True
        self.http_client = mock.MagicMock(return_value=(500, {}))
        self.health_client = mock.MagicMock(return_value=False)
        self.discord_sender = mock.MagicMock(return_value=True)
        self.persist_saver = mock.MagicMock()
        self.now = datetime.datetime(2026, 12, 29, 18, 0, 0, tzinfo=datetime.timezone.utc)

        self.service = coord.CoordinatorService(
            config_loader=lambda: self.cfg,
            vip_checker=lambda _vip: self.is_master,
            clock_checker=lambda: True,
            presence_checker=lambda _ip, _avahi=None: False,
            avahi_fetcher=set,
            http_client=self.http_client,
            health_client=self.health_client,
            discord_sender=self.discord_sender,
            persist_saver=self.persist_saver,
            now_fn=lambda: self.now,
            sleep_fn=lambda _s: None,
        )
        handler_cls = coord.make_handler(
            self.service,
            config_loader=lambda: self.cfg,
            vip_checker=lambda _vip: self.is_master,
        )
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler_cls)
        self.port = self.server.server_address[1]
        self.base_url = f"http://127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self) -> None:
        self.service.stop()
        self.server.shutdown()
        self.server.server_close()
        self.tmpdir.cleanup()

    def test_health_master_and_backup(self) -> None:
        for master in (True, False):
            self.is_master = master
            code, body = http_call(self.base_url, "/health")
            self.assertEqual(code, 200)
            self.assertEqual(body, "ok\n")

    def test_status_is_passive_on_master_and_backup(self) -> None:
        for master, expected_role in ((True, "master"), (False, "backup")):
            self.is_master = master
            code, raw = http_call(self.base_url, "/status")
            self.assertEqual(code, 200)
            payload = json.loads(raw)
            self.assertEqual(payload["role"], expected_role)
            self.assertIn("willy-iphone", payload["devices"])
        self.http_client.assert_not_called()
        self.health_client.assert_not_called()

    def test_trigger_auth_fail_closed(self) -> None:
        for bad_tok in ("", "changeme"):
            self.cfg = make_config(
                self.tmpdir.name,
                COORDINATOR_AUTH_TOKEN=bad_tok,
                WORKER_AUTH_TOKEN=bad_tok,
            )
            code, raw = http_call(
                self.base_url,
                "/trigger?device=willy-iphone",
                method="POST",
                headers={"Authorization": f"Bearer {bad_tok or 'anything'}"},
            )
            self.assertEqual(code, 503)
            self.assertEqual(json.loads(raw)["error"], "coordinator_auth_unconfigured")

    def test_trigger_invalid_token_returns_401(self) -> None:
        code, _ = http_call(self.base_url, "/trigger?device=willy-iphone", method="POST")
        self.assertEqual(code, 401)

        code, _ = http_call(
            self.base_url,
            "/trigger?device=willy-iphone",
            method="POST",
            headers={"Authorization": "Bearer wrong-token"},
        )
        self.assertEqual(code, 401)

    def test_trigger_backup_node_returns_409(self) -> None:
        self.is_master = False
        code, raw = http_call(
            self.base_url,
            "/trigger?device=willy-iphone",
            method="POST",
            headers={"Authorization": "Bearer super-secret-coord-token"},
        )
        self.assertEqual(code, 409)
        self.assertEqual(json.loads(raw)["error"], "not_vip_master")

    def test_trigger_device_validation_and_unknown(self) -> None:
        headers = {"Authorization": "Bearer super-secret-coord-token"}
        for bad_dev in ("..", ".", "foo/bar"):
            code, raw = http_call(
                self.base_url,
                f"/trigger?device={bad_dev}",
                method="POST",
                headers=headers,
            )
            self.assertEqual(code, 400)
            self.assertEqual(json.loads(raw)["error"], "invalid_device")

        code, raw = http_call(
            self.base_url,
            "/trigger?device=nonexistent",
            method="POST",
            headers=headers,
        )
        self.assertEqual(code, 404)
        self.assertEqual(json.loads(raw)["error"], "unknown_device")

    def test_trigger_enqueue_valid_force_true_and_false(self) -> None:
        headers = {"Authorization": "Bearer super-secret-coord-token"}
        code, raw = http_call(
            self.base_url,
            "/trigger?device=willy-iphone&force=false",
            method="POST",
            headers=headers,
        )
        self.assertEqual(code, 202)
        payload = json.loads(raw)
        self.assertEqual(payload, {"status": "queued", "queued": ["willy-iphone"], "force": False})

        code, raw = http_call(
            self.base_url,
            "/trigger?device=willy-iphone&force=true",
            method="POST",
            headers=headers,
        )
        self.assertEqual(code, 202)
        payload = json.loads(raw)
        self.assertEqual(payload, {"status": "queued", "queued": ["willy-iphone"], "force": True})

        with self.service._lock:
            self.assertEqual(self.service._queue, [("willy-iphone", True)])


class TestPresenceAndScheduling(unittest.TestCase):
    def setUp(self) -> None:
        self.tmpdir = tempfile.TemporaryDirectory()
        self.cfg = make_config(
            self.tmpdir.name,
            DEVICES="willy-iphone=192.168.1.50,family-ipad=192.168.1.51",
        )
        self.is_master = True
        self.clock_synced = True
        self.presence_map = {"192.168.1.50": False, "192.168.1.51": False}
        self.now = datetime.datetime(2026, 12, 29, 18, 0, 0, tzinfo=datetime.timezone.utc)  # 10:00 AM LA
        self.wol_online = False
        self.http_calls: list[tuple[str, str, dict | None]] = []
        self.discord_calls: list[tuple[str, str, str]] = []
        self.persist_calls = 0

    def tearDown(self) -> None:
        self.tmpdir.cleanup()

    def _make_service(self, http_handler=None, health_handler=None):
        def _http(url, method="GET", headers=None, body=None, timeout=10.0):
            self.http_calls.append((method, url, body))
            if http_handler is not None:
                return http_handler(url, method, headers, body, timeout)
            if "/status?port=80" in url:
                return 200, {"online": self.wol_online, "tcp_open": self.wol_online}
            if "/wake-async" in url:
                return 202, {"status": "waking"}
            return 500, {}

        def _health(url, timeout=5.0):
            if health_handler is not None:
                return health_handler(url, timeout)
            return self.wol_online

        def _discord(webhook_url, title, message):
            self.discord_calls.append((webhook_url, title, message))
            return True

        def _persist():
            self.persist_calls += 1

        return coord.CoordinatorService(
            config_loader=lambda: self.cfg,
            vip_checker=lambda _vip: self.is_master,
            clock_checker=lambda: self.clock_synced,
            presence_checker=lambda ip, _avahi=None: self.presence_map.get(ip, False),
            avahi_fetcher=set,
            http_client=_http,
            health_client=_health,
            discord_sender=_discord,
            persist_saver=_persist,
            now_fn=lambda: self.now,
            sleep_fn=lambda _s: None,
        )

    def test_l2_presence_probe_fallbacks(self) -> None:
        with (
            mock.patch.object(coord, "_neigh_reachable", return_value=True),
            mock.patch.object(coord, "_probe_tcp_62078") as m_tcp,
        ):
            self.assertTrue(coord.check_device_presence_l2("192.168.1.50"))
            m_tcp.assert_not_called()

        with (
            mock.patch.object(coord, "_neigh_reachable", return_value=False),
            mock.patch.object(coord, "_probe_tcp_62078", return_value=False),
            mock.patch.object(coord, "_probe_ping_eth0", return_value=False),
        ):
            self.assertFalse(coord.check_device_presence_l2("192.168.1.50", avahi_cache=set()))
            self.assertTrue(coord.check_device_presence_l2("192.168.1.50", avahi_cache={"192.168.1.50"}))

    def test_neigh_reachable_parses_ip_output(self) -> None:
        cp_ok = subprocess.CompletedProcess(
            args=[], returncode=0, stdout="192.168.1.50 lladdr aa:bb:cc:dd:ee:ff REACHABLE\n", stderr=""
        )
        cp_fail = subprocess.CompletedProcess(
            args=[], returncode=0, stdout="192.168.1.50 FAILED\n", stderr=""
        )
        with mock.patch.object(coord.subprocess, "run", return_value=cp_ok):
            self.assertTrue(coord._neigh_reachable("192.168.1.50"))
        with mock.patch.object(coord.subprocess, "run", return_value=cp_fail):
            self.assertFalse(coord._neigh_reachable("192.168.1.50"))

    def test_two_poll_dwell_debounce_and_single_miss_reset(self) -> None:
        svc = self._make_service()
        # Prevent auto-enqueue during this dwell test by setting recent success
        recent = coord.format_iso_utc(self.now - datetime.timedelta(hours=1))
        svc._state_data["willy-iphone"] = {"last_success_at": recent}
        svc._state_data["family-ipad"] = {"last_success_at": recent}

        self.presence_map["192.168.1.50"] = True
        svc.poll_once()
        self.assertFalse(svc.get_status_snapshot()["devices"]["willy-iphone"]["present"])

        # Second consecutive positive poll transitions present=True
        svc.poll_once()
        self.assertTrue(svc.get_status_snapshot()["devices"]["willy-iphone"]["present"])

        # Single missed poll resets streak immediately
        self.presence_map["192.168.1.50"] = False
        svc.poll_once()
        self.assertFalse(svc.get_status_snapshot()["devices"]["willy-iphone"]["present"])

        # Requires 2 consecutive positive polls again
        self.presence_map["192.168.1.50"] = True
        svc.poll_once()
        self.assertFalse(svc.get_status_snapshot()["devices"]["willy-iphone"]["present"])
        svc.poll_once()
        self.assertTrue(svc.get_status_snapshot()["devices"]["willy-iphone"]["present"])

    def test_backup_node_skips_poll_and_clears_presence(self) -> None:
        svc = self._make_service()
        recent = coord.format_iso_utc(self.now - datetime.timedelta(hours=1))
        svc._state_data["willy-iphone"] = {"last_success_at": recent}
        svc._state_data["family-ipad"] = {"last_success_at": recent}
        self.presence_map["192.168.1.50"] = True
        svc.poll_once()
        svc.poll_once()
        self.assertTrue(svc._present_map["willy-iphone"])

        self.is_master = False
        self.http_calls.clear()
        svc.poll_once()
        self.assertEqual(svc._present_map, {})
        self.assertEqual(svc._queue, [])
        self.assertEqual(self.http_calls, [])

    def test_ntp_unsynced_blocks_overdue_alert_and_scheduling(self) -> None:
        svc = self._make_service()
        self.clock_synced = False
        self.wol_online = True
        self.presence_map["192.168.1.50"] = True
        old = coord.format_iso_utc(self.now - datetime.timedelta(days=10))
        svc._state_data["willy-iphone"] = {"last_success_at": old}

        svc.poll_once()
        svc.poll_once()
        self.assertEqual(svc._queue, [])
        self.assertEqual(self.discord_calls, [])
        self.assertEqual(self.http_calls, [])

    def test_awake_window_boundaries(self) -> None:
        # 2026-12-29 is PST (UTC-8): 09:00 PST = 17:00 UTC, 22:30 PST = 06:30+1 UTC
        before = datetime.datetime(2026, 12, 29, 16, 59, tzinfo=datetime.timezone.utc)
        start = datetime.datetime(2026, 12, 29, 17, 0, tzinfo=datetime.timezone.utc)
        end_in = datetime.datetime(2026, 12, 30, 6, 29, tzinfo=datetime.timezone.utc)
        end_out = datetime.datetime(2026, 12, 30, 6, 30, tzinfo=datetime.timezone.utc)
        self.assertFalse(coord.is_in_awake_window(before, "America/Los_Angeles", "09:00", "22:30"))
        self.assertTrue(coord.is_in_awake_window(start, "America/Los_Angeles", "09:00", "22:30"))
        self.assertTrue(coord.is_in_awake_window(end_in, "America/Los_Angeles", "09:00", "22:30"))
        self.assertFalse(coord.is_in_awake_window(end_out, "America/Los_Angeles", "09:00", "22:30"))

    def test_24h_piggyback_when_unraid_awake_vs_72h_overdue_wol(self) -> None:
        svc = self._make_service()
        # willy-iphone at 25h (eligible for 24h piggyback, not 72h WoL)
        # family-ipad at 73h (eligible for both)
        svc._state_data["willy-iphone"] = {
            "last_success_at": coord.format_iso_utc(self.now - datetime.timedelta(hours=25))
        }
        svc._state_data["family-ipad"] = {
            "last_success_at": coord.format_iso_utc(self.now - datetime.timedelta(hours=73))
        }
        self.presence_map["192.168.1.50"] = True
        self.presence_map["192.168.1.51"] = True

        # Unraid asleep -> only 73h device queued
        self.wol_online = False
        svc.poll_once()
        svc.poll_once()
        self.assertEqual(svc._queue, [("family-ipad", False)])

        # Clear queue and mark Unraid awake -> 25h device also queued
        svc._queue.clear()
        self.wol_online = True
        svc.poll_once()
        self.assertEqual(svc._queue, [("willy-iphone", False), ("family-ipad", False)])

        # Outside awake window -> nothing queued automatically
        svc._queue.clear()
        self.now = datetime.datetime(2026, 12, 29, 15, 0, 0, tzinfo=datetime.timezone.utc)  # 07:00 AM LA
        svc.poll_once()
        self.assertEqual(svc._queue, [])

    def test_72h_overdue_triggers_wol_wake_before_dispatch(self) -> None:
        health_checks = {"count": 0}

        def http_handler(url, method, headers, body, timeout):
            if "/status?port=80" in url:
                return 200, {"online": False, "tcp_open": False}
            if "/wake-async?service=iphone-backup" in url:
                return 202, {"status": "waking"}
            if url.endswith("/backup"):
                return 202, {"status": "accepted", "job_id": "job-wol-1"}
            if url.endswith("/status"):
                return 200, {
                    "state": "idle",
                    "last_job": {"job_id": "job-wol-1", "status": "succeeded"},
                }
            return 500, {}

        def health_handler(_url, _timeout):
            health_checks["count"] += 1
            # First check (before wake) -> False; subsequent check (after wake-async) -> True
            return health_checks["count"] >= 2

        svc = self._make_service(http_handler=http_handler, health_handler=health_handler)
        svc._state_data["willy-iphone"] = {
            "last_success_at": coord.format_iso_utc(self.now - datetime.timedelta(hours=75))
        }
        svc._state_data["family-ipad"] = {
            "last_success_at": coord.format_iso_utc(self.now - datetime.timedelta(hours=10))
        }
        self.presence_map["192.168.1.50"] = True
        svc.poll_once()
        svc.poll_once()
        self.assertEqual(svc._queue, [("willy-iphone", False)])
        self.assertTrue(svc.process_next_job())

        urls = [u for _, u, _ in self.http_calls]
        self.assertTrue(any("/wake-async?service=iphone-backup" in u for u in urls))
        self.assertTrue(any(u.endswith("/backup") for u in urls))
        self.assertEqual(self.persist_calls, 1)


class TestJobDispatchAndOutcomes(unittest.TestCase):
    def setUp(self) -> None:
        self.tmpdir = tempfile.TemporaryDirectory()
        self.cfg = make_config(
            self.tmpdir.name,
            DEVICES="willy-iphone=192.168.1.50,family-ipad=192.168.1.51",
            PASSCODE_WAIT_TIMEOUT_SECONDS="420",
        )
        self.now = datetime.datetime(2026, 12, 29, 18, 0, 0, tzinfo=datetime.timezone.utc)
        self.http_calls: list[tuple[str, str, dict | None, dict | None]] = []
        self.discord_calls: list[tuple[str, str, str]] = []
        self.persist_calls = 0

    def tearDown(self) -> None:
        self.tmpdir.cleanup()

    def _make_service(self, worker_outcomes: list[dict]):
        outcomes = list(worker_outcomes)
        active_job = {"idx": -1}

        def _http(url, method="GET", headers=None, body=None, timeout=10.0):
            self.http_calls.append((method, url, headers, body))
            if "/status?port=80" in url:
                return 200, {"online": True, "tcp_open": True}
            if url.endswith("/backup"):
                active_job["idx"] += 1
                job_id = f"job-{active_job['idx']}"
                return 202, {"status": "accepted", "job_id": job_id}
            if url.endswith("/status"):
                idx = active_job["idx"]
                res = dict(outcomes[idx])
                res["job_id"] = f"job-{idx}"
                return 200, {"state": "idle", "last_job": res}
            return 500, {}

        def _discord(webhook_url, title, message):
            self.discord_calls.append((webhook_url, title, message))
            return True

        def _persist():
            self.persist_calls += 1

        return coord.CoordinatorService(
            config_loader=lambda: self.cfg,
            vip_checker=lambda _vip: True,
            clock_checker=lambda: True,
            presence_checker=lambda _ip, _avahi=None: True,
            avahi_fetcher=set,
            http_client=_http,
            health_client=lambda _u, timeout=3.0: True,
            discord_sender=_discord,
            persist_saver=_persist,
            now_fn=lambda: self.now,
            sleep_fn=lambda _s: None,
        )

    def test_sequential_dispatch_forwards_passcode_timeout_and_success_persists(self) -> None:
        svc = self._make_service([
            {"status": "succeeded"},
            {"status": "succeeded"},
        ])
        svc.enqueue_devices(["willy-iphone", "family-ipad"], force=True)

        self.assertTrue(svc.process_next_job())
        self.assertEqual(svc._queue, [("family-ipad", True)])
        self.assertTrue(svc.process_next_job())
        self.assertFalse(svc.process_next_job())

        backup_posts = [c for c in self.http_calls if c[0] == "POST" and c[1].endswith("/backup")]
        self.assertEqual(len(backup_posts), 2)
        self.assertEqual(
            backup_posts[0][3],
            {"device": "willy-iphone", "ip": "192.168.1.50", "passcode_wait_timeout": 420},
        )
        self.assertEqual(
            backup_posts[1][3],
            {"device": "family-ipad", "ip": "192.168.1.51", "passcode_wait_timeout": 420},
        )
        self.assertEqual(backup_posts[0][2]["Authorization"], "Bearer super-secret-worker-token")

        self.assertEqual(self.persist_calls, 2)
        self.assertEqual(self.discord_calls, [])

        state_file = os.path.join(self.tmpdir.name, "state.json")
        with open(state_file, "r", encoding="utf-8") as fh:
            saved = json.load(fh)
        dev = saved["devices"]["willy-iphone"]
        self.assertEqual(dev["last_success_at"], "2026-12-29T18:00:00Z")
        self.assertEqual(dev["consecutive_failures"], 0)
        self.assertIsNone(dev["backoff_until"])

    def test_passcode_timeout_sets_3h_backoff_without_persist_or_discord(self) -> None:
        svc = self._make_service([
            {
                "status": "failed",
                "error_code": "passcode_timeout",
                "error_message": "Device stayed locked for 420s",
            }
        ])
        svc.enqueue_devices(["willy-iphone"], force=True)
        self.assertTrue(svc.process_next_job())

        self.assertEqual(self.persist_calls, 0)
        self.assertEqual(self.discord_calls, [])
        entry = svc._state_data["willy-iphone"]
        self.assertEqual(entry["last_error_code"], "passcode_timeout")
        self.assertEqual(entry["consecutive_failures"], 0)
        self.assertEqual(entry["backoff_until"], "2026-12-29T21:00:00Z")

    def test_hard_failure_backoff_increment_and_discord_deduplication(self) -> None:
        svc = self._make_service([
            {"status": "failed", "error_code": "pairing_expired", "error_message": "InvalidHostID"},
            {"status": "failed", "error_code": "pairing_expired", "error_message": "InvalidHostID"},
            {"status": "failed", "error_code": "backup_failed", "error_message": "I/O error"},
            {"status": "succeeded"},
        ])
        # 1st hard failure -> alert sent with pairing hint
        svc.enqueue_devices(["willy-iphone"], force=True)
        svc.process_next_job()
        self.assertEqual(len(self.discord_calls), 1)
        self.assertIn("pairing_expired", self.discord_calls[0][1])
        self.assertIn("iphone-backup pair --name willy-iphone", self.discord_calls[0][2])
        self.assertEqual(svc._state_data["willy-iphone"]["consecutive_failures"], 1)
        self.assertEqual(svc._state_data["willy-iphone"]["backoff_until"], "2026-12-29T21:00:00Z")

        # 2nd identical failure within 24h -> deduplicated (still increments failures & sets backoff)
        self.now += datetime.timedelta(hours=4)
        svc.enqueue_devices(["willy-iphone"], force=True)
        svc.process_next_job()
        self.assertEqual(len(self.discord_calls), 1)
        self.assertEqual(svc._state_data["willy-iphone"]["consecutive_failures"], 2)
        self.assertEqual(svc._state_data["willy-iphone"]["backoff_until"], "2026-12-30T01:00:00Z")

        # 3rd failure with different error_code -> sends new alert
        self.now += datetime.timedelta(hours=4)
        svc.enqueue_devices(["willy-iphone"], force=True)
        svc.process_next_job()
        self.assertEqual(len(self.discord_calls), 2)
        self.assertIn("backup_failed", self.discord_calls[1][1])
        self.assertEqual(svc._state_data["willy-iphone"]["consecutive_failures"], 3)

        # Success resets failures, backoff, and alert dedup key
        self.now += datetime.timedelta(hours=1)
        svc.enqueue_devices(["willy-iphone"], force=True)
        svc.process_next_job()
        entry = svc._state_data["willy-iphone"]
        self.assertEqual(entry["consecutive_failures"], 0)
        self.assertIsNone(entry["backoff_until"])
        self.assertIsNone(entry["last_error_code"])
        self.assertEqual(self.persist_calls, 1)

    def test_7d_overdue_discord_alert_at_most_once_per_24h(self) -> None:
        svc = self._make_service([])
        # Outside awake window so no jobs queued; 7d alert still fires once
        self.now = datetime.datetime(2026, 12, 29, 15, 0, 0, tzinfo=datetime.timezone.utc)
        svc._state_data["willy-iphone"] = {
            "last_success_at": coord.format_iso_utc(self.now - datetime.timedelta(hours=169))
        }
        svc._state_data["family-ipad"] = {
            "last_success_at": coord.format_iso_utc(self.now - datetime.timedelta(hours=12))
        }

        svc.poll_once()
        self.assertEqual(len(self.discord_calls), 1)
        self.assertIn("Overdue: willy-iphone", self.discord_calls[0][1])

        # 12h later -> suppressed (within 24h)
        self.now += datetime.timedelta(hours=12)
        svc.poll_once()
        self.assertEqual(len(self.discord_calls), 1)

        # 24h after first alert -> fires again
        self.now += datetime.timedelta(hours=12)
        svc.poll_once()
        self.assertEqual(len(self.discord_calls), 2)

    def test_worker_transport_failure_preserves_details(self) -> None:
        def _http_err(url, method="GET", headers=None, body=None, timeout=10.0):
            if url.endswith("/backup"):
                return 0, {"error": "Connection refused"}
            return 200, {"online": True, "tcp_open": True}

        svc = coord.CoordinatorService(
            config_loader=lambda: self.cfg,
            vip_checker=lambda _vip: True,
            clock_checker=lambda: True,
            presence_checker=lambda _ip, _avahi=None: True,
            avahi_fetcher=set,
            http_client=_http_err,
            health_client=lambda _u, timeout=3.0: True,
            discord_sender=lambda w, t, m: self.discord_calls.append((w, t, m)) or True,
            persist_saver=lambda: None,
            now_fn=lambda: self.now,
            sleep_fn=lambda _s: None,
        )
        svc.enqueue_devices(["willy-iphone"], force=True)
        self.assertTrue(svc.process_next_job())

        entry = svc._state_data["willy-iphone"]
        self.assertEqual(entry["last_error_code"], "worker_error")
        self.assertEqual(entry["last_error_message"], "Connection refused")
        self.assertEqual(entry["consecutive_failures"], 1)
        self.assertEqual(len(self.discord_calls), 1)
        self.assertIn("Connection refused", self.discord_calls[0][2])


if __name__ == "__main__":
    unittest.main()
