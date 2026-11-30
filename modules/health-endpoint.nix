{ config, lib, pkgs, ... }:

let
  healthServer = pkgs.writers.writePython3 "rpi-health-endpoint" {
    flakeIgnore = [ "E501" ];
  } ''
    import http.server
    import re
    import socket
    import subprocess
    from urllib.parse import urlparse

    SYSTEMCTL = "${pkgs.systemd}/bin/systemctl"
    UNIT_RE = re.compile(r"^[A-Za-z0-9._@-]{1,64}$")


    def check_unit(name: str) -> tuple[bool, str]:
        if not UNIT_RE.fullmatch(name):
            return False, "invalid unit"
        active = subprocess.run(
            [SYSTEMCTL, "is-active", "--quiet", name],
            timeout=5,
            check=False,
        ).returncode == 0
        if not active:
            return False, f"{name}: inactive"
        if name.endswith(".timer"):
            svc = name[:-6] + ".service"
            failed = subprocess.run(
                [SYSTEMCTL, "is-failed", "--quiet", svc],
                timeout=5,
                check=False,
            ).returncode == 0
            if failed:
                return False, f"{svc}: failed"
        return True, f"{name}: active"


    def check_tcp(port_str: str) -> tuple[bool, str]:
        if not port_str.isdigit():
            return False, "invalid port"
        port = int(port_str)
        if not (1 <= port <= 65535):
            return False, "port out of range"
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=2):
                return True, f"tcp:{port}: open"
        except OSError:
            return False, f"tcp:{port}: closed"


    class HealthHandler(http.server.BaseHTTPRequestHandler):
        def _respond(self, send_body: bool) -> None:
            path = urlparse(self.path).path.rstrip("/")
            if path.startswith("/unit/"):
                ok, msg = check_unit(path[len("/unit/"):])
            elif path.startswith("/tcp/"):
                ok, msg = check_tcp(path[len("/tcp/"):])
            elif path in ("", "/health"):
                ok, msg = True, "ok"
            else:
                self.send_response(404)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", "9")
                self.end_headers()
                if send_body:
                    self.wfile.write(b"not found")
                return

            body = (msg + "\n").encode("utf-8")
            self.send_response(200 if ok else 503)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if send_body:
                self.wfile.write(body)

        def do_GET(self) -> None:
            self._respond(send_body=True)

        def do_HEAD(self) -> None:
            self._respond(send_body=False)

        def log_message(self, format: str, *args) -> None:
            pass


    if __name__ == "__main__":
        server = http.server.ThreadingHTTPServer(("0.0.0.0", 9199), HealthHandler)
        server.serve_forever()
  '';
in
{
  systemd.services.rpi-health-endpoint = {
    description = "Lightweight HTTP health check endpoint for Homepage status indicators";
    after = [ "network.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = "${healthServer}";
      User = "nobody";
      Restart = "always";
      RestartSec = "3s";
      MemoryMax = "32M";
      NoNewPrivileges = true;
    };
  };
}
