{ config, lib, pkgs, ... }:

let
  cfg = config.services.unraid-wol-proxy;

  wolProxy = pkgs.writers.writePython3 "unraid-wol-proxy" {
    libraries = [ pkgs.python3Packages.paho-mqtt ];
    flakeIgnore = [ "E501" ];
  } ''
    import datetime
    import html
    import http.server
    import json
    import os
    import socket
    import threading
    import time
    from urllib.parse import parse_qs, urlparse

    import paho.mqtt.client as mqtt

    ENV_FILE = "${cfg.envFile}"
    LISTEN_PORT = ${toString cfg.port}
    WAIT_TIMEOUT = ${toString cfg.waitTimeout}
    HTML_WAIT_TIMEOUT = ${toString cfg.htmlWaitTimeout}
    MQTT_HOST = "${cfg.mqttHost}"
    MQTT_PORT = ${toString cfg.mqttPort}
    VIP_IP = "${cfg.vipIp}"
    NODE_NAME = "${config.networking.hostName}"
    POLL_INTERVAL = 30

    DEVICE_INFO = {
        "identifiers": ["unraid_power_management"],
        "name": "Unraid",
        "manufacturer": "Unraid",
    }

    TOPIC_POWER_STATE = "unraid/power/state"
    TOPIC_WAKE_STATE = "unraid/wake/state"
    TOPIC_WAKE_CMD = "unraid/power/wake"
    TOPIC_HA_STATUS = "homeassistant/status"

    TOPIC_DISC_ONLINE = "homeassistant/binary_sensor/unraid_power/online/config"
    TOPIC_DISC_WAKE_SRC = "homeassistant/sensor/unraid_power/last_wake_source/config"
    TOPIC_DISC_WAKE_BTN = "homeassistant/button/unraid_power/wake/config"

    _wol_lock = threading.Lock()
    _last_wol = 0.0
    _last_wake_info: dict[str, str | None] = {
        "service": None,
        "client_ip": None,
        "endpoint": None,
        "at": None,
    }
    _mqtt_client = None
    _mqtt_connected = threading.Event()


    def is_vip_master() -> bool:
        if not VIP_IP:
            return True
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sock.bind((VIP_IP, 0))
            return True
        except OSError:
            return False
        finally:
            sock.close()


    def load_config() -> tuple[str, str]:
        ip = os.environ.get("UNRAID_IP", "").strip().strip('"').strip("'") or "192.168.1.10"
        mac = os.environ.get("UNRAID_MAC", "").strip().strip('"').strip("'")
        if mac or not os.path.exists(ENV_FILE):
            return ip, mac
        try:
            with open(ENV_FILE, "r", encoding="utf-8") as fh:
                for raw in fh:
                    line = raw.strip()
                    if not line or line.startswith("#") or "=" not in line:
                        continue
                    key, val = line.split("=", 1)
                    key = key.strip()
                    val = val.strip().strip('"').strip("'")
                    if key == "UNRAID_IP" and val:
                        ip = val
                    elif key == "UNRAID_MAC" and val:
                        mac = val
        except OSError:
            pass
        return ip, mac


    def get_last_wake_info() -> dict[str, str | None]:
        with _wol_lock:
            return dict(_last_wake_info)


    def publish_mqtt(topic: str, payload: str, retain: bool = True) -> None:
        if _mqtt_client is None or not _mqtt_connected.is_set():
            return
        try:
            _mqtt_client.publish(topic, payload, retain=retain)
        except Exception:
            pass


    def publish_discovery() -> None:
        online_cfg = {
            "name": "Online",
            "default_entity_id": "binary_sensor.unraid_online",
            "unique_id": "unraid_online_binary_sensor",
            "state_topic": TOPIC_POWER_STATE,
            "value_template": "{{ 'ON' if value_json.online else 'OFF' }}",
            "payload_on": "ON",
            "payload_off": "OFF",
            "device_class": "running",
            "icon": "mdi:server",
            "device": DEVICE_INFO,
        }
        wake_src_cfg = {
            "name": "Last Wake Source",
            "default_entity_id": "sensor.unraid_last_wake_source",
            "unique_id": "unraid_last_wake_source_sensor",
            "state_topic": TOPIC_WAKE_STATE,
            "value_template": "{{ value_json.last_wake_service | default('unknown', true) }}",
            "json_attributes_topic": TOPIC_WAKE_STATE,
            "icon": "mdi:power-plug-outline",
            "device": DEVICE_INFO,
        }
        wake_btn_cfg = {
            "name": "Wake",
            "default_entity_id": "button.wake_unraid",
            "unique_id": "wake_unraid_button",
            "command_topic": TOPIC_WAKE_CMD,
            "payload_press": "PRESS",
            "icon": "mdi:server-network",
            "device": DEVICE_INFO,
        }
        publish_mqtt(TOPIC_DISC_ONLINE, json.dumps(online_cfg), retain=True)
        publish_mqtt(TOPIC_DISC_WAKE_SRC, json.dumps(wake_src_cfg), retain=True)
        publish_mqtt(TOPIC_DISC_WAKE_BTN, json.dumps(wake_btn_cfg), retain=True)


    def publish_wake_state(info: dict[str, str | None]) -> None:
        payload = json.dumps({
            "last_wake_service": info["service"],
            "last_wake_client_ip": info["client_ip"],
            "last_wake_endpoint": info["endpoint"],
            "last_wake_at": info["at"],
        })
        publish_mqtt(TOPIC_WAKE_STATE, payload, retain=True)


    def publish_power_state(ip: str, tcp_ok: bool, ready: bool) -> None:
        payload = json.dumps({
            "host": ip,
            "online": ready,
            "tcp_open": tcp_ok,
            "updated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
        })
        publish_mqtt(TOPIC_POWER_STATE, payload, retain=True)


    def send_wol(mac: str, service: str = "unknown", client_ip: str = "", endpoint: str = "") -> bool:
        global _last_wol
        cleaned = mac.replace(":", "").replace("-", "").replace(".", "")
        if len(cleaned) != 12:
            return False
        try:
            mac_bytes = bytes.fromhex(cleaned)
        except ValueError:
            return False
        packet = b"\xff" * 6 + mac_bytes * 16
        now = time.monotonic()
        with _wol_lock:
            if now - _last_wol < 10.0:
                return True
            _last_wol = now
            svc = (service or "unknown").strip()[:64]
            cip = (client_ip or "unknown").strip()[:64]
            ep = (endpoint or "unknown").strip()[:32]
            at = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
            _last_wake_info["service"] = svc
            _last_wake_info["client_ip"] = cip
            _last_wake_info["endpoint"] = ep
            _last_wake_info["at"] = at
            snapshot = dict(_last_wake_info)
        print(f"WOL_SENT service={svc} client_ip={cip} endpoint={ep} at={at}", flush=True)
        publish_wake_state(snapshot)
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
            for bcast in ("192.168.1.255", "255.255.255.255"):
                try:
                    sock.sendto(packet, (bcast, 9))
                except OSError:
                    pass
        finally:
            sock.close()
        return True


    def tcp_open(ip: str, port: int, timeout: float = 1.0) -> bool:
        try:
            with socket.create_connection((ip, port), timeout=timeout):
                return True
        except OSError:
            return False


    def _service_probe(service_name: str, port: int) -> tuple[str, str, bool]:
        key = (service_name or "").strip().lower()
        if key == "jellyfin" or port == 8096:
            return ("GET", "/System/Info/Public", True)
        if key == "immich" or port == 8080:
            return ("GET", "/api/server/ping", True)
        if key == "jellyseerr" or port == 6055:
            return ("GET", "/api/v1/status", True)
        return ("HEAD", "/", False)


    def http_ready(ip: str, port: int, timeout: float = 1.0, service_name: str = "") -> bool:
        method, path, require_200 = _service_probe(service_name, port)
        try:
            with socket.create_connection((ip, port), timeout=timeout) as sock:
                sock.settimeout(timeout)
                req = f"{method} {path} HTTP/1.0\r\nHost: {ip}\r\nConnection: close\r\n\r\n".encode("ascii")
                sock.sendall(req)
                data = sock.recv(64)
        except OSError:
            return False
        if not data.startswith(b"HTTP/"):
            return False
        parts = data.split(b" ", 2)
        if len(parts) < 2:
            return False
        try:
            status_code = int(parts[1])
        except ValueError:
            return False
        if require_200:
            return status_code == 200
        if status_code in (502, 503, 504):
            return False
        return True


    def parse_port(val: str, default: int = 80) -> int:
        if val.isdigit():
            p = int(val)
            if 1 <= p <= 65535:
                return p
        return default


    def safe_redirect_uri(raw: str) -> str:
        cleaned = (raw or "/").replace("\r", "").replace("\n", "")
        if not cleaned.startswith("/") or cleaned.startswith("//") or cleaned.startswith("/\\"):
            return "/"
        return cleaned


    def on_mqtt_connect(client, userdata, flags, rc) -> None:
        if rc == 0:
            _mqtt_connected.set()
            client.subscribe(TOPIC_WAKE_CMD)
            client.subscribe(TOPIC_HA_STATUS)
            client.subscribe(TOPIC_WAKE_STATE)
            if is_vip_master():
                publish_discovery()
                ip, _ = load_config()
                tcp_ok = tcp_open(ip, 80, timeout=1.0)
                ready = http_ready(ip, 80, timeout=1.0) if tcp_ok else False
                publish_power_state(ip, tcp_ok, ready)
        else:
            _mqtt_connected.clear()


    def on_mqtt_disconnect(client, userdata, rc) -> None:
        _mqtt_connected.clear()


    def on_mqtt_message(client, userdata, msg) -> None:
        try:
            topic = msg.topic
            raw = msg.payload.decode("utf-8", errors="ignore").strip()
            if topic == TOPIC_WAKE_STATE and raw:
                data = json.loads(raw)
                if isinstance(data, dict):
                    with _wol_lock:
                        if _last_wake_info["at"] is None and data.get("last_wake_at"):
                            _last_wake_info["service"] = data.get("last_wake_service")
                            _last_wake_info["client_ip"] = data.get("last_wake_client_ip")
                            _last_wake_info["endpoint"] = data.get("last_wake_endpoint")
                            _last_wake_info["at"] = data.get("last_wake_at")
                return
            if topic == TOPIC_HA_STATUS and raw.lower() == "online":
                if is_vip_master():
                    publish_discovery()
                    ip, _ = load_config()
                    tcp_ok = tcp_open(ip, 80, timeout=1.0)
                    ready = http_ready(ip, 80, timeout=1.0) if tcp_ok else False
                    publish_power_state(ip, tcp_ok, ready)
                return
            if topic == TOPIC_WAKE_CMD and raw.upper() == "PRESS":
                if not is_vip_master():
                    return
                _, mac = load_config()
                if mac:
                    send_wol(mac, service="home_assistant", client_ip="mqtt", endpoint="mqtt")
        except Exception:
            pass


    def mqtt_loop() -> None:
        global _mqtt_client
        cid = f"unraid-wol-proxy-{NODE_NAME}"
        if hasattr(mqtt, "CallbackAPIVersion"):
            client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION1, client_id=cid)
        else:
            client = mqtt.Client(client_id=cid)
        client.on_connect = on_mqtt_connect
        client.on_disconnect = on_mqtt_disconnect
        client.on_message = on_mqtt_message
        client.reconnect_delay_set(min_delay=2, max_delay=30)
        _mqtt_client = client
        while True:
            try:
                client.connect(MQTT_HOST, MQTT_PORT, 60)
                client.loop_forever()
            except Exception as exc:
                _mqtt_connected.clear()
                print(f"MQTT_WARN: {exc}; retrying in 5s", flush=True)
                time.sleep(5)


    def poll_loop() -> None:
        was_master = False
        while True:
            try:
                master = is_vip_master()
                if master and _mqtt_connected.is_set():
                    if not was_master:
                        publish_discovery()
                    ip, _ = load_config()
                    tcp_ok = tcp_open(ip, 80, timeout=1.0)
                    ready = http_ready(ip, 80, timeout=1.0) if tcp_ok else False
                    publish_power_state(ip, tcp_ok, ready)
                was_master = master
            except Exception:
                pass
            time.sleep(POLL_INTERVAL)


    def _service_theme(service_name: str) -> dict[str, str]:
        key = (service_name or "Unraid").strip().lower()
        if key == "jellyfin":
            return {
                "bg": "radial-gradient(ellipse at top, rgba(170, 92, 195, 0.24) 0%, rgba(0, 164, 220, 0.12) 38%, #101010 74%)",
                "card_bg": "rgba(24, 24, 28, 0.94)",
                "card_border": "rgba(255, 255, 255, 0.1)",
                "gradient": "linear-gradient(90deg, #aa5cc3 0%, #00a4dc 100%)",
                "accent": "#64c8f0",
                "glow": "rgba(0, 164, 220, 0.25)",
                "icon_svg": (
                    '<svg width="56" height="56" viewBox="0 0 64 64" fill="none" xmlns="http://www.w3.org/2000/svg">'
                    '<defs><linearGradient id="jf-grad" x1="8" y1="8" x2="56" y2="56" gradientUnits="userSpaceOnUse">'
                    '<stop offset="0%" stop-color="#aa5cc3"/>'
                    '<stop offset="100%" stop-color="#00a4dc"/>'
                    '</linearGradient></defs>'
                    '<path d="M32 6C24.4 6 7.8 36.2 11.6 43.8C15.4 51.4 48.6 51.4 52.4 43.8C56.2 36.2 39.6 6 32 6Z" stroke="url(#jf-grad)" stroke-width="5" stroke-linejoin="round"/>'
                    '<path d="M32 21C28.8 21 21.8 33.8 23.4 37C25 40.2 39 40.2 40.6 37C42.2 33.8 35.2 21 32 21Z" fill="url(#jf-grad)"/>'
                    '</svg>'
                ),
            }
        if key == "immich":
            return {
                "bg": "radial-gradient(ellipse at top, rgba(66, 80, 175, 0.28) 0%, rgba(124, 140, 248, 0.10) 40%, #0d1117 74%)",
                "card_bg": "rgba(22, 27, 34, 0.94)",
                "card_border": "rgba(255, 255, 255, 0.1)",
                "gradient": "linear-gradient(90deg, #4250af 0%, #7c8cf8 100%)",
                "accent": "#8fa0ff",
                "glow": "rgba(124, 140, 248, 0.25)",
                "icon_svg": (
                    '<svg width="56" height="56" viewBox="0 0 64 64" fill="none" xmlns="http://www.w3.org/2000/svg">'
                    '<defs><linearGradient id="im-grad" x1="8" y1="8" x2="56" y2="56" gradientUnits="userSpaceOnUse">'
                    '<stop offset="0%" stop-color="#4250af"/>'
                    '<stop offset="100%" stop-color="#7c8cf8"/>'
                    '</linearGradient></defs>'
                    '<circle cx="32" cy="32" r="24" stroke="url(#im-grad)" stroke-width="4.5"/>'
                    '<circle cx="32" cy="32" r="9" stroke="url(#im-grad)" stroke-width="4"/>'
                    '<path d="M32 8L41 26M52.8 20L36.5 28M52.8 44L38 35M32 56L23 38M11.2 44L27.5 36M11.2 20L26 29" stroke="url(#im-grad)" stroke-width="3.5" stroke-linecap="round"/>'
                    '</svg>'
                ),
            }
        if key == "jellyseerr":
            return {
                "bg": "radial-gradient(ellipse at top, rgba(99, 102, 241, 0.26) 0%, rgba(168, 85, 247, 0.12) 40%, #0f1020 74%)",
                "card_bg": "rgba(23, 24, 38, 0.94)",
                "card_border": "rgba(255, 255, 255, 0.1)",
                "gradient": "linear-gradient(90deg, #6366f1 0%, #a855f7 100%)",
                "accent": "#a78bfa",
                "glow": "rgba(168, 85, 247, 0.25)",
                "icon_svg": (
                    '<svg width="56" height="56" viewBox="0 0 64 64" fill="none" xmlns="http://www.w3.org/2000/svg">'
                    '<defs><linearGradient id="js-grad" x1="8" y1="8" x2="56" y2="56" gradientUnits="userSpaceOnUse">'
                    '<stop offset="0%" stop-color="#6366f1"/>'
                    '<stop offset="100%" stop-color="#a855f7"/>'
                    '</linearGradient></defs>'
                    '<rect x="10" y="14" width="44" height="36" rx="8" stroke="url(#js-grad)" stroke-width="4.5"/>'
                    '<path d="M27 24L41 32L27 40V24Z" fill="url(#js-grad)"/>'
                    '<path d="M49 9L50.8 13.2L55 15L50.8 16.8L49 21L47.2 16.8L43 15L47.2 13.2L49 9Z" fill="#a78bfa"/>'
                    '</svg>'
                ),
            }
        return {
            "bg": "radial-gradient(ellipse at top, rgba(59, 130, 246, 0.22) 0%, #0d1117 70%)",
            "card_bg": "rgba(22, 27, 34, 0.94)",
            "card_border": "rgba(255, 255, 255, 0.1)",
            "gradient": "linear-gradient(90deg, #3b82f6 0%, #38bdf8 100%)",
            "accent": "#58a6ff",
            "glow": "rgba(88, 166, 255, 0.25)",
            "icon_svg": (
                '<svg width="56" height="56" viewBox="0 0 64 64" fill="none" xmlns="http://www.w3.org/2000/svg">'
                '<defs><linearGradient id="def-grad" x1="8" y1="8" x2="56" y2="56" gradientUnits="userSpaceOnUse">'
                '<stop offset="0%" stop-color="#3b82f6"/>'
                '<stop offset="100%" stop-color="#38bdf8"/>'
                '</linearGradient></defs>'
                '<rect x="10" y="12" width="44" height="16" rx="4" stroke="url(#def-grad)" stroke-width="4"/>'
                '<rect x="10" y="36" width="44" height="16" rx="4" stroke="url(#def-grad)" stroke-width="4"/>'
                '<circle cx="20" cy="20" r="2.5" fill="url(#def-grad)"/>'
                '<circle cx="20" cy="44" r="2.5" fill="url(#def-grad)"/>'
                '<path d="M29 20H44M29 44H44" stroke="url(#def-grad)" stroke-width="3.5" stroke-linecap="round"/>'
                '</svg>'
            ),
        }


    def render_waking_html(service_name: str, host_ip: str, port: int) -> bytes:
        display_name = service_name or "Unraid"
        safe_name = html.escape(display_name)
        service_name_json = json.dumps(display_name)
        storage_key = json.dumps(f"wol_start_{display_name}_{port}")
        theme = _service_theme(display_name)
        probe_method, probe_path, probe_require_200 = _service_probe(display_name, port)
        probe_url_json = json.dumps(probe_path if probe_require_200 else "")
        probe_method_json = json.dumps(probe_method)
        probe_strict_json = "true" if probe_require_200 else "false"
        page = f"""<!doctype html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width,initial-scale=1">
      <noscript><meta http-equiv="refresh" content="3"></noscript>
      <title>Loading {safe_name}…</title>
      <style>
        :root {{ color-scheme: dark; }}
        * {{ box-sizing: border-box; }}
        body {{
          margin: 0;
          min-height: 100vh;
          display: flex;
          align-items: center;
          justify-content: center;
          background: {theme["bg"]};
          color: #f0f4f8;
          font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
          padding: 1.5rem;
        }}
        .card {{
          width: 100%;
          max-width: 440px;
          background: {theme["card_bg"]};
          border: 1px solid {theme["card_border"]};
          border-radius: 18px;
          padding: 2.25rem 2rem;
          text-align: center;
          box-shadow: 0 24px 60px rgba(0, 0, 0, 0.52);
        }}
        .icon-wrap {{
          width: 80px;
          height: 80px;
          margin: 0 auto 1.25rem;
          display: flex;
          align-items: center;
          justify-content: center;
          border-radius: 22px;
          background: rgba(255, 255, 255, 0.04);
          border: 1px solid rgba(255, 255, 255, 0.08);
          box-shadow: 0 0 28px {theme["glow"]};
          animation: pulse 2.4s ease-in-out infinite;
        }}
        @keyframes pulse {{
          0%, 100% {{ transform: scale(1); box-shadow: 0 0 22px {theme["glow"]}; }}
          50% {{ transform: scale(1.04); box-shadow: 0 0 38px {theme["glow"]}; }}
        }}
        h1 {{ margin: 0 0 0.6rem; font-size: 1.45rem; font-weight: 650; letter-spacing: -0.01em; }}
        .lead {{ margin: 0; color: #c7d0da; font-size: 0.98rem; line-height: 1.5; }}
        .estimate {{ margin: 0.55rem 0 1.4rem; color: #94a3b8; font-size: 0.9rem; }}
        .progress-track {{
          width: 100%;
          height: 8px;
          border-radius: 999px;
          background: rgba(255, 255, 255, 0.1);
          overflow: hidden;
          position: relative;
        }}
        .progress-fill {{
          height: 100%;
          width: 8%;
          border-radius: 999px;
          background: {theme["gradient"]};
          background-size: 200% 100%;
          transition: width 0.45s ease-out;
          position: relative;
          overflow: hidden;
        }}
        .progress-fill::after {{
          content: "";
          position: absolute;
          top: 0;
          left: 0;
          right: 0;
          bottom: 0;
          background: linear-gradient(90deg, rgba(255, 255, 255, 0) 0%, rgba(255, 255, 255, 0.28) 50%, rgba(255, 255, 255, 0) 100%);
          animation: shimmer 1.8s linear infinite;
        }}
        @keyframes shimmer {{
          0% {{ transform: translateX(-100%); }}
          100% {{ transform: translateX(100%); }}
        }}
        .status {{
          margin-top: 0.9rem;
          font-size: 0.88rem;
          color: {theme["accent"]};
          font-variant-numeric: tabular-nums;
          min-height: 1.3em;
        }}
      </style>
    </head>
    <body>
      <main class="card">
        <div class="icon-wrap" aria-hidden="true">{theme["icon_svg"]}</div>
        <h1>Loading {safe_name}…</h1>
        <p class="lead">Please keep this page open — {safe_name} is starting up and will load automatically.</p>
        <p class="estimate">Usually takes 25–45 seconds</p>
        <div class="progress-track">
          <div class="progress-fill" id="bar" role="progressbar" aria-valuemin="0" aria-valuemax="100" aria-valuenow="8"></div>
        </div>
        <div class="status" id="status">Starting up…</div>
      </main>
      <script>
        (function () {{
          var key = {storage_key};
          var serviceName = {service_name_json};
          var probeUrl = {probe_url_json};
          var probeMethod = {probe_method_json};
          var probeStrict = {probe_strict_json};
          var now = Date.now();
          var start = now;
          try {{
            var raw = sessionStorage.getItem(key);
            var parsed = raw ? parseInt(raw, 10) : NaN;
            if (parsed && !isNaN(parsed) && (now - parsed) <= 180000 && now >= parsed) {{
              start = parsed;
            }} else {{
              sessionStorage.setItem(key, String(start));
            }}
          }} catch (e) {{}}

          var bar = document.getElementById("bar");
          var statusEl = document.getElementById("status");
          var done = false;
          var okStreak = 0;
          var confirming = false;

          function updateUi() {{
            if (done || confirming) {{
              return;
            }}
            var secs = Math.max(0, (Date.now() - start) / 1000);
            var whole = Math.floor(secs);
            var pct = Math.min(92, Math.round(6 + 86 * (1 - Math.exp(-secs / 22))));
            if (bar) {{
              bar.style.width = pct + "%";
              bar.setAttribute("aria-valuenow", String(pct));
            }}
            if (statusEl) {{
              if (whole < 35) {{
                statusEl.textContent = "Starting up\u2026 " + whole + "s";
              }} else if (whole < 90) {{
                statusEl.textContent = "Almost ready\u2026 " + whole + "s";
              }} else {{
                statusEl.textContent = "Taking a bit longer than usual \u2014 still trying\u2026 " + whole + "s";
              }}
            }}
          }}

          function finish() {{
            if (done) {{
              return;
            }}
            done = true;
            try {{
              sessionStorage.removeItem(key);
            }} catch (e) {{}}
            if (bar) {{
              bar.style.width = "100%";
              bar.setAttribute("aria-valuenow", "100");
            }}
            if (statusEl) {{
              statusEl.textContent = "Ready! Opening " + serviceName + "\u2026";
            }}
            setTimeout(function () {{
              window.location.reload();
            }}, 150);
          }}

          function poll() {{
            if (done) {{
              return;
            }}
            if (typeof window.fetch !== "function") {{
              setTimeout(function () {{
                window.location.reload();
              }}, 3000);
              return;
            }}
            var targetUrl = probeUrl || window.location.href;
            window.fetch(targetUrl, {{
              method: probeMethod,
              headers: {{ "Accept": "text/html" }},
              cache: "no-store",
              redirect: "manual"
            }}).then(function (res) {{
              var ready = probeStrict ? (res.status === 200) : ((res.type === "opaqueredirect") || (res.status > 0 && res.status !== 502 && res.status !== 503 && res.status !== 504));
              if (ready) {{
                okStreak += 1;
                if (okStreak >= 2) {{
                  finish();
                }} else {{
                  confirming = true;
                  if (bar) {{
                    var cur = parseInt(bar.getAttribute("aria-valuenow") || "0", 10);
                    if (isNaN(cur) || cur < 94) {{
                      bar.style.width = "94%";
                      bar.setAttribute("aria-valuenow", "94");
                    }}
                  }}
                  if (statusEl) {{
                    statusEl.textContent = "Finishing startup\u2026";
                  }}
                  setTimeout(poll, 2000);
                }}
              }} else {{
                okStreak = 0;
                confirming = false;
                setTimeout(poll, 2000);
              }}
            }}).catch(function () {{
              okStreak = 0;
              confirming = false;
              setTimeout(poll, 2000);
            }});
          }}

          updateUi();
          setInterval(updateUi, 500);
          setTimeout(poll, 2000);
        }})();
      </script>
    </body>
    </html>
    """
        return page.encode("utf-8")


    class WolHandler(http.server.BaseHTTPRequestHandler):
        def _send(self, code: int, content_type: str, body: bytes, send_body: bool, extra_headers: dict[str, str] | None = None) -> None:
            try:
                self.send_response(code)
                self.send_header("Content-Type", content_type)
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(body)))
                if extra_headers:
                    for k, v in extra_headers.items():
                        self.send_header(k, v)
                self.end_headers()
                if send_body:
                    self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def _client_ip(self) -> str:
            real_ip = self.headers.get("X-Real-IP", "").strip()
            if real_ip:
                return real_ip
            fwd = self.headers.get("X-Forwarded-For", "").split(",", 1)[0].strip()
            if fwd:
                return fwd
            return self.client_address[0]

        def _handle(self, send_body: bool) -> None:
            parsed = urlparse(self.path)
            path = parsed.path.rstrip("/")
            qs = parse_qs(parsed.query)
            ip, mac = load_config()

            if path in ("", "/health"):
                self._send(200, "text/plain", b"ok\n", send_body)
                return

            if path == "/status":
                port = parse_port(qs.get("port", ["80"])[0], 80)
                tcp_ok = tcp_open(ip, port, timeout=1.0)
                ready = http_ready(ip, port, timeout=1.0) if tcp_ok else False
                wake_info = get_last_wake_info()
                payload = json.dumps({
                    "host": ip,
                    "port": port,
                    "online": ready,
                    "tcp_open": tcp_ok,
                    "last_wake_service": wake_info["service"],
                    "last_wake_client_ip": wake_info["client_ip"],
                    "last_wake_endpoint": wake_info["endpoint"],
                    "last_wake_at": wake_info["at"],
                }).encode("utf-8") + b"\n"
                self._send(200, "application/json", payload, send_body)
                return

            if path == "/wake-async":
                if not mac:
                    self._send(503, "text/plain", b"unraid-wol not configured\n", send_body)
                    return
                service = qs.get("service", qs.get("name", ["api"]))[0]
                client_ip = self._client_ip()
                if not send_wol(mac, service=service, client_ip=client_ip, endpoint="/wake-async"):
                    self._send(503, "text/plain", b"invalid UNRAID_MAC\n", send_body)
                    return
                payload = json.dumps({"status": "waking", "host": ip, "service": service}).encode("utf-8") + b"\n"
                self._send(202, "application/json", payload, send_body)
                return

            if path == "/wake":
                if not mac:
                    self._send(503, "text/plain", b"unraid-wol not configured\n", send_body)
                    return

                port = parse_port(qs.get("port", ["80"])[0], 80)
                name = qs.get("name", ["Unraid"])[0]
                client_ip = self._client_ip()
                orig_uri = safe_redirect_uri(self.headers.get("X-Original-URI", "/"))
                orig_method = (self.headers.get("X-Original-Method") or self.command or "GET").upper()
                accept = self.headers.get("Accept", "").lower()
                is_html_nav = ("text/html" in accept) and (orig_method in ("GET", "HEAD"))
                retry_mode = self.headers.get("X-Wol-Retry-Mode", "").strip().lower()
                timeout_secs = HTML_WAIT_TIMEOUT if is_html_nav else WAIT_TIMEOUT

                if not send_wol(mac, service=name, client_ip=client_ip, endpoint="/wake"):
                    self._send(503, "text/plain", b"invalid UNRAID_MAC\n", send_body)
                    return

                deadline = time.monotonic() + timeout_secs
                ready = http_ready(ip, port, timeout=1.0, service_name=name)
                while not ready and time.monotonic() < deadline:
                    time.sleep(0.4)
                    ready = http_ready(ip, port, timeout=1.0, service_name=name)

                if ready:
                    if retry_mode == "internal":
                        self._send(
                            418,
                            "text/plain",
                            b"retry\n",
                            send_body,
                            {"X-Wol-Ready": "1"},
                        )
                    else:
                        self._send(
                            307,
                            "text/plain",
                            b"online\n",
                            send_body,
                            {"Location": orig_uri},
                        )
                    return

                if is_html_nav:
                    html_body = render_waking_html(name, ip, port)
                    self._send(503, "text/html; charset=utf-8", html_body, send_body, {"Retry-After": "3"})
                else:
                    json_body = json.dumps({"status": "waking", "service": name, "retry_after": 5}).encode("utf-8") + b"\n"
                    self._send(503, "application/json", json_body, send_body, {"Retry-After": "5"})
                return

            self._send(404, "text/plain", b"not found\n", send_body)

        def do_GET(self) -> None:
            self._handle(send_body=True)

        def do_HEAD(self) -> None:
            self._handle(send_body=False)

        def do_POST(self) -> None:
            self._handle(send_body=True)

        def do_PUT(self) -> None:
            self._handle(send_body=True)

        def do_PATCH(self) -> None:
            self._handle(send_body=True)

        def do_DELETE(self) -> None:
            self._handle(send_body=True)

        def do_OPTIONS(self) -> None:
            self._handle(send_body=True)

        def log_message(self, format: str, *args) -> None:
            pass


    if __name__ == "__main__":
        threading.Thread(target=mqtt_loop, daemon=True).start()
        threading.Thread(target=poll_loop, daemon=True).start()
        server = http.server.ThreadingHTTPServer(("0.0.0.0", LISTEN_PORT), WolHandler)
        server.serve_forever()
  '';
