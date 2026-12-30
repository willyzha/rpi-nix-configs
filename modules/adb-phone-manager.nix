{ config, lib, pkgs, ... }:

let
  cfg = config.services.adb-phone-manager;

  adbWatchdogScript = pkgs.writeScript "adb-phone-watchdog.py" ''
    #!${pkgs.python3}/bin/python3
    import json
    import os
    import re
    import socket
    import subprocess
    import sys
    import time
    from pathlib import Path

    ADB_BIN = "${pkgs.android-tools}/bin/adb"
    MOSQUITTO_PUB = "${pkgs.mosquitto}/bin/mosquitto_pub"
    PING_BIN = "${pkgs.iputils}/bin/ping"
    MQTT_ENV_FILE = "${cfg.mqttEnvFile}"
    KEY_DIR = "${cfg.keyDir}"
    WIFI_FAIL_THRESHOLD = ${toString cfg.wifiFailThreshold}
    WIFI_COOLDOWN_SEC = ${toString cfg.wifiCooldownSeconds}
    PODROID_FAIL_THRESHOLD = ${toString cfg.podroidFailThreshold}
    PODROID_COOLDOWN_SEC = ${toString cfg.podroidCooldownSeconds}
    CONFIG_VERSION = "${config.system.nixos.release}"

    STATUS_MAP = {
        "2": "Charging",
        "3": "Discharging",
        "4": "Not charging",
        "5": "Full",
    }

    KNOWN_PHONES = {
        "kir-pixel9-pro": {
            "node_id": "kir_pixel9_pro",
            "lan_ip": "192.168.1.15",
            "display_name": "Google Pixel 9 Pro",
            "model": "Google Pixel 9 Pro (Podroid AVF)",
            "manufacturer": "Google",
        },
        "kir-s26-ultra": {
            "node_id": "kir_s26_ultra",
            "lan_ip": "192.168.1.14",
            "display_name": "Samsung S26 Ultra",
            "model": "Samsung Galaxy S26 Ultra (Podroid)",
            "manufacturer": "Samsung",
        },
    }


    def run(cmd, timeout=15):
        env = os.environ.copy()
        env["ANDROID_USER_HOME"] = KEY_DIR
        env["HOME"] = "/root"
        return subprocess.run(
            cmd,
            env=env,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )


    def load_mqtt_env(path):
        cfg_env = {}
        p = Path(path)
        if not p.is_file():
            return cfg_env
        for raw in p.read_text(encoding="utf-8", errors="replace").splitlines():
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            if line.startswith("export "):
                line = line[7:].strip()
            k, v = line.split("=", 1)
            k = k.strip()
            v = v.strip()
            if len(v) >= 2 and ((v[0] == v[-1] == '"') or (v[0] == v[-1] == "'")):
                v = v[1:-1]
            cfg_env[k] = v
        return cfg_env


    def mqtt_publish(mqtt_cfg, topic, payload, retain=False):
        host = mqtt_cfg.get("MQTT_HOST", "").strip()
        if not host:
            return False
        port = mqtt_cfg.get("MQTT_PORT", "").strip() or "1883"
        cmd = [MOSQUITTO_PUB, "-h", host, "-p", port]
        user = mqtt_cfg.get("MQTT_USER", "").strip()
        password = mqtt_cfg.get("MQTT_PASS", "").strip()
        if user:
            cmd += ["-u", user]
            if password:
                cmd += ["-P", password]
        if retain:
            cmd.append("-r")
        cmd += ["-t", topic, "-m", payload]
        res = run(cmd, timeout=10)
        if res.returncode != 0:
            print(f"WARN: mosquitto_pub failed for {topic}: {res.stderr.strip()}", file=sys.stderr)
            return False
        return True


    def identify_phone(serial):
        mfr = run([ADB_BIN, "-s", serial, "shell", "getprop", "ro.product.manufacturer"]).stdout.strip().lower()
        model = run([ADB_BIN, "-s", serial, "shell", "getprop", "ro.product.model"]).stdout.strip().lower()
        if "google" in mfr or "pixel" in model:
            return "kir-pixel9-pro"
        if "samsung" in mfr or model.startswith("sm-"):
            return "kir-s26-ultra"
        return None


    def parse_battery(dumpsys_out):
        data = {
            "level": None,
            "temp_c": None,
            "voltage_v": None,
            "status": "Unknown",
            "power_source": "None",
        }
        ac_powered = False
        usb_powered = False
        wireless_powered = False
        for raw in dumpsys_out.splitlines():
            line = raw.strip()
            if line.startswith("level:"):
                try:
                    data["level"] = int(line.split(":", 1)[1].strip())
                except ValueError:
                    pass
            elif line.startswith("temperature:"):
                try:
                    data["temp_c"] = round(int(line.split(":", 1)[1].strip()) / 10.0, 1)
                except ValueError:
                    pass
            elif line.startswith("voltage:"):
                try:
                    data["voltage_v"] = round(int(line.split(":", 1)[1].strip()) / 1000.0, 3)
                except ValueError:
                    pass
            elif line.startswith("status:"):
                code = line.split(":", 1)[1].strip()
                data["status"] = STATUS_MAP.get(code, f"Unknown ({code})")
            elif line.startswith("AC powered:"):
                ac_powered = line.split(":", 1)[1].strip().lower() == "true"
            elif line.startswith("USB powered:"):
                usb_powered = line.split(":", 1)[1].strip().lower() == "true"
            elif line.startswith("Wireless powered:"):
                wireless_powered = line.split(":", 1)[1].strip().lower() == "true"

        sources = [name for name, active in (("AC", ac_powered), ("USB", usb_powered), ("Wireless", wireless_powered)) if active]
        if sources:
            data["power_source"] = "+".join(sources)
        return data


    def publish_phone_telemetry(mqtt_cfg, host_name, info, batt):
        if not mqtt_cfg.get("MQTT_HOST"):
            return
        node_id = info["node_id"]
        state_topic = f"rpi/{host_name}/phone_battery"
        device_obj = {
            "identifiers": [f"rpi_{host_name}"],
            "name": info["display_name"],
            "model": info["model"],
            "manufacturer": info["manufacturer"],
            "sw_version": f"NixOS {CONFIG_VERSION}",
        }

        discovery_defs = [
            (
                "sensor",
                "battery_level",
                {
                    "name": "Battery Level",
                    "unique_id": f"{node_id}_battery_level",
                    "state_topic": state_topic,
                    "value_template": "{{ value_json.level }}",
                    "unit_of_measurement": "%",
                    "device_class": "battery",
                    "state_class": "measurement",
                    "expire_after": 900,
                    "device": device_obj,
                },
            ),
            (
                "sensor",
                "battery_temp",
                {
                    "name": "Battery Temperature",
                    "unique_id": f"{node_id}_battery_temp",
                    "state_topic": state_topic,
                    "value_template": "{{ value_json.temp_c }}",
                    "unit_of_measurement": "°C",
                    "device_class": "temperature",
                    "state_class": "measurement",
                    "expire_after": 900,
                    "device": device_obj,
                },
            ),
            (
                "sensor",
                "battery_voltage",
                {
                    "name": "Battery Voltage",
                    "unique_id": f"{node_id}_battery_voltage",
                    "state_topic": state_topic,
                    "value_template": "{{ value_json.voltage_v }}",
                    "unit_of_measurement": "V",
                    "device_class": "voltage",
                    "state_class": "measurement",
                    "expire_after": 900,
                    "device": device_obj,
                },
            ),
            (
                "sensor",
                "battery_status",
                {
                    "name": "Battery Status",
                    "unique_id": f"{node_id}_battery_status",
                    "state_topic": state_topic,
                    "value_template": "{{ value_json.status }}",
                    "icon": "mdi:battery-charging",
                    "expire_after": 900,
                    "device": device_obj,
                },
            ),
            (
                "binary_sensor",
                "usb_adb",
                {
                    "name": "USB ADB Link",
                    "unique_id": f"{node_id}_usb_adb",
                    "state_topic": state_topic,
                    "value_template": "{{ value_json.usb_adb }}",
                    "device_class": "connectivity",
                    "payload_on": "ON",
                    "payload_off": "OFF",
                    "expire_after": 900,
                    "device": device_obj,
                },
            ),
            (
                "binary_sensor",
                "podroid_service",
                {
                    "name": "Podroid Host Service",
                    "unique_id": f"{node_id}_podroid_service",
                    "state_topic": state_topic,
                    "value_template": "{{ value_json.podroid_service }}",
                    "device_class": "running",
                    "payload_on": "ON",
                    "payload_off": "OFF",
                    "expire_after": 900,
                    "device": device_obj,
                },
            ),
        ]

        # Always re-publish retained discovery configs on every run so broker restarts
        # or Keepalived VIP failovers self-heal automatically (no stale /run marker).
        for comp, obj_id, payload in discovery_defs:
            topic = f"homeassistant/{comp}/{node_id}/{obj_id}/config"
            if not mqtt_publish(mqtt_cfg, topic, json.dumps(payload), retain=True):
                return

        # Give Home Assistant a moment to subscribe after a broker wipe/failover
        # before sending the non-retained state payload.
        time.sleep(1)

        state_payload = {
            "level": batt["level"],
            "temp_c": batt["temp_c"],
            "voltage_v": batt["voltage_v"],
            "status": batt["status"],
            "power_source": batt["power_source"],
            "usb_adb": "ON",
            "podroid_service": "ON" if batt.get("podroid_running") else "OFF",
        }
        mqtt_publish(mqtt_cfg, state_topic, json.dumps(state_payload), retain=False)


    def check_podroid_service(serial):
        res = run([ADB_BIN, "-s", serial, "shell", "dumpsys", "activity", "services", "com.excp.podroid"], timeout=10)
        if res.returncode != 0:
            return False
        out = res.stdout
        return "PodroidService" in out and "isForeground=true" in out


    def tcp_port_open(host, port, timeout=3):
        try:
            with socket.create_connection((host, port), timeout=timeout):
                return True
        except OSError:
            return False


    def record_failure_and_check_cooldown(kind, host_name, threshold, cooldown_sec):
        fail_file = Path(f"/run/adb-{kind}-fail-{host_name}")
        cooldown_file = Path(f"/run/adb-{kind}-cooldown-{host_name}")

        fails = 0
        if fail_file.is_file():
            try:
                fails = int(fail_file.read_text(encoding="utf-8").strip())
            except ValueError:
                fails = 0
        fails += 1
        fail_file.write_text(str(fails), encoding="utf-8")
        print(f"WARN: {host_name} failed {kind} check ({fails}/{threshold})")

        if fails < threshold:
            return False

        now = int(time.time())
        last_recovery = 0
        if cooldown_file.is_file():
            try:
                last_recovery = int(cooldown_file.read_text(encoding="utf-8").strip())
            except ValueError:
                last_recovery = 0
        if now - last_recovery < cooldown_sec:
            remaining = cooldown_sec - (now - last_recovery)
            print(f"INFO: {host_name} {kind} recovery in cooldown ({remaining}s remaining)")
            return False

        fail_file.write_text("0", encoding="utf-8")
        cooldown_file.write_text(str(now), encoding="utf-8")
        return True


    def clear_failure(kind, host_name):
        Path(f"/run/adb-{kind}-fail-{host_name}").write_text("0", encoding="utf-8")


    def check_and_recover_wifi(serial, host_name, lan_ip):
        ping_res = run([PING_BIN, "-c", "2", "-W", "2", lan_ip], timeout=8)
        if ping_res.returncode == 0:
            clear_failure("wifi", host_name)
            return

        if not record_failure_and_check_cooldown("wifi", host_name, WIFI_FAIL_THRESHOLD, WIFI_COOLDOWN_SEC):
            return

        print(f"WARN: Recovering {host_name} Wi-Fi over USB ADB (svc wifi disable/enable)...")
        run([ADB_BIN, "-s", serial, "shell", "svc", "wifi", "disable"], timeout=10)
        time.sleep(3)
        run([ADB_BIN, "-s", serial, "shell", "svc", "wifi", "enable"], timeout=10)


    def check_and_recover_podroid(serial, host_name, lan_ip, podroid_running, ssh_port=2222):
        if tcp_port_open(lan_ip, ssh_port) or podroid_running:
            clear_failure("podroid", host_name)
            return

        if not record_failure_and_check_cooldown("podroid", host_name, PODROID_FAIL_THRESHOLD, PODROID_COOLDOWN_SEC):
            return

        print(f"WARN: Starting Podroid VM on {host_name} over USB ADB (com.excp.podroid.action.START_VM)...")
        run([ADB_BIN, "-s", serial, "shell", "input", "keyevent", "KEYCODE_WAKEUP"], timeout=10)
        run([ADB_BIN, "-s", serial, "shell", "wm", "dismiss-keyguard"], timeout=10)
        time.sleep(1)
        run(
            [ADB_BIN, "-s", serial, "shell", "am", "start", "-a", "com.excp.podroid.action.START_VM", "-n", "com.excp.podroid/.MainActivity"],
            timeout=15,
        )


    def main():
        mqtt_cfg = load_mqtt_env(MQTT_ENV_FILE)
        devs_res = run([ADB_BIN, "devices"], timeout=10)
        if devs_res.returncode != 0:
            print(f"WARN: adb devices failed: {devs_res.stderr.strip()}", file=sys.stderr)
            return 0

        for line in devs_res.stdout.splitlines()[1:]:
            line = line.strip()
            if not line:
                continue
            parts = re.split(r"\s+", line)
            if len(parts) < 2:
                continue
            serial, state = parts[0], parts[1]
            if state != "device":
                print(f"INFO: USB ADB device detected in state '{state}' (awaiting authorization or offline)")
                continue

            host_name = identify_phone(serial)
            if not host_name or host_name not in KNOWN_PHONES:
                print("INFO: Ignoring unrecognized authorized ADB device")
                continue

            info = KNOWN_PHONES[host_name]
            batt_out = run([ADB_BIN, "-s", serial, "shell", "dumpsys", "battery"], timeout=10).stdout
            batt = parse_battery(batt_out)
            podroid_running = check_podroid_service(serial)
            batt["podroid_running"] = podroid_running
            print(
                f"OK: {host_name} adb=ON podroid={'ON' if podroid_running else 'OFF'} "
                f"level={batt['level']}% temp={batt['temp_c']}C "
                f"voltage={batt['voltage_v']}V status={batt['status']} source={batt['power_source']}"
            )
            publish_phone_telemetry(mqtt_cfg, host_name, info, batt)
            check_and_recover_wifi(serial, host_name, info["lan_ip"])
            check_and_recover_podroid(serial, host_name, info["lan_ip"], podroid_running)

        return 0


    if __name__ == "__main__":
        sys.exit(main())
  '';
