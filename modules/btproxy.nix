{ config, lib, pkgs, ... }:

let
  cfg = config.services.btproxy;

  btproxySources = {
    "aarch64-linux" = {
      url = "https://github.com/yuzi-co/btproxy/releases/download/v0.9.2/btproxy-linux-arm64.tar.gz";
      sha256 = "288beb94ad8476a2baa576e463af1cc03979eff7a415aaf584aff5401d59c4f2";
    };
    "x86_64-linux" = {
      url = "https://github.com/yuzi-co/btproxy/releases/download/v0.9.2/btproxy-linux-amd64.tar.gz";
      sha256 = "b46634539812d7c15519556458f54276750483f147528dda8168120092fe2c85";
    };
  };

  sourceInfo = btproxySources.${pkgs.stdenv.hostPlatform.system} or (throw "Unsupported system for btproxy: ${pkgs.stdenv.hostPlatform.system}");

  btproxyPkg = pkgs.stdenvNoCC.mkDerivation {
    pname = "btproxy";
    version = "0.9.2";
    src = pkgs.fetchurl {
      inherit (sourceInfo) url sha256;
    };
    sourceRoot = ".";
    dontBuild = true;
    dontFixup = true;
    installPhase = ''
      install -Dm755 btproxy "$out/bin/btproxy"
    '';
  };

  startScript = pkgs.writeShellScript "btproxy-start" ''
    set -euo pipefail
    export PATH="${lib.makeBinPath [ pkgs.coreutils ]}:$PATH"

    mkdir -p "${cfg.bondDir}"
    chmod 700 "${cfg.bondDir}"

    date +%s > /run/btproxy-last-start

    ADAPTER=""
    ADAPTER_PATH=""

    if [ "${lib.boolToString cfg.preferUsb}" = "true" ]; then
      for _ in $(seq 1 15); do
        for h in /sys/class/bluetooth/hci*; do
          [ -e "$h" ] || continue
          resolved=$(readlink -f "$h" 2>/dev/null || true)
          case "$resolved" in
            */usb*)
              ADAPTER=$(basename "$h")
              ADAPTER_PATH="$resolved"
              break 2
              ;;
          esac
        done
        sleep 1
      done
    fi

    if [ -z "$ADAPTER" ]; then
      for h in /sys/class/bluetooth/hci*; do
        [ -e "$h" ] || continue
        ADAPTER=$(basename "$h")
        ADAPTER_PATH=$(readlink -f "$h" 2>/dev/null || true)
        break
      done
    fi

    if [ -z "$ADAPTER" ]; then
      echo "ERROR: No Bluetooth HCI adapter found under /sys/class/bluetooth" >&2
      exit 1
    fi

    case "$ADAPTER_PATH" in
      */usb*)
        dir="$ADAPTER_PATH"
        while [ -n "$dir" ] && [ "$dir" != "/" ]; do
          if [ -f "$dir/idVendor" ] && [ -e "$dir/authorized" ]; then
            printf '%s\n' "$dir" > /run/btproxy-usb-dev
            if [ -w "$dir/power/control" ]; then
              echo on > "$dir/power/control" || true
            fi
            break
          fi
          dir=$(dirname "$dir")
        done
        ;;
    esac

    echo "Starting btproxy on adapter $ADAPTER ($ADAPTER_PATH)"

    exec ${btproxyPkg}/bin/btproxy \
      -name "${cfg.name}" \
      -friendly-name "${cfg.friendlyName}" \
      -listen ":${toString cfg.listenPort}" \
      -backend kernel \
      -adapter "$ADAPTER" \
      -bond-dir "${cfg.bondDir}" \
      -connections ${toString cfg.connections} \
      -scan-mode "${cfg.scanMode}" \
      -mdns=${lib.boolToString cfg.mdns} \
      ${lib.optionalString (cfg.mdns && cfg.mdnsInterface != "") ''-mdns-iface "${cfg.mdnsInterface}"''} \
      -usb-reset=${lib.boolToString cfg.usbReset}
  '';

  rebindScript = pkgs.writeShellScript "btproxy-rebind" ''
    set -euo pipefail
    NEW_DEV="$1"
    case "$NEW_DEV" in
      hci[0-9]|hci[0-9][0-9]) ;;
      *) exit 0 ;;
    esac
    PID=$(${pkgs.systemd}/bin/systemctl show -p MainPID --value btproxy.service 2>/dev/null || echo 0)
    if [ -n "$PID" ] && [ "$PID" -gt 1 ] && [ -r "/proc/$PID/cmdline" ]; then
      CMDLINE=$(${pkgs.coreutils}/bin/tr '\0' ' ' < "/proc/$PID/cmdline" || true)
      case " $CMDLINE " in
        *" $NEW_DEV "*)
          # Already bound to this adapter; nothing to do
          exit 0
          ;;
      esac
      # Allow USB BT firmware (e.g. RTL8761BU) ~2s to finish loading before rebinding
      ${pkgs.coreutils}/bin/sleep 2
      ${pkgs.systemd}/bin/systemctl try-restart --no-block btproxy.service || true
    fi
  '';

  recoverScript = pkgs.writeShellScript "btproxy-recover" ''
    set -euo pipefail
    export PATH="${lib.makeBinPath [ pkgs.coreutils ]}:$PATH"

    if [ "''${SERVICE_RESULT:-}" = "success" ]; then
      rm -f /run/btproxy-fail-count
      exit 0
    fi

    NOW=$(date +%s)
    LAST_START=$(cat /run/btproxy-last-start 2>/dev/null || echo 0)
    PREV_COUNT=$(cat /run/btproxy-fail-count 2>/dev/null || echo 0)
    case "$LAST_START" in ""|*[!0-9]*) LAST_START=0 ;; esac
    case "$PREV_COUNT" in ""|*[!0-9]*) PREV_COUNT=0 ;; esac

    if [ $((NOW - LAST_START)) -ge 60 ]; then
      COUNT=1
    else
      COUNT=$((PREV_COUNT + 1))
    fi
    printf '%s\n' "$COUNT" > /run/btproxy-fail-count

    if [ "$COUNT" -ge 2 ] && [ $((COUNT % 2)) -eq 0 ]; then
      USB_DEV=$(cat /run/btproxy-usb-dev 2>/dev/null || true)
      if [ -z "$USB_DEV" ] || [ ! -d "$USB_DEV" ]; then
        USB_DEV=""
        for h in /sys/class/bluetooth/hci*; do
          [ -e "$h" ] || continue
          dir=$(readlink -f "$h" 2>/dev/null || true)
          case "$dir" in
            */usb*)
              while [ -n "$dir" ] && [ "$dir" != "/" ]; do
                if [ -f "$dir/idVendor" ] && [ -e "$dir/authorized" ]; then
                  USB_DEV="$dir"
                  break 2
                fi
                dir=$(dirname "$dir")
              done
              ;;
          esac
        done
      fi

      if [ -n "$USB_DEV" ] && [ -w "$USB_DEV/authorized" ]; then
        echo "btproxy failed $COUNT times in rapid succession; resetting USB Bluetooth adapter at $USB_DEV" >&2
        echo 0 > "$USB_DEV/authorized" || true
        sleep 2
        echo 1 > "$USB_DEV/authorized" || true
        sleep 3
        if [ -w "$USB_DEV/power/control" ]; then
          echo on > "$USB_DEV/power/control" || true
        fi
      fi
    fi
  '';
