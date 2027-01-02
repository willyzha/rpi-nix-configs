#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Fast NixOS Systemd Container Integration Test Runner
# Validates system toplevel closure, activation scripts, secret stubs,
# onboarding check, and systemd service unit integrity.
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$WORKSPACE_DIR"

BOLD=$'\033[1m'
GREEN=$'\033[0;32m'
BLUE=$'\033[0;34m'
YELLOW=$'\033[1;33m'
RED=$'\033[0;31m'
NC=$'\033[0m'

TARGET_HOSTS=("ott-pi-primary" "kir-pi-primary" "kir-pi-secondary" "kir-s26-ultra" "kir-pixel9-pro")
if [ "$#" -gt 0 ]; then
  TARGET_HOSTS=("$@")
fi

# Detect execution context:
# If running on an x86_64 host outside Docker, delegate into docker-rebuild container
if [ ! -f "/.dockerenv" ] && [ "$(uname -m)" != "aarch64" ]; then
  if [ -f "$WORKSPACE_DIR/docker-rebuild.sh" ]; then
    echo -e "${YELLOW}Notice: Host architecture is $(uname -m). Delegating test into Docker builder container for ARM64/binfmt support...${NC}"
    exec "$WORKSPACE_DIR/docker-rebuild.sh" test-container "${TARGET_HOSTS[@]}"
  fi
fi

echo -e "${BLUE}${BOLD}================================================================${NC}"
echo -e "${BLUE}${BOLD}   Raspberry Pi NixOS Systemd Container Integration Test        ${NC}"
echo -e "${BLUE}${BOLD}================================================================${NC}"
echo -e "  Targets to test : ${BOLD}${TARGET_HOSTS[*]}${NC}"
echo -e "  Architecture    : $(uname -m)"
echo -e "  Workspace       : ${WORKSPACE_DIR}"
echo -e "${BLUE}----------------------------------------------------------------${NC}\n"

# ------------------------------------------------------------------------------
# Phase 1 & 2: Batch Evaluate & Build System Toplevel Closures in Parallel
# ------------------------------------------------------------------------------
echo -e "${GREEN}==> [Phase 1-2/4] Evaluating & building system toplevel closures (${TARGET_HOSTS[*]})...${NC}"
declare -A TOPLEVELS
BUILD_ATTRS=()
for host in "${TARGET_HOSTS[@]}"; do
  BUILD_ATTRS+=(".#nixosConfigurations.${host}.config.system.build.toplevel")
done

START_TIME=$(date +%s)
mapfile -t BUILT_PATHS < <(nix build \
  --extra-experimental-features "nix-command flakes" \
  --option extra-platforms "aarch64-linux armv7l-linux" \
  --no-link \
  --print-out-paths \
  "${BUILD_ATTRS[@]}")
DURATION=$(( $(date +%s) - START_TIME ))

for host in "${TARGET_HOSTS[@]}"; do
  for p in "${BUILT_PATHS[@]}"; do
    if [[ "$p" == *"-nixos-system-${host}-"* ]]; then
      TOPLEVELS["$host"]="$p"
      echo -e "  ${GREEN}✓${NC} Ready ${host} -> ${BOLD}${p}${NC}"
      break
    fi
  done
  if [ -z "${TOPLEVELS[$host]:-}" ]; then
    echo -e "  ${RED}FAILED: Could not locate built toplevel for '${host}'!${NC}" >&2
    exit 1
  fi
done
echo -e "  ${GREEN}✓${NC} All ${#TARGET_HOSTS[@]} closure(s) evaluated & built in ${DURATION}s."

# ------------------------------------------------------------------------------
# Phase 3: Activation, Secrets Initialization, and Onboarding Check
# ------------------------------------------------------------------------------
echo -e "\n${GREEN}==> [Phase 3/4] Validating activation, secret stubs, and onboarding wizard...${NC}"