in
{
  options.services.adb-phone-manager = {
    enable = lib.mkEnableOption "USB ADB server, battery MQTT telemetry, and Wi-Fi watchdog for attached Android nodes";

    keyDir = lib.mkOption {
      type = lib.types.str;
      default = "/persist/secrets/adb";
      description = "Persistent directory storing ADB RSA keys so phone authorization survives Pi reboots.";
    };

    mqttEnvFile = lib.mkOption {
      type = lib.types.str;
      default = "/persist/secrets/mqtt.env";
      description = "Environment file containing MQTT broker credentials.";
    };

    interval = lib.mkOption {
      type = lib.types.str;
      default = "5m";
      description = "How often adb-phone-watchdog polls attached phones and checks Wi-Fi reachability.";
    };

    wifiFailThreshold = lib.mkOption {
      type = lib.types.int;
      default = 2;
      description = "Consecutive ping failures before toggling Wi-Fi on a phone over USB ADB.";
    };

    wifiCooldownSeconds = lib.mkOption {
      type = lib.types.int;
      default = 1800;
      description = "Minimum seconds between Wi-Fi recovery toggles for the same phone.";
    };

    podroidFailThreshold = lib.mkOption {
      type = lib.types.int;
      default = 2;
      description = "Consecutive failed Podroid checks before launching START_VM over USB ADB.";
    };

    podroidCooldownSeconds = lib.mkOption {
      type = lib.types.int;
      default = 900;
      description = "Minimum seconds between Podroid auto-start attempts for the same phone.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ pkgs.android-tools ];
    environment.variables.ANDROID_USER_HOME = cfg.keyDir;

    systemd.tmpfiles.rules = [
      "d ${cfg.keyDir} 0700 root root -"
      "L+ /root/.android - - - - ${cfg.keyDir}"
    ];

    systemd.services.adb-server = {
      description = "Persistent USB ADB daemon for attached Android homelab nodes";
      after = [ "local-fs.target" "persist.mount" ];
      wants = [ "persist.mount" ];
      wantedBy = [ "multi-user.target" ];
      environment = {
        ANDROID_USER_HOME = cfg.keyDir;
        HOME = "/root";
      };
      serviceConfig = {
        ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p -m 0700 ${cfg.keyDir}";
        ExecStart = "${pkgs.android-tools}/bin/adb -P 5037 nodaemon server";
        Restart = "always";
        RestartSec = "5s";
        MemoryMax = "48M";
      };
    };

    systemd.services.adb-phone-watchdog = {
      description = "Publish USB ADB phone battery telemetry to MQTT and recover dropped Wi-Fi";
      after = [ "adb-server.service" "network-online.target" ];
      wants = [ "adb-server.service" "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = adbWatchdogScript;
        MemoryMax = "48M";
      };
    };

    systemd.timers.adb-phone-watchdog = {
      description = "Periodic USB ADB phone battery telemetry and Wi-Fi watchdog timer";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2m";
        OnUnitActiveSec = cfg.interval;
      };
    };
  };
}
