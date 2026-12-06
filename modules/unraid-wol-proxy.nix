{ config, lib, pkgs, ... }:

let
  cfg = config.services.unraid-wol-proxy;

  wolProxy = pkgs.writers.writePython3 "unraid-wol-proxy" {
    flakeIgnore = [ "E501" ];
  } ''
    import html
    import http.server
    import json
    import os
    import socket
    import threading
    import time
    from urllib.parse import parse_qs, urlparse

    ENV_FILE = "${cfg.envFile}"
    LISTEN_PORT = ${toString cfg.port}
    WAIT_TIMEOUT = ${toString cfg.waitTimeout}

    _wol_lock = threading.Lock()
    _last_wol = 0.0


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


    def send_wol(mac: str) -> bool:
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


    def render_waking_html(service_name: str, host_ip: str, port: int) -> bytes:
        safe_name = html.escape(service_name or "Unraid")
        page = f"""<!doctype html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width,initial-scale=1">
      <meta http-equiv="refresh" content="5">
      <title>Waking {safe_name}...</title>
      <style>
        body {{
          margin: 0;
          min-height: 100vh;
          display: grid;
          place-items: center;
          background: #0f172a;
          color: #e2e8f0;
          font-family: system-ui, -apple-system, sans-serif;
        }}
        .card {{
          background: #1e293b;
          border: 1px solid #334155;
          border-radius: 12px;
          padding: 2rem 2.5rem;
          max-width: 420px;
          text-align: center;
          box-shadow: 0 12px 30px rgba(0, 0, 0, 0.35);
        }}
        h1 {{ font-size: 1.25rem; margin: 0 0 0.75rem; color: #38bdf8; }}
        p {{ margin: 0.4rem 0; color: #cbd5e1; font-size: 0.95rem; line-height: 1.5; }}
        .meta {{ margin-top: 1rem; font-size: 0.8rem; color: #94a3b8; }}
      </style>
    </head>
    <body>
      <div class="card">
        <h1>Waking up {safe_name}</h1>
        <p>Sent Wake-on-LAN packet to Unraid ({html.escape(host_ip)}:{port}).</p>
        <p>Waiting for service to come online — retrying automatically every 5 seconds...</p>
        <div class="meta">First wake from sleep takes ~5–15s (cold boot ~60–90s).</div>
      </div>
    </body>
    </html>
    """
        return page.encode("utf-8")


    class WolHandler(http.server.BaseHTTPRequestHandler):
        def _send(self, code: int, content_type: str, body: bytes, send_body: bool, extra_headers: dict[str, str] | None = None) -> None:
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
                payload = json.dumps({
                    "host": ip,
                    "port": port,
                    "online": tcp_open(ip, port, timeout=1.0),
                }).encode("utf-8") + b"\n"
                self._send(200, "application/json", payload, send_body)
                return

            if path == "/wake-async":
                if not mac:
                    self._send(503, "text/plain", b"unraid-wol not configured\n", send_body)
                    return
                if not send_wol(mac):
                    self._send(503, "text/plain", b"invalid UNRAID_MAC\n", send_body)
                    return
                payload = json.dumps({"status": "waking", "host": ip}).encode("utf-8") + b"\n"
                self._send(202, "application/json", payload, send_body)
                return

            if path == "/wake":
                if not mac:
                    self._send(503, "text/plain", b"unraid-wol not configured\n", send_body)
                    return

                port = parse_port(qs.get("port", ["80"])[0], 80)
                name = qs.get("name", ["Unraid"])[0]
                orig_uri = safe_redirect_uri(self.headers.get("X-Original-URI", "/"))

                if not send_wol(mac):
                    self._send(503, "text/plain", b"invalid UNRAID_MAC\n", send_body)
                    return

                deadline = time.monotonic() + WAIT_TIMEOUT
                ready = tcp_open(ip, port, timeout=1.0)
                while not ready and time.monotonic() < deadline:
                    time.sleep(0.5)
                    ready = tcp_open(ip, port, timeout=1.0)

                if ready:
                    self._send(
                        307,
                        "text/plain",
                        b"online\n",
                        send_body,
                        {"Location": orig_uri},
                    )
                    return

                accept = self.headers.get("Accept", "").lower()
                if "text/html" in accept:
                    html_body = render_waking_html(name, ip, port)
                    self._send(503, "text/html; charset=utf-8", html_body, send_body, {"Retry-After": "5"})
                else:
                    json_body = json.dumps({"status": "waking", "retry_after": 10}).encode("utf-8") + b"\n"
                    self._send(503, "application/json", json_body, send_body, {"Retry-After": "10"})
                return

            self._send(404, "text/plain", b"not found\n", send_body)

        def do_GET(self) -> None:
            self._handle(send_body=True)

        def do_HEAD(self) -> None:
            self._handle(send_body=False)

        def do_POST(self) -> None:
            self._handle(send_body=True)

        def log_message(self, format: str, *args) -> None:
            pass


    if __name__ == "__main__":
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
      description = "Seconds to hold /wake requests polling TCP before returning a splash page.";
    };

    nightlyWake = {
      enable = lib.mkEnableOption "Nightly Wake-on-LAN timer for Unraid maintenance and downloads";

      onCalendar = lib.mkOption {
        type = lib.types.str;
        default = "*-*-* 02:00:00";
        description = "Systemd OnCalendar schedule for waking Unraid.";
      };
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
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
    }

    (lib.mkIf cfg.nightlyWake.enable {
      systemd.services.unraid-nightly-wake = {
        description = "Send nightly Wake-on-LAN magic packet to Unraid";
        after = [ "unraid-wol-proxy.service" ];
        wants = [ "unraid-wol-proxy.service" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${pkgs.curl}/bin/curl -sf http://127.0.0.1:${toString cfg.port}/wake-async?name=Nightly";
        };
      };

      systemd.timers.unraid-nightly-wake = {
        description = "Nightly Wake-on-LAN timer for Unraid";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = cfg.nightlyWake.onCalendar;
          Persistent = false;
        };
      };
    })
  ]);
}