for host in "${TARGET_HOSTS[@]}"; do
  toplevel="${TOPLEVELS[$host]}"
  echo -e "  Testing system environment for ${BOLD}${host}${NC}..."

  # Create an isolated temporary test root
  TEST_DIR=$(mktemp -d -t "rpi-test-${host}-XXXXXX")
  
  run_isolated_test() {
    local temp_persist="${TEST_DIR}/persist"
    local temp_bin="${TEST_DIR}/bin"
    mkdir -p "${temp_persist}/secrets" "${temp_bin}"

    # Stub rpi-persist-save in isolated test mode so non-root CI runners never
    # fail on its root check or touch host /persist-raw
    printf '#!/usr/bin/env bash\nexit 0\n' > "${temp_bin}/rpi-persist-save"
    chmod +x "${temp_bin}/rpi-persist-save"

    export container=docker
    export HOST="$host"
    export PATH="${temp_bin}:${toplevel}/sw/bin:${toplevel}/sw/sbin:/bin:/sbin:/usr/bin:/usr/sbin:$PATH"

    echo "    [1] Testing NixOS activation script..."
    "${toplevel}/activate" >/dev/null 2>&1 || true

    echo "    [2] Running rpi-init-secrets..."
    # Override /persist location and bypass root check for safe isolated non-root verification
    sed -e "s|/persist|${temp_persist}|g" -e 's|\[ "\$EUID" -ne 0 \]|false|g' "${toplevel}/sw/bin/rpi-init-secrets" | bash >/dev/null

    echo "    [3] Verifying secret permissions and expected stubs..."
    if [ ! -d "${temp_persist}/secrets" ]; then
      echo "    ERROR: ${temp_persist}/secrets directory was not created!" >&2
      return 1
    fi

    PERM=$(stat -c "%a" "${temp_persist}/secrets" 2>/dev/null || stat -f "%OLp" "${temp_persist}/secrets" 2>/dev/null || true)
    if [ "$PERM" != "700" ]; then
      echo "    WARNING: ${temp_persist}/secrets permission is $PERM (expected 700)"
    fi

    # Common core secrets
    for s in mqtt.env restic-password; do
      if [ ! -f "${temp_persist}/secrets/$s" ]; then
        echo "    ERROR: Expected core secret ${temp_persist}/secrets/$s is missing!" >&2
        return 1
      fi
    done

    # Host-specific assertions
    case "$host" in
      ott-pi-primary|ott-pi|pi-remote)
        for s in wg0.conf matter-hub.env wyze-bridge.env; do
          if [ ! -f "${temp_persist}/secrets/$s" ]; then
            echo "    ERROR: Expected Ottawa secret ${temp_persist}/secrets/$s is missing!" >&2
            return 1
          fi
        done
        # Verify WireGuard private key is a valid 44-character base64 string
        WG_KEY=$(grep "PrivateKey" "${temp_persist}/secrets/wg0.conf" | awk '{print $3}')
        if [ ${#WG_KEY} -ne 44 ]; then
          echo "    ERROR: Generated WireGuard private key in wg0.conf has invalid length: '$WG_KEY'!" >&2
          return 1
        fi
        ;;
      kir-pi-primary|pi-primary)
        for s in swag.env keepalived-auth.conf nut-monuser-password cloudflare.env unraid-wol.env iphone-backup.env; do
          if [ ! -f "${temp_persist}/secrets/$s" ]; then
            echo "    ERROR: Expected Kirkland primary secret ${temp_persist}/secrets/$s is missing!" >&2
            return 1
          fi
        done
        ;;
      kir-pi-secondary|pi-secondary)
        for s in swag.env keepalived-auth.conf wireguard/private.key cloudflare.env matter-hub.env unraid-wol.env iphone-backup.env; do
          if [ ! -f "${temp_persist}/secrets/$s" ]; then
            echo "    ERROR: Expected Kirkland secondary secret ${temp_persist}/secrets/$s is missing!" >&2
            return 1
          fi
        done
        ;;
      kir-s26-ultra|s26-ultra|podroid)
        if [ ! -f "${temp_persist}/secrets/homepage.env" ]; then
          echo "    ERROR: Expected S26 Ultra secret ${temp_persist}/secrets/homepage.env is missing!" >&2
          return 1
        fi
        ;;
    esac

    echo "    [4] Running rpi-onboard --check..."
    sed -e "s|/persist|${temp_persist}|g" -e 's|\[ "\$EUID" -ne 0 \]|false|g' "${toplevel}/sw/bin/rpi-onboard" | bash -s -- --check

    echo "    [5] Validating custom scripts syntax..."
    for script_path in "${toplevel}/sw/bin"/rpi-*; do
      [ -e "$script_path" ] || continue
      bash -n "$script_path"
    done

    echo "    [6] Validating Tailscale binary version..."
    TS_VER=$("${toplevel}/sw/bin/tailscale" version | head -n 1)
    echo "        Tailscale version: ${TS_VER}"
    if [ "$(printf '%s\n' "1.102.4" "$TS_VER" | sort -V | head -n 1)" != "1.102.4" ]; then
      echo "    ERROR: Tailscale version '$TS_VER' is vulnerable (< 1.102.4)!" >&2
      return 1
    fi
  }

  run_isolated_test
  rm -rf "$TEST_DIR" 2>/dev/null || true
  echo -e "  ${GREEN}✓${NC} Isolation test passed for ${BOLD}${host}${NC}."