in
{
  options.services.unraid-wol-proxy = {
    enable = lib.mkEnableOption "HTTP Wake-on-LAN proxy helper for sleeping Unraid server";

    port = lib.mkOption {
      type = lib.types.port;
      default = 9198;
      description = "Local HTTP listen port for SWAG WoL fallback hooks.";
    };

    envFile = lib.mkOption {
      type = lib.types.str;
      default = "/persist/secrets/unraid-wol.env";
      description = "Path to env file defining UNRAID_IP and UNRAID_MAC.";
    };

    waitTimeout = lib.mkOption {
      type = lib.types.int;
      default = 28;
      description = "Seconds to hold non-HTML API /wake requests polling HTTP readiness before returning 503 JSON.";
    };

    htmlWaitTimeout = lib.mkOption {
      type = lib.types.int;
      default = 2;
      description = "Seconds to hold browser HTML /wake requests polling HTTP readiness before returning the waking splash page.";
    };

    mqttHost = lib.mkOption {
      type = lib.types.str;
      default = "192.168.1.9";
      description = "MQTT broker hostname/IP for publishing Unraid device discovery and state.";
    };

    mqttPort = lib.mkOption {
      type = lib.types.port;
      default = 1883;
      description = "MQTT broker port.";
    };

    vipIp = lib.mkOption {
      type = lib.types.str;
      default = "192.168.1.9";
      description = "Keepalived VIP address; only the node holding this IP publishes MQTT state and handles Wake button commands.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.unraid-wol-proxy = {
      description = "Unraid Wake-on-LAN proxy helper";
      after = [ "network.target" "persist.mount" ];
      wants = [ "persist.mount" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = "${wolProxy}";
        EnvironmentFile = [ "-${cfg.envFile}" ];
        User = "nobody";
        Restart = "always";
        RestartSec = "3s";
        MemoryMax = "32M";
        NoNewPrivileges = true;
      };
    };
  };
}
