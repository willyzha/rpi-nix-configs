{ pkgs }:

pkgs.writeShellScriptBin "rpi-services-status" ''
  #!/usr/bin/env bash
  set -euo pipefail

  # Dynamically discovered cluster services
  SERVICES=()

  # Discover all enabled Docker container services (docker-*.service)
  while IFS= read -r svc; do
    [ -n "$svc" ] && SERVICES+=("$svc")
  done < <(systemctl list-unit-files 'docker-*.service' --state=enabled --no-legend 2>/dev/null | awk '{print $1}')

  # Discover enabled native cluster daemons
  CANDIDATES=(
    "docker"
    "rpi-mqtt-monitor"
    "keepalived"
    "adguardhome"
    "tailscaled"
    "sshd"
    "upsdrv"
    "upsd"
    "mosquitto"
    "espresense-tracker"
    "wireguard-wg0"
    "wg-quick-wg0"
    "bluetooth"
    "tailscale-lan-route-fix"
    "rpi-health-endpoint"
    "unraid-wol-proxy"
    "iphone-backup-coordinator"
    "mdns-relay"
    "dlight-relay"
    "btproxy"
    "adb-server"
  )

  for candidate in "''${CANDIDATES[@]}"; do
    if systemctl is-enabled --quiet "$candidate" 2>/dev/null; then
      SERVICES+=("$candidate")
    fi
  done

  # Deduplicate and canonicalize systemd aliases (e.g. wireguard-wg0 -> wg-quick-wg0)
  UNIQUE_SERVICES=()
  declare -A SEEN
  for s in "''${SERVICES[@]}"; do
    canon=$(systemctl show -p Id --value "$s" 2>/dev/null || echo "$s")
    canon="''${canon%.service}"
    [ -n "$canon" ] || canon="''${s%.service}"
    if [ -z "''${SEEN[$canon]:-}" ]; then
      SEEN["$canon"]=1
      UNIQUE_SERVICES+=("$canon")
    fi
  done

  FAILED=()
  TOTAL=0
  OK=0

  for svc in "''${UNIQUE_SERVICES[@]}"; do
    TOTAL=$((TOTAL + 1))
    if systemctl is-active --quiet "$svc" 2>/dev/null; then
      OK=$((OK + 1))
    else
      FAILED+=("$svc")
    fi
  done

  # Discover enabled recurring timer services (healthy if timer is active and last execution did not fail)
  TIMER_CANDIDATES=(
    "cloudflare-dyndns"
    "restic-backups-persist"
    "adb-phone-watchdog"
  )

  for candidate in "''${TIMER_CANDIDATES[@]}"; do
    if systemctl is-enabled --quiet "''${candidate}.timer" 2>/dev/null; then
      TOTAL=$((TOTAL + 1))
      if systemctl is-active --quiet "''${candidate}.timer" 2>/dev/null && ! systemctl is-failed --quiet "''${candidate}.service" 2>/dev/null; then
        OK=$((OK + 1))
      else
        FAILED+=("$candidate")
      fi
    fi
  done

  if [ ''${#FAILED[@]} -eq 0 ]; then
    echo "HEALTHY ($OK/$TOTAL active)"
  else
    echo "DEGRADED (failed: ''${FAILED[*]})"
  fi
''