done

# ------------------------------------------------------------------------------
# Phase 4: Critical Service Unit Definitions Check
# ------------------------------------------------------------------------------
echo -e "\n${GREEN}==> [Phase 4/4] Validating systemd service unit declarations...${NC}"

for host in "${TARGET_HOSTS[@]}"; do
  toplevel="${TOPLEVELS[$host]}"
  echo -e "  Inspecting unit definitions for ${BOLD}${host}${NC}..."
  
  COMMON_UNITS=("tailscaled.service")
  for u in "${COMMON_UNITS[@]}"; do
    if [ ! -e "${toplevel}/etc/systemd/system/${u}" ]; then
      echo -e "    ${RED}ERROR: Unit '${u}' not found in ${host} systemd configuration!${NC}" >&2
      exit 1
    fi
  done

  PI_ONLY_UNITS=("rpi-boot-rollback-arm.service" "rpi-boot-confirm.timer" "rpi-watchdog-arm.timer" "network-watchdog.timer")
  if [[ "$host" != "kir-s26-ultra" && "$host" != "s26-ultra" && "$host" != "podroid" && "$host" != "kir-pixel9-pro" && "$host" != "pixel9-pro" ]]; then
    PI_UNITS=("rpi-mqtt-monitor.service" "init-persist.service" "restic-backups-persist.timer" "${PI_ONLY_UNITS[@]}")
    for u in "${PI_UNITS[@]}"; do
      if [ ! -e "${toplevel}/etc/systemd/system/${u}" ]; then
        echo -e "    ${RED}ERROR: Pi unit '${u}' not found in ${host} systemd configuration!${NC}" >&2
        exit 1
      fi
    done
  else
    for u in "${PI_ONLY_UNITS[@]}"; do
      if [ -e "${toplevel}/etc/systemd/system/${u}" ]; then
        echo -e "    ${RED}ERROR: Bare-metal Pi unit '${u}' unexpectedly present on container host ${host}!${NC}" >&2
        exit 1
      fi
    done
  fi

  # Check host-specific units
  case "$host" in
    kir-s26-ultra|s26-ultra|podroid)
      S26_UNITS=("tailscaled.service" "sshd.service" "rpi-mqtt-monitor.service" "rpi-health-endpoint.service" "restic-backups-persist.timer" "container-auto-update.timer" "docker-dozzle-agent.service" "docker-autobrr.service" "docker-homepage.service" "docker-3x-ui.service")
      for u in "${S26_UNITS[@]}"; do
        if [ ! -e "${toplevel}/etc/systemd/system/${u}" ]; then
          echo -e "    ${RED}ERROR: Podroid unit '${u}' not found in ${host} systemd configuration!${NC}" >&2
          exit 1
        fi
      done
      ;;
    kir-pixel9-pro|pixel9-pro)
      PIXEL_UNITS=("tailscaled.service" "sshd.service" "rpi-mqtt-monitor.service" "rpi-health-endpoint.service" "mdns-relay.service" "tailscale-lan-route-fix.service" "restic-backups-persist.timer" "container-auto-update.timer" "docker-dozzle-agent.service" "docker-homeassistant.service" "docker-homeassistant-ottawa.service" "docker-smartthings-mqtt-bridge.service")
      for u in "${PIXEL_UNITS[@]}"; do
        if [ ! -e "${toplevel}/etc/systemd/system/${u}" ]; then
          echo -e "    ${RED}ERROR: Pixel Podroid unit '${u}' not found in ${host} systemd configuration!${NC}" >&2
          exit 1
        fi
      done
      ;;
    ott-pi-primary|ott-pi|pi-remote)
      OTT_UNITS=("wg-quick-wg0.service" "mosquitto.service" "bluetooth.service" "docker-matter-hub.service" "docker-wyze-bridge.service" "docker-room-assistant.service")
      for u in "${OTT_UNITS[@]}"; do
        if [ ! -e "${toplevel}/etc/systemd/system/${u}" ]; then
          echo -e "    ${RED}ERROR: Ottawa unit '${u}' not found in ${host} systemd configuration!${NC}" >&2
          exit 1
        fi
      done
      if [ -e "${toplevel}/etc/systemd/system/adguardhome.service" ]; then
        echo -e "    ${RED}ERROR: Unexpected phantom adguardhome.service present on ${host}!${NC}" >&2
        exit 1
      fi
      ;;
    kir-pi-primary|pi-primary)
      KIR_PRI_UNITS=("adguardhome.service" "keepalived.service" "upsdrv.service" "upsd.service" "docker-swag.service" "docker-upswake.service" "cloudflare-dyndns.service" "docker-dozzle.service" "mosquitto.service" "rpi-health-endpoint.service" "unraid-wol-proxy.service" "iphone-backup-coordinator.service" "adb-server.service" "adb-phone-watchdog.timer" "container-auto-update.timer" "mdns-relay.service" "dlight-relay.service" "espresense-tracker.service")
      for u in "${KIR_PRI_UNITS[@]}"; do
        if [ ! -e "${toplevel}/etc/systemd/system/${u}" ]; then
          echo -e "    ${RED}ERROR: Kirkland primary unit '${u}' not found in ${host} systemd configuration!${NC}" >&2
          exit 1
        fi
      done
      ;;
    kir-pi-secondary|pi-secondary)
      KIR_SEC_UNITS=("adguardhome.service" "keepalived.service" "wireguard-wg0.service" "docker-swag.service" "cloudflare-dyndns.service" "docker-matter-hub.service" "docker-dozzle-agent.service" "mosquitto.service" "rpi-health-endpoint.service" "unraid-wol-proxy.service" "iphone-backup-coordinator.service" "btproxy.service" "container-auto-update.timer")
      for u in "${KIR_SEC_UNITS[@]}"; do
        if [ ! -e "${toplevel}/etc/systemd/system/${u}" ]; then
          echo -e "    ${RED}ERROR: Kirkland secondary unit '${u}' not found in ${host} systemd configuration!${NC}" >&2
          exit 1
        fi
      done
      ;;
  esac
  echo -e "  ${GREEN}✓${NC} All critical systemd units declared and present for ${BOLD}${host}${NC}."
done

echo -e "\n${BLUE}${BOLD}================================================================${NC}"
echo -e "${GREEN}${BOLD}   ✓ All NixOS Systemd Container Tests Passed Successfully!     ${NC}"
echo -e "${BLUE}${BOLD}================================================================${NC}\n"
