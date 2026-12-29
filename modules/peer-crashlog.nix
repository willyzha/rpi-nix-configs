{ config, lib, pkgs, ... }:

let
  cfg = config.services.peer-crashlog;
  localHost = config.networking.hostName;

  senderScript = pkgs.writeScript "peer-crashlog-sender.py" ''
    #!${pkgs.python3}/bin/python3
    import errno
    import os
    import re
    import select
    import socket
    import subprocess
    import threading
    import time
    from pathlib import Path

    LOCAL_HOST = os.environ["LOCAL_HOST"]
    PEER_HOST = os.environ["PEER_HOST"]
    PEER_PORT = int(os.environ["PEER_PORT"])
    JOURNALCTL_BIN = "${pkgs.systemd}/bin/journalctl"

    MAX_PACKET_BYTES = 1400
    HEARTBEAT_INTERVAL_SEC = 60

    KMSG_INTEREST_RE = re.compile(
        r"(watchdog|under-voltage|throttl|smsc95xx|dwc_otg|mmc0|ext4|oom|killed process|reboot|hung_task|soft lockup|rcu)",
        re.IGNORECASE,
    )

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)


    def send_line(src: str, msg: str) -> None:
        clean = msg.replace("\r", " ").replace("\n", " ").strip()
        if not clean:
            return
        prefix = f"[{LOCAL_HOST}] [{src}] "
        payload = (prefix + clean).encode("utf-8", errors="replace")
        if len(payload) > MAX_PACKET_BYTES:
            payload = payload[: MAX_PACKET_BYTES - 3] + b"..."
        try:
            sock.sendto(payload, (PEER_HOST, PEER_PORT))
        except OSError:
            pass


    def find_rpi_volt_alarm_path() -> Path | None:
        base = Path("/sys/class/hwmon")
        if not base.is_dir():
            return None
        for name_file in base.glob("hwmon*/name"):
            try:
                if name_file.read_text(encoding="utf-8").strip() == "rpi_volt":
                    alarm_file = name_file.parent / "in0_lcrit_alarm"
                    if alarm_file.is_file():
                        return alarm_file
            except OSError:
                continue
        return None


    def read_meta_heartbeat() -> tuple[str, bool]:
        load = "unknown"
        try:
            parts = Path("/proc/loadavg").read_text(encoding="utf-8").split()
            if len(parts) >= 3:
                load = f"{parts[0]},{parts[1]},{parts[2]}"
        except OSError:
            pass

        mem_avail_mb = "unknown"
        swap_used_mb = "unknown"
        try:
            info = {}
            for line in Path("/proc/meminfo").read_text(encoding="utf-8").splitlines():
                if ":" in line:
                    k, v = line.split(":", 1)
                    nums = v.strip().split()
                    if nums and nums[0].isdigit():
                        info[k] = int(nums[0])
            if "MemAvailable" in info:
                mem_avail_mb = f"{info['MemAvailable'] // 1024}"
            if "SwapTotal" in info and "SwapFree" in info:
                swap_used_mb = f"{(info['SwapTotal'] - info['SwapFree']) // 1024}"
        except OSError:
            pass

        temp_c = "unknown"
        try:
            raw_t = Path("/sys/class/thermal/thermal_zone0/temp").read_text(encoding="utf-8").strip()
            temp_c = f"{int(raw_t) / 1000.0:.1f}"
        except (OSError, ValueError):
            pass

        volt_alarm = "unknown"
        is_crit = False
        alarm_path = find_rpi_volt_alarm_path()
        if alarm_path is not None:
            try:
                val = alarm_path.read_text(encoding="utf-8").strip()
                volt_alarm = val
                is_crit = val == "1"
            except OSError:
                pass

        msg = (
            f"heartbeat load={load} mem_avail_mb={mem_avail_mb} "
            f"swap_used_mb={swap_used_mb} temp_c={temp_c} rpi_volt_alarm={volt_alarm}"
        )
        if is_crit:
            msg = "CRITICAL " + msg
        return msg, is_crit


    def kmsg_thread() -> None:
        while True:
            fd = None
            try:
                fd = os.open("/dev/kmsg", os.O_RDONLY | os.O_NONBLOCK)
                os.lseek(fd, 0, os.SEEK_END)
                while True:
                    ready, _, _ = select.select([fd], [], [], 5.0)
                    if not ready:
                        continue
                    try:
                        raw = os.read(fd, 8192)
                    except OSError as exc:
                        if exc.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                            continue
                        if exc.errno == errno.EPIPE:
                            # Ring buffer overrun; continue reading next available record.
                            continue
                        raise
                    if not raw:
                        continue
                    text = raw.decode("utf-8", errors="replace")
                    if ";" not in text:
                        continue
                    header, message = text.split(";", 1)
                    # Header format: prio,seq,timestamp,flags[,caller]
                    prio_field = header.split(",", 1)[0]
                    try:
                        level = int(prio_field) & 0x7
                    except ValueError:
                        level = 6
                    if level <= 4 or KMSG_INTEREST_RE.search(message):
                        send_line("kmsg", f"p{level}: {message}")
            except Exception as exc:
                send_line("meta", f"kmsg_reader_error={exc}")
                time.sleep(5)
            finally:
                if fd is not None:
                    try:
                        os.close(fd)
                    except OSError:
                        pass


    def journal_thread() -> None:
        cmd = [
            JOURNALCTL_BIN,
            "-f",
            "-n",
            "0",
            "-p",
            "warning",
            "--no-pager",
            "-o",
            "short-iso",
        ]
        while True:
            proc = None
            try:
                proc = subprocess.Popen(
                    cmd,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL,
                    text=True,
                    errors="replace",
                )
                assert proc.stdout is not None
                for line in proc.stdout:
                    low = line.lower()
                    if "peer-crashlog-sender" in low or "peer-crashlog-receiver" in low:
                        continue
                    send_line("journal", line)
            except Exception as exc:
                send_line("meta", f"journal_reader_error={exc}")
            finally:
                if proc is not None:
                    try:
                        proc.terminate()
                        proc.wait(timeout=2)
                    except Exception:
                        try:
                            proc.kill()
                        except Exception:
                            pass
            time.sleep(5)


    def main() -> None:
        send_line("meta", "sender_started")
        threading.Thread(target=kmsg_thread, daemon=True).start()
        threading.Thread(target=journal_thread, daemon=True).start()

        while True:
            hb, _ = read_meta_heartbeat()
            send_line("meta", hb)
            time.sleep(HEARTBEAT_INTERVAL_SEC)


    if __name__ == "__main__":
        main()
  '';

  receiverScript = pkgs.writeScript "peer-crashlog-receiver.py" ''
    #!${pkgs.python3}/bin/python3
    import collections
    import datetime
    import os
    import re
    import select
    import socket
    import time
    from pathlib import Path

    PEER_HOST = os.environ["PEER_HOST"]
    PEER_NAME = os.environ["PEER_NAME"]
    LISTEN_PORT = int(os.environ["LISTEN_PORT"])

    RAM_LOG_DIR = Path("/run/peer-crashlogs")
    RAM_LOG_FILE = RAM_LOG_DIR / f"{PEER_NAME}.log"
    RAM_LOG_ROTATED = RAM_LOG_DIR / f"{PEER_NAME}.log.1"
    MAX_RAM_LOG_BYTES = 1024 * 1024  # 1 MiB (+ 1 MiB rotated = 2 MiB max RAM)

    PERSIST_DIR = Path("/persist-raw/crashlogs")
    SNAPSHOT_FILE = PERSIST_DIR / f"{PEER_NAME}-last-crash.log"
    SNAPSHOT_TMP = PERSIST_DIR / f".{PEER_NAME}-last-crash.log.tmp"
    SNAPSHOT_RATE_LIMIT_SEC = 60
    SILENCE_TIMEOUT_SEC = 120

    RING_LINES = 200

    CRASH_RE = re.compile(
        r"(panic|oops|BUG:|hung_task|soft lockup|RCU|Out of memory|Killed process|"
        r"earlyoom|Under-voltage|rpi_volt_alarm=1|I/O error|watchdog|"
        r"rebooting to recover|CRITICAL)",
        re.IGNORECASE,
    )


    def write_ram_log(line: str) -> None:
        RAM_LOG_DIR.mkdir(parents=True, exist_ok=True)
        try:
            if RAM_LOG_FILE.exists() and RAM_LOG_FILE.stat().st_size >= MAX_RAM_LOG_BYTES:
                os.replace(RAM_LOG_FILE, RAM_LOG_ROTATED)
        except OSError:
            pass
        with RAM_LOG_FILE.open("a", encoding="utf-8", errors="replace") as f:
            f.write(line + "\n")


    def write_snapshot(reason: str, ring: collections.deque[str]) -> None:
        try:
            PERSIST_DIR.mkdir(parents=True, exist_ok=True)
            ts = datetime.datetime.now().astimezone().isoformat(timespec="seconds")
            content = [f"=== SNAPSHOT {ts} peer={PEER_NAME} ({PEER_HOST}) reason={reason} ==="]
            content.extend(ring)
            content.append("=== END SNAPSHOT ===")
            data = "\n".join(content) + "\n"
            with SNAPSHOT_TMP.open("w", encoding="utf-8", errors="replace") as f:
                f.write(data)
                f.flush()
                os.fsync(f.fileno())
            os.replace(SNAPSHOT_TMP, SNAPSHOT_FILE)
        except OSError as exc:
            write_ram_log(f"[receiver] failed to write snapshot: {exc}")


    def main() -> None:
        RAM_LOG_DIR.mkdir(parents=True, exist_ok=True)
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind(("0.0.0.0", LISTEN_PORT))
        sock.setblocking(False)

        ring: collections.deque[str] = collections.deque(maxlen=RING_LINES)
        last_packet_time: float | None = None
        last_snapshot_time = 0.0
        silence_snapshotted = False

        while True:
            ready, _, _ = select.select([sock], [], [], 10.0)
            now = time.monotonic()

            if ready:
                try:
                    data, addr = sock.recvfrom(4096)
                except OSError:
                    continue
                if addr[0] != PEER_HOST:
                    continue

                msg = data.decode("utf-8", errors="replace").replace("\r", " ").replace("\n", " ").strip()
                if not msg:
                    continue

                ts = datetime.datetime.now().astimezone().isoformat(timespec="seconds")
                entry = f"{ts} {msg}"
                ring.append(entry)
                write_ram_log(entry)

                last_packet_time = now
                silence_snapshotted = False

                if CRASH_RE.search(msg) and (now - last_snapshot_time) >= SNAPSHOT_RATE_LIMIT_SEC:
                    write_snapshot("CRASH_PATTERN", ring)
                    last_snapshot_time = now
            else:
                if (
                    last_packet_time is not None
                    and not silence_snapshotted
                    and (now - last_packet_time) >= SILENCE_TIMEOUT_SEC
                ):
                    ts = datetime.datetime.now().astimezone().isoformat(timespec="seconds")
                    entry = f"{ts} [receiver] peer {PEER_NAME} ({PEER_HOST}) silent for >= {SILENCE_TIMEOUT_SEC}s"
                    ring.append(entry)
                    write_ram_log(entry)
                    write_snapshot(f"PEER_SILENT_{SILENCE_TIMEOUT_SEC}S", ring)
                    silence_snapshotted = True
                    last_snapshot_time = now


    if __name__ == "__main__":
        main()
  '';