in
{
  options.services.btproxy = {
    enable = lib.mkEnableOption "ESPHome-compatible Bluetooth proxy (yuzi-co/btproxy)";

    name = lib.mkOption {
      type = lib.types.str;
      default = "btproxy-${config.networking.hostName}";
      description = "ESPHome node name advertised to Home Assistant.";
    };

    friendlyName = lib.mkOption {
      type = lib.types.str;
      default = "${config.networking.hostName} BT Proxy";
      description = "Friendly name displayed in Home Assistant.";
    };

    listenPort = lib.mkOption {
      type = lib.types.port;
      default = 6053;
      description = "ESPHome native API TCP port.";
    };

    mdns = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Advertise the ESPHome proxy over mDNS.";
    };

    mdnsInterface = lib.mkOption {
      type = lib.types.str;
      default = "eth0";
      description = "Network interface for mDNS advertisement (empty auto-selects non-tunnel interfaces).";
    };

    preferUsb = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Prefer USB Bluetooth dongles (*/usb* sysfs path) over onboard UART controllers.";
    };

    bondDir = lib.mkOption {
      type = lib.types.str;
      default = "/persist/btproxy";
      description = "Directory to store BLE pairing bond keys.";
    };

    connections = lib.mkOption {
      type = lib.types.int;
      default = 3;
      description = "Maximum concurrent active BLE GATT connections.";
    };

    scanMode = lib.mkOption {
      type = lib.types.enum [ "active" "passive" ];
      default = "active";
      description = "Initial BLE scan mode.";
    };

    usbReset = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Allow watchdog to reset the USB Bluetooth device on persistent stalls.";
    };
  };

  config = lib.mkIf cfg.enable {
    boot.extraModprobeConfig = lib.mkIf cfg.preferUsb ''
      options btusb enable_autosuspend=0
    '';

    systemd.services.btproxy = {
      description = "ESPHome Bluetooth Proxy (${cfg.friendlyName})";
      after = [ "network-online.target" "bluetooth.service" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = "${startScript}";
        ExecStopPost = lib.mkIf (cfg.preferUsb && cfg.usbReset) "${recoverScript}";
        Restart = "always";
        RestartSec = "5s";
        MemoryMax = "48M";
      };
    };

    services.udev.extraRules = lib.mkIf cfg.preferUsb ''
      ACTION=="add", SUBSYSTEM=="usb", ATTR{bDeviceClass}=="e0", ATTR{bDeviceSubClass}=="01", ATTR{bDeviceProtocol}=="01", TEST=="power/control", ATTR{power/control}="on"
      ACTION=="add", SUBSYSTEM=="bluetooth", ENV{DEVTYPE}=="host", KERNEL=="hci[0-9]*", DEVPATH=="*/usb*", RUN+="${pkgs.systemd}/bin/systemd-run --no-block --collect --unit=btproxy-rebind-%k ${rebindScript} %k"
    '';
  };
}