in
{
  options.services.peer-crashlog = {
    enable = lib.mkEnableOption "Bidirectional UDP kernel/journal crash log capture between peer Pis";

    peerHost = lib.mkOption {
      type = lib.types.str;
      description = "IPv4 address of the peer Raspberry Pi.";
    };

    peerName = lib.mkOption {
      type = lib.types.str;
      description = "Hostname label for the peer Raspberry Pi log files.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 6666;
      description = "UDP port used for peer crash-log streaming.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.peer-crashlog-sender = {
      description = "Peer Crash Log UDP Sender (${localHost} -> ${cfg.peerName})";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      environment = {
        LOCAL_HOST = localHost;
        PEER_HOST = cfg.peerHost;
        PEER_PORT = toString cfg.port;
      };
      serviceConfig = {
        Type = "simple";
        ExecStart = senderScript;
        Restart = "always";
        RestartSec = "5s";
        MemoryMax = "32M";
      };
    };

    systemd.services.peer-crashlog-receiver = {
      description = "Peer Crash Log UDP Receiver (${cfg.peerName} -> ${localHost})";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      environment = {
        PEER_HOST = cfg.peerHost;
        PEER_NAME = cfg.peerName;
        LISTEN_PORT = toString cfg.port;
      };
      serviceConfig = {
        Type = "simple";
        ExecStart = receiverScript;
        Restart = "always";
        RestartSec = "5s";
        MemoryMax = "32M";
      };
    };
  };
}
