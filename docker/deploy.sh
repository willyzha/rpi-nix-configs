#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Docker Rebuild & Deployment Script for Raspberry Pi NixOS
# Auto-detects node identity (pi-primary vs pi-secondary) from IP address.
# ==============================================================================

DEFAULT_ACTION="boot"
DEFAULT_USER="root"
DEFAULT_KEY=""

# Color helpers
BOLD=$'\033[1m'
GREEN=$'\033[0;32m'
BLUE=$'\033[0;34m'
YELLOW=$'\033[1;33m'
RED=$'\033[0;31m'
NC=$'\033[0m'

print_usage() {
  cat <<EOF
${BOLD}Usage:${NC}
  ./docker-rebuild.sh [IP_ADDRESS | TARGET_HOST] [ACTION]
  docker compose run --rm rebuild [IP_ADDRESS | TARGET_HOST] [ACTION]

${BOLD}Quick Examples (Auto-detect by IP):${NC}
  ./docker-rebuild.sh 192.168.1.12           # Auto-detects pi-secondary, rebuilds & reboots
  ./docker-rebuild.sh 192.168.1.11           # Auto-detects pi-primary, rebuilds & reboots
  ./docker-rebuild.sh 192.168.1.12 switch    # Rebuilds & switches live services immediately
  ./docker-rebuild.sh 192.168.1.11 test      # Tests build without modifying bootloader

${BOLD}By Hostname:${NC}
  ./docker-rebuild.sh pi-primary
  ./docker-rebuild.sh pi-secondary
  ./docker-rebuild.sh pi-primary build-only  # Builds locally in Docker (~2s cached, no Pi needed)
  ./docker-rebuild.sh pi-primary image       # Generates flashable SD card image in ./output/

${BOLD}Actions:${NC}
  boot        (Default) Build on host, copy to Pi, set next boot generation, and clean reboot.
              Recommended for 1GB Pi 3B to avoid runtime service restart brownouts.
  switch      Build on host, copy to Pi, and switch live services immediately.
  test        Build on host, copy to Pi, and test services without updating bootloader.
  build-only  Build system toplevel locally in Docker without connecting to the Pi.
  image       Build complete bootable SD card image and place it in ./output/.
  shell       Open an interactive bash shell in the build environment.

${BOLD}Environment Variables:${NC}
  TARGET_IP       Target IP address or hostname
  TARGET_HOST     Override auto-detection (kir-pi-primary, kir-pi-secondary, or ott-pi-primary)
  ACTION          Deployment action (default: boot)
  TARGET_USER     Remote SSH user (default: root)
  SSH_KEY         Explicit private SSH key path (optional, auto-discovers all keys in ~/.ssh by default)
  REBOOT          Reboot target after 'boot' action (default: true)
EOF
}

# Check for help
if [[ "${1:-}" =~ ^(-h|--help|help)$ ]]; then
  print_usage
  exit 0
fi

# Shell override
if [[ "${1:-}" == "shell" || "${1:-}" == "bash" ]]; then
  exec /usr/bin/env bash
fi

is_ip_or_address() {
  local val="$1"
  [[ "$val" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ || "$val" =~ : ]]
}

is_action() {
  local val="$1"
  [[ "$val" =~ ^(boot|switch|test|dry-build|dry-activate|build-only|build|image|shell|bash|test-container)$ ]]
}

# 1. Parse Arguments & Environment Variables
FORCE_DEPLOY="${FORCE_DEPLOY:-false}"
CONFIRM_DEPLOY="${CONFIRM_DEPLOY:-false}"
if [[ "$FORCE_DEPLOY" == "true" ]]; then
  CONFIRM_DEPLOY=true
fi
FILTERED_ARGS=()
for arg in "$@"; do
  if [[ "$arg" == "--force" || "$arg" == "-f" ]]; then
    FORCE_DEPLOY=true
    CONFIRM_DEPLOY=true
  elif [[ "$arg" == "--confirm" || "$arg" == "--yes" || "$arg" == "-y" ]]; then
    CONFIRM_DEPLOY=true
  else
    FILTERED_ARGS+=("$arg")
  fi
done

RAW_ARG1="${FILTERED_ARGS[0]:-}"
RAW_ARG2="${FILTERED_ARGS[1]:-}"
RAW_ARG3="${FILTERED_ARGS[2]:-}"

# Normalize .local suffix for known hostnames
if [[ "$RAW_ARG1" =~ \.local$ ]]; then
  RAW_ARG1="${RAW_ARG1%.local}"
fi
if [[ "$RAW_ARG2" =~ \.local$ ]]; then
  RAW_ARG2="${RAW_ARG2%.local}"
fi

TARGET_IP="${TARGET_IP:-}"
TARGET_HOST="${TARGET_HOST:-}"
TARGET_PORT="${TARGET_PORT:-}"
ACTION_EXPLICIT=false
if [ -n "${ACTION:-}" ]; then
  ACTION_EXPLICIT=true
fi
ACTION="${ACTION:-$DEFAULT_ACTION}"
TARGET_USER="${TARGET_USER:-$DEFAULT_USER}"
SSH_KEY="${SSH_KEY:-$DEFAULT_KEY}"
REBOOT="${REBOOT:-true}"

# Smart Argument Classification:
if [ -n "$RAW_ARG1" ]; then
  if is_ip_or_address "$RAW_ARG1"; then
    # e.g.: ./docker-rebuild.sh 192.168.1.12 [ACTION]
    TARGET_IP="$RAW_ARG1"
    TARGET_HOST=""
    if [ -n "$RAW_ARG2" ]; then
      ACTION="$RAW_ARG2"
      ACTION_EXPLICIT=true
    fi
  elif is_action "$RAW_ARG1"; then
    # e.g.: ./docker-rebuild.sh build-only [TARGET]
    ACTION="$RAW_ARG1"
    ACTION_EXPLICIT=true
    if [ -n "$RAW_ARG2" ]; then
      if is_ip_or_address "$RAW_ARG2"; then
        TARGET_IP="$RAW_ARG2"
        TARGET_HOST=""
      else
        TARGET_HOST="$RAW_ARG2"
      fi
    fi
  else
    # e.g.: ./docker-rebuild.sh kir-pi-primary [ACTION] [IP]
    TARGET_HOST="$RAW_ARG1"
    if [ -n "$RAW_ARG2" ]; then
      if is_action "$RAW_ARG2"; then
        ACTION="$RAW_ARG2"
        ACTION_EXPLICIT=true
        if [ -n "$RAW_ARG3" ]; then
          TARGET_IP="$RAW_ARG3"
        fi
      elif is_ip_or_address "$RAW_ARG2"; then
        TARGET_IP="$RAW_ARG2"
        if [ -n "$RAW_ARG3" ] && is_action "$RAW_ARG3"; then
          ACTION="$RAW_ARG3"
          ACTION_EXPLICIT=true
        fi
      fi
    fi
  fi
fi

# Ensure flake config target names are normalized from legacy aliases
normalize_host_alias() {
  case "$1" in
    pi-primary) echo "kir-pi-primary" ;;
    pi-secondary) echo "kir-pi-secondary" ;;
    ott-pi|pi-remote) echo "ott-pi-primary" ;;
    s26-ultra|podroid) echo "kir-s26-ultra" ;;
    pixel9-pro) echo "kir-pixel9-pro" ;;
    *) echo "$1" ;;
  esac
}

if [ -n "$TARGET_HOST" ]; then
  TARGET_HOST=$(normalize_host_alias "$TARGET_HOST")
fi

# Ensure git repository is trusted by root inside container
git config --global --add safe.directory /workspace 2>/dev/null || true
git config --global --add safe.directory '*' 2>/dev/null || true

# Determine flake reference (local workspace or remote GitHub repository)
FLAKE_REF="${FLAKE_REF:-}"
if [ -z "$FLAKE_REF" ]; then
  if [ -f "/workspace/flake.nix" ]; then
    FLAKE_REF="/workspace"
  else
    FLAKE_REF="github:willyzha/rpi-nix-configs"
  fi
fi

if [[ "$FLAKE_REF" == "/workspace" ]]; then
  cd /workspace
  git config --global --add safe.directory /workspace 2>/dev/null || true
fi

# Check if host ssh-agent socket is forwarded
if [ -S "/ssh-agent" ]; then
  export SSH_AUTH_SOCK="/ssh-agent"
fi

if [ -z "$TARGET_PORT" ]; then
  if [[ "$TARGET_IP" == "192.168.1.14" || "$TARGET_IP" == "192.168.1.15" || "$TARGET_HOST" =~ ^(kir-s26-ultra|kir-pixel9-pro)$ ]]; then
    TARGET_PORT="2222"
  else
    TARGET_PORT="22"
  fi
fi

SSH_CTL_PATH="/tmp/ssh-%r@%h:%p"
SSH_OPTS="-F /dev/null -p ${TARGET_PORT} -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/tmp/known_hosts -o ConnectTimeout=15 -o ServerAliveInterval=30 -o ServerAliveCountMax=10 -o TCPKeepAlive=yes -o ControlMaster=auto -o ControlPath=${SSH_CTL_PATH} -o ControlPersist=60"

KEY_OPTS=""
FOUND_KEYS=()
AGENT_HAS_KEYS=false
if [ -n "${SSH_AUTH_SOCK:-}" ] && ssh-add -l >/dev/null 2>&1; then
  AGENT_HAS_KEYS=true
fi

if [ -n "${SSH_KEY:-}" ] && [ -f "$SSH_KEY" ]; then
  # User explicitly specified a key
  KEY_OPTS="-i $SSH_KEY -o IdentitiesOnly=yes"
  FOUND_KEYS+=("$SSH_KEY")
elif [ "$AGENT_HAS_KEYS" = "false" ] && [ -d "/root/.ssh" ]; then
  # Auto-discover standard private keys only when no agent keys are loaded (avoids MaxAuthTries exhaustion)
  for k in /root/.ssh/id_ed25519 /root/.ssh/id_ecdsa /root/.ssh/id_rsa /root/.ssh/id_ecdsa_sk /root/.ssh/id_ed25519_sk /root/.ssh/id_dsa; do
    if [ -f "$k" ]; then
      KEY_OPTS="$KEY_OPTS -i $k"
      FOUND_KEYS+=("$k")
    fi
  done
  for f in /root/.ssh/*; do
    if [ -f "$f" ] && [[ ! "$f" =~ \.pub$ ]] && [[ ! " ${FOUND_KEYS[*]:-} " =~ " ${f} " ]]; then
      if grep -q "PRIVATE KEY" "$f" 2>/dev/null; then
        KEY_OPTS="$KEY_OPTS -i $f"
        FOUND_KEYS+=("$f")
      fi
    fi
  done
fi

if [ -n "$KEY_OPTS" ]; then
  SSH_OPTS="$SSH_OPTS $KEY_OPTS"
fi

# ------------------------------------------------------------------------------
# Auto-detect Target Host & IP if needed
# ------------------------------------------------------------------------------
if [[ "$ACTION" != "build-only" && "$ACTION" != "build" && "$ACTION" != "image" && "$ACTION" != "test-container" ]]; then
  # If TARGET_IP is not given, resolution failed
  if [ -z "$TARGET_IP" ]; then
    if [ -n "$TARGET_HOST" ]; then
      echo -e "${RED}Error: DNS/mDNS resolution failed for '${TARGET_HOST}'.${NC}" >&2
      echo -e "Please specify the IP address directly (e.g. ./docker-rebuild.sh <IP_ADDRESS> [ACTION])." >&2
      exit 1
    else
      echo -e "${RED}Error: No target host or IP address specified.${NC}" >&2
      echo -e "Usage: ./docker-rebuild.sh <IP_ADDRESS|HOST> [ACTION]" >&2
      exit 1
    fi
  fi

  # Step 1: Pre-Flight Connectivity & Remote Hostname Auto-Detection
  echo -e "${BLUE}${BOLD}================================================================${NC}"
  echo -e "${BLUE}${BOLD}   Raspberry Pi NixOS Host Builder & Deployer (Docker)           ${NC}"
  echo -e "${BLUE}${BOLD}================================================================${NC}"
  echo -e "  Connecting To : ${BOLD}${TARGET_IP}:${TARGET_PORT}${NC} (user: $TARGET_USER)"
  echo -e "  Action        : ${BOLD}$ACTION${NC}"
  echo -e "  Flake Source  : ${BOLD}$FLAKE_REF${NC}"
  if [ -n "${SSH_AUTH_SOCK:-}" ]; then
    echo -e "  SSH Agent     : ${GREEN}Active (forwarded socket)${NC}"
  fi
  if [ ${#FOUND_KEYS[@]} -gt 0 ]; then
    echo -e "  SSH Keys Found: ${BOLD}${FOUND_KEYS[*]}${NC}"
  else
    echo -e "  SSH Keys Found: (none detected, relying on default agent/system)"
  fi
  echo -e "${BLUE}----------------------------------------------------------------${NC}"

  echo -e "\n${GREEN}==> Step 1/5: Connecting to ${TARGET_USER}@${TARGET_IP} & detecting node identity...${NC}"
  SSH_ERR=""
  if ! SSH_ERR=$(ssh $SSH_OPTS -o BatchMode=yes "${TARGET_USER}@${TARGET_IP}" "true" 2>&1); then
    echo -e "${RED}Error: Cannot connect to ${TARGET_USER}@${TARGET_IP} via SSH!${NC}" >&2
    [ -n "$SSH_ERR" ] && echo -e "  SSH Error: $SSH_ERR" >&2
    echo -e "  Diagnostics:" >&2
    echo -e "  - Is the Raspberry Pi powered on and connected to the network?" >&2
    echo -e "  - Is the IP address correct? (Try: ./docker-rebuild.sh <ACTUAL_IP>)" >&2
    if [ ${#FOUND_KEYS[@]} -gt 0 ]; then
      echo -e "  - Keys attempted: ${FOUND_KEYS[*]}" >&2
      echo -e "    Ensure root's authorized_keys on the Pi contains the corresponding public key." >&2
    else
      echo -e "  - No SSH private keys found in ~/.ssh. Ensure your keys are placed in ~/.ssh on the host." >&2
    fi
    exit 1
  fi

  # Query remote node identity (hostname)
  DETECTED_HOSTNAME=$(ssh $SSH_OPTS -o BatchMode=yes "${TARGET_USER}@${TARGET_IP}" \
    "cat /etc/hostname 2>/dev/null || cat /proc/sys/kernel/hostname 2>/dev/null || hostname" 2>/dev/null || true)
  DETECTED_HOSTNAME="${DETECTED_HOSTNAME//[$'\r\n ']/}"

  # Map legacy detected hostname to current flake configuration
  case "$DETECTED_HOSTNAME" in
    pi-primary) DETECTED_CONFIG="kir-pi-primary" ;;
    pi-secondary) DETECTED_CONFIG="kir-pi-secondary" ;;
    ott-pi|pi-remote) DETECTED_CONFIG="ott-pi-primary" ;;
    s26-ultra|podroid) DETECTED_CONFIG="kir-s26-ultra" ;;
    pixel9-pro) DETECTED_CONFIG="kir-pixel9-pro" ;;
    *) DETECTED_CONFIG="$DETECTED_HOSTNAME" ;;
  esac

  echo -e "  ${GREEN}✓ Connected!${NC} Detected node identity: ${BOLD}${DETECTED_CONFIG:-unknown}${NC} (hostname: ${DETECTED_HOSTNAME:-unknown})"

  # If target configuration was not explicitly provided, default to the detected configuration
  if [ -z "$TARGET_HOST" ]; then
    if [ -n "$DETECTED_CONFIG" ]; then
      TARGET_HOST="$DETECTED_CONFIG"
      echo -e "  Using detected configuration: ${BOLD}${TARGET_HOST}${NC}"
    else
      echo -e "${RED}Error: Could not auto-detect node hostname from ${TARGET_IP}.${NC}" >&2
      echo -e "Please specify target configuration name (e.g. ./docker-rebuild.sh <CONFIG_NAME> boot $TARGET_IP)" >&2
      exit 1
    fi
  fi

  IS_CONTAINER=false
  if ssh $SSH_OPTS -o BatchMode=yes "${TARGET_USER}@${TARGET_IP}" "test -f /.dockerenv" 2>/dev/null || [[ "$TARGET_HOST" =~ ^(kir-s26-ultra|s26-ultra|podroid|kir-pixel9-pro|pixel9-pro)$ ]]; then
    IS_CONTAINER=true
    if [ "$ACTION_EXPLICIT" = "false" ] && [ "$ACTION" = "boot" ]; then
      ACTION="switch"
      echo -e "  Container target detected; defaulting action to: ${BOLD}${ACTION}${NC}"
    fi
  fi

  # Check if the target node is kir-pi-primary
  IS_TARGET_PRIMARY=false
  if [ "$DETECTED_CONFIG" = "kir-pi-primary" ] || [ "$TARGET_IP" = "192.168.1.11" ]; then
    IS_TARGET_PRIMARY=true
  fi

  # Validation: Warn and require extra confirmation if a mismatch occurs, especially for kir-pi-primary
  if [ "$TARGET_HOST" != "$DETECTED_CONFIG" ] && [ -n "$DETECTED_CONFIG" ]; then
    if [ "$IS_TARGET_PRIMARY" = "true" ]; then
      echo -e "\n${RED}${BOLD}================================================================${NC}" >&2
      echo -e "${RED}${BOLD}  WARNING: HIGH-RISK CONFIGURATION CHANGE ON PRIMARY NODE!      ${NC}" >&2
      echo -e "${RED}${BOLD}================================================================${NC}" >&2
      echo -e "  Target Device IP  : ${BOLD}${TARGET_IP}${NC}" >&2
      echo -e "  Current Identity  : ${GREEN}${BOLD}kir-pi-primary${NC} (hostname: ${DETECTED_HOSTNAME:-unknown})" >&2
      echo -e "  Requested Profile : ${RED}${BOLD}${TARGET_HOST}${NC}" >&2
      echo -e "" >&2
      echo -e "  CAUTION: You are requesting to deploy '${TARGET_HOST}' onto '${DETECTED_CONFIG}'!" >&2
      echo -e "  The primary node runs vital cluster infrastructure:" >&2
      echo -e "    - Keepalived VRRP Master (VIP 192.168.1.9)" >&2
      echo -e "    - Primary Mosquitto MQTT Broker & Dozzle Hub" >&2
      echo -e "    - Unraid WoL Proxy & Nightly Wake Timer" >&2
      echo -e "    - HomeKit mDNS Relay & dLight Relay" >&2
      echo -e "    - Network UPS Tools (NUT server for CyberPower UPS)" >&2
      echo -e "    - SWAG reverse proxy" >&2
      echo -e "" >&2
      echo -e "  Deploying '${TARGET_HOST}' here will replace or disable these primary services" >&2
      echo -e "  and could cause Keepalived VRRP split-brain or cluster network disruption." >&2
      echo -e "${RED}${BOLD}================================================================${NC}" >&2
    else
      echo -e "\n${YELLOW}${BOLD}================================================================${NC}" >&2
      echo -e "${YELLOW}${BOLD}  WARNING: NODE IDENTITY MISMATCH DETECTED!                     ${NC}" >&2
      echo -e "${YELLOW}${BOLD}================================================================${NC}" >&2
      echo -e "  Target Device IP  : ${BOLD}${TARGET_IP}${NC}" >&2
      echo -e "  Current Identity  : ${BOLD}${DETECTED_CONFIG}${NC} (hostname: ${DETECTED_HOSTNAME:-unknown})" >&2
      echo -e "  Requested Profile : ${BOLD}${TARGET_HOST}${NC}" >&2
      echo -e "" >&2
      echo -e "  You are requesting to deploy '${TARGET_HOST}' onto node '${DETECTED_CONFIG}'." >&2
      echo -e "${YELLOW}${BOLD}================================================================${NC}" >&2
    fi

    # Confirmation check: flag or interactive prompt
    if [ "$CONFIRM_DEPLOY" = "true" ] || [ "$FORCE_DEPLOY" = "true" ]; then
      echo -e "  ${YELLOW}Notice: Confirmation flag provided (--confirm / --force). Proceeding with deployment.${NC}\n"
    else
      USER_CONFIRM=""
      PROMPT_TEXT="Are you SURE you want to deploy '${TARGET_HOST}' onto '${DETECTED_CONFIG}'? Type 'yes' to proceed: "
      if [ -c /dev/tty ]; then
        echo -e -n "\n${BOLD}${YELLOW}${PROMPT_TEXT}${NC}" > /dev/tty
        read -r USER_CONFIRM < /dev/tty || true
      elif [ -t 0 ]; then
        echo -e -n "\n${BOLD}${YELLOW}${PROMPT_TEXT}${NC}"
        read -r USER_CONFIRM || true
      else
        echo -e "\n${RED}Error: Configuration mismatch detected in non-interactive environment.${NC}" >&2
        echo -e "To proceed without interactive confirmation, pass ${BOLD}--confirm${NC} (or ${BOLD}--force${NC} / ${BOLD}CONFIRM_DEPLOY=true${NC})." >&2
        exit 1
      fi

      if [ "$USER_CONFIRM" = "yes" ]; then
        echo -e "  ${GREEN}✓ Confirmation received ('yes'). Proceeding with deployment to ${TARGET_HOST}...${NC}\n"
      else
        echo -e "\n${RED}Deployment aborted by user (received '${USER_CONFIRM}', expected 'yes').${NC}\n" >&2
        exit 1
      fi
    fi
  elif [ "$IS_TARGET_PRIMARY" = "true" ] && [ "$TARGET_HOST" != "kir-pi-primary" ]; then
    echo -e "\n${RED}${BOLD}================================================================${NC}" >&2
    echo -e "${RED}${BOLD}  WARNING: ATTEMPTING TO DEPLOY NON-PRIMARY ON 192.168.1.11!   ${NC}" >&2
    echo -e "${RED}${BOLD}================================================================${NC}" >&2
    echo -e "  Target Device IP  : ${BOLD}${TARGET_IP}${NC} (Designated primary IP)" >&2
    echo -e "  Requested Profile : ${RED}${BOLD}${TARGET_HOST}${NC}" >&2
    echo -e "${RED}${BOLD}================================================================${NC}" >&2

    if [ "$CONFIRM_DEPLOY" = "true" ] || [ "$FORCE_DEPLOY" = "true" ]; then
      echo -e "  ${YELLOW}Notice: Confirmation flag provided (--confirm / --force). Proceeding.${NC}\n"
    else
      USER_CONFIRM=""
      PROMPT_TEXT="Are you SURE you want to deploy '${TARGET_HOST}' onto 192.168.1.11? Type 'yes' to proceed: "
      if [ -c /dev/tty ]; then
        echo -e -n "\n${BOLD}${YELLOW}${PROMPT_TEXT}${NC}" > /dev/tty
        read -r USER_CONFIRM < /dev/tty || true
      elif [ -t 0 ]; then
        echo -e -n "\n${BOLD}${YELLOW}${PROMPT_TEXT}${NC}"
        read -r USER_CONFIRM || true
      else
        echo -e "\n${RED}Error: Attempting to deploy '${TARGET_HOST}' onto 192.168.1.11 in non-interactive environment.${NC}" >&2
        echo -e "To proceed without interactive confirmation, pass ${BOLD}--confirm${NC} (or ${BOLD}--force${NC})." >&2
        exit 1
      fi

      if [ "$USER_CONFIRM" = "yes" ]; then
        echo -e "  ${GREEN}✓ Confirmation received ('yes'). Proceeding...${NC}\n"
      else
        echo -e "\n${RED}Deployment aborted by user.${NC}\n" >&2
        exit 1
      fi
    fi
  fi
else
  # Action: test-container (In-container integration test)
  if [ "$ACTION" = "test-container" ]; then
    TEST_HOSTS=()
    for arg in "${FILTERED_ARGS[@]}"; do
      if [ "$arg" != "test-container" ]; then
        TEST_HOSTS+=("$(normalize_host_alias "${arg%.local}")")
      fi
    done
    if [ ${#TEST_HOSTS[@]} -gt 0 ]; then
      exec /workspace/tests/test-systemd-container.sh "${TEST_HOSTS[@]}"
    else
      exec /workspace/tests/test-systemd-container.sh
    fi
  fi

  # For local-only actions (build-only, image)
  TARGET_HOST="${TARGET_HOST:-kir-pi-primary}"

  echo -e "${BLUE}${BOLD}================================================================${NC}"
  echo -e "${BLUE}${BOLD}   Raspberry Pi NixOS Host Builder (Docker)                      ${NC}"
  echo -e "${BLUE}${BOLD}================================================================${NC}"
  echo -e "  Target Config : ${BOLD}$TARGET_HOST${NC}"
  echo -e "  Action        : ${BOLD}$ACTION${NC}"
  echo -e "  Flake Source  : ${BOLD}$FLAKE_REF${NC}"
  echo -e "${BLUE}----------------------------------------------------------------${NC}"
fi

# Verify TARGET_HOST exists in flake
if ! nix eval --extra-experimental-features "nix-command flakes" "${FLAKE_REF}#nixosConfigurations.${TARGET_HOST}.config.networking.hostName" >/dev/null 2>&1; then
  echo -e "${RED}Error: NixOS configuration '${TARGET_HOST}' not found in flake (${FLAKE_REF})!${NC}" >&2
  echo -e "  Available configurations in flake:" >&2
  echo -e "    - kir-pi-primary" >&2
  echo -e "    - kir-pi-secondary" >&2
  echo -e "    - ott-pi-primary" >&2
  echo -e "    - kir-s26-ultra" >&2
  echo -e "    - kir-pixel9-pro" >&2
  exit 1
fi

# ------------------------------------------------------------------------------
# Action: image (Build bootable SD card image)
# ------------------------------------------------------------------------------
if [ "$ACTION" = "image" ]; then
  if [[ "$TARGET_HOST" == "kir-s26-ultra" || "$TARGET_HOST" == "kir-pixel9-pro" ]]; then
    echo -e "${RED}Error: '${TARGET_HOST}' is a Podroid container target, not a bare-metal SD image target.${NC}" >&2
    echo -e "Use './docker/podroid-bootstrap.sh' for initial install or 'switch' for updates." >&2
    exit 1
  fi
  echo -e "\n${GREEN}==> Building bootable SD card image for ${TARGET_HOST}...${NC}"
  OUTPUT_DIR="/workspace/output"
  if [ ! -d "/workspace" ]; then
    OUTPUT_DIR="/tmp/output"
  fi
  mkdir -p "$OUTPUT_DIR"
  nix build \
    --extra-experimental-features "nix-command flakes" \
    --option extra-platforms "aarch64-linux armv7l-linux" \
    --out-link "${OUTPUT_DIR}/${TARGET_HOST}-sd-image" \
    "${FLAKE_REF}#packages.aarch64-linux.${TARGET_HOST}-image"

  echo -e "\n${GREEN}${BOLD}==> SD Card Image Built Successfully!${NC}"
  IMAGE_FILE=$(find "${OUTPUT_DIR}/${TARGET_HOST}-sd-image" -name "*.img.zst" -o -name "*.img" 2>/dev/null | head -n 1 || true)
  if [ -n "$IMAGE_FILE" ]; then
    HOST_IMAGE_NAME="$(basename "$IMAGE_FILE")"
    cp -L "$IMAGE_FILE" "${OUTPUT_DIR}/${HOST_IMAGE_NAME}" 2>/dev/null || true
    echo -e "  Image Location: ${BOLD}${OUTPUT_DIR}/${HOST_IMAGE_NAME}${NC}"
    echo -e "  To flash to an SD card (e.g. /dev/sdX):"
    echo -e "    zstdcat ${OUTPUT_DIR}/${HOST_IMAGE_NAME} | sudo dd of=/dev/sdX bs=4M status=progress conv=fsync"
  else
    echo -e "  Image outputs available in: ${BOLD}${OUTPUT_DIR}/${TARGET_HOST}-sd-image${NC}"
  fi
  exit 0
fi

# ------------------------------------------------------------------------------
# Action: build-only (Compile / evaluate without deploying)
# ------------------------------------------------------------------------------
if [[ "$ACTION" == "build-only" || "$ACTION" == "build" ]]; then
  echo -e "\n${GREEN}==> Building NixOS system toplevel for ${TARGET_HOST} locally on host...${NC}"
  TOPLEVEL=$(nix build \
    --extra-experimental-features "nix-command flakes" \
    --option extra-platforms "aarch64-linux armv7l-linux" \
    --no-link \
    --print-out-paths \
    "${FLAKE_REF}#nixosConfigurations.${TARGET_HOST}.config.system.build.toplevel")

  echo -e "\n${GREEN}${BOLD}==> Build Completed Successfully!${NC}"
  echo -e "  System Toplevel: ${BOLD}$TOPLEVEL${NC}"
  echo -e "  The system closure is now compiled and cached in the Docker Nix store volume."
  exit 0
fi

# ------------------------------------------------------------------------------
# Build on Host (Fast Host CPU, Host RAM, Host Network)
# ------------------------------------------------------------------------------
echo -e "\n${GREEN}==> Step 2/5: Building NixOS system toplevel on host (${TARGET_HOST})...${NC}"
START_TIME=$(date +%s)

TOPLEVEL=$(nix build \
  --extra-experimental-features "nix-command flakes" \
  --option extra-platforms "aarch64-linux armv7l-linux" \
  --no-link \
  --print-out-paths \
  "${FLAKE_REF}#nixosConfigurations.${TARGET_HOST}.config.system.build.toplevel")

BUILD_DURATION=$(( $(date +%s) - START_TIME ))
echo -e "  Host build finished in ${BOLD}${BUILD_DURATION}s${NC}: $TOPLEVEL"

# ------------------------------------------------------------------------------
# SD Card Zero-Wear Protection: Remount target / and /boot/firmware RW
# Set cleanup trap to ensure target is ALWAYS restored to Read-Only and watchdog
# resumed on exit/error (unless intentionally left paused for a reboot).
# ------------------------------------------------------------------------------
TARGET_REMOUNTED_RW=false
TARGET_WATCHDOG_PAUSED=false
KEEP_WATCHDOG_PAUSED_FOR_REBOOT=false
PREV_GEN=""
cleanup() {
  local EXIT_CODE=$?
  if [ "$TARGET_REMOUNTED_RW" = "true" ]; then
    echo -e "\n${YELLOW}==> [Trap] Restoring ${TARGET_IP} partitions to Read-Only...${NC}"
    ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "sync; mount -o remount,ro /boot/firmware 2>/dev/null || true; mount -o remount,ro / 2>/dev/null || true" 2>/dev/null || true
  fi
  if [ "$TARGET_WATCHDOG_PAUSED" = "true" ] && [ "$KEEP_WATCHDOG_PAUSED_FOR_REBOOT" != "true" ]; then
    echo -e "${YELLOW}==> [Trap] Restoring runtime hardware watchdog & dirty limits on ${TARGET_IP}...${NC}"
    ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "rm -f /run/deploy-in-progress /run/systemd/system.conf.d/99-deploy-watchdog.conf && systemctl daemon-reload && sysctl -w vm.dirty_background_bytes=16777216 vm.dirty_bytes=33554432 >/dev/null 2>&1 || true" 2>/dev/null || true
  fi
  ssh $SSH_OPTS -O exit "${TARGET_USER}@${TARGET_IP}" 2>/dev/null || true
  exit $EXIT_CODE
}
trap cleanup EXIT INT TERM

if [ "${IS_CONTAINER:-false}" != "true" ]; then
  echo -e "\n${GREEN}==> Step 3/5: Remounting target / and /boot/firmware as Read-Write...${NC}"
  ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "mount -o remount,rw / && (mountpoint -q /boot/firmware && mount -o remount,rw /boot/firmware || true)"
  TARGET_REMOUNTED_RW=true
  echo -e "  Target partitions are writable for store updates."
else
  echo -e "\n${GREEN}==> Step 3/5: Container target detected; skipping read-only partition remount.${NC}"
fi

# ------------------------------------------------------------------------------
# Copy Closure to Target Pi
# ------------------------------------------------------------------------------
echo -e "\n${GREEN}==> Step 4/5: Transferring closure deltas to ${TARGET_IP} via SSH...${NC}"
COPY_START=$(date +%s)

if [ "${IS_CONTAINER:-false}" != "true" ]; then
  # Temporarily pause runtime hardware watchdog via RAM-only /run drop-in so heavy SD metadata writes
  # (nix copy / switch / GC) cannot trigger a false-positive watchdog reset.
  # /run/deploy-in-progress also prevents rpi-watchdog-arm.timer from re-arming mid-deploy.
  echo -e "  Pausing runtime hardware watchdog & tightening SD dirty limits during deploy..."
  ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "touch /run/deploy-in-progress && mkdir -p /run/systemd/system.conf.d && printf '[Manager]\nRuntimeWatchdogSec=0\n' > /run/systemd/system.conf.d/99-deploy-watchdog.conf && systemctl daemon-reload && sysctl -w vm.dirty_background_bytes=4194304 vm.dirty_bytes=16777216 >/dev/null 2>&1 || true"
  TARGET_WATCHDOG_PAUSED=true

  if [ "$ACTION" = "boot" ]; then
    PREV_GEN=$(ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "readlink /nix/var/nix/profiles/system 2>/dev/null | sed -n 's/^system-\\([0-9]*\\)-link$/\\1/p'" 2>/dev/null || true)
    if [ -n "$PREV_GEN" ]; then
      echo -e "  Recorded current generation for Level 1 boot rollback: ${BOLD}nixos-${PREV_GEN}-default${NC}"
    fi
  fi
fi

# Use nix copy over SSH (exports NIX_SSHOPTS so all discovered keys and options are used)
export NIX_SSHOPTS="$SSH_OPTS"
nix copy --extra-experimental-features "nix-command flakes" --to "ssh://${TARGET_USER}@${TARGET_IP}" "$TOPLEVEL"

COPY_DURATION=$(( $(date +%s) - COPY_START ))
echo -e "  Transfer completed in ${BOLD}${COPY_DURATION}s${NC}."

# ------------------------------------------------------------------------------
# Activate Configuration on Target
# ------------------------------------------------------------------------------
echo -e "\n${GREEN}==> Step 5/5: Activating configuration (${ACTION}) on ${TARGET_IP}...${NC}"

if [ "${IS_CONTAINER:-false}" != "true" ] && [ "$ACTION" = "switch" ]; then
  # Level 1 live-switch dead-man's switch: test first without touching extlinux.conf,
  # verify fresh SSH + sshd + eth0 gateway reachability, then commit to boot profile.
  echo -e "  Arming 180s dead-man's switch timer (rpi-switch-rollback.timer)..."
  ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "systemctl stop rpi-switch-rollback.timer 2>/dev/null || true; systemctl reset-failed rpi-switch-rollback.service rpi-switch-rollback.timer 2>/dev/null || true; systemd-run --unit=rpi-switch-rollback --on-active=180s --description='Auto-reboot if switch deploy loses connectivity' /run/current-system/sw/bin/systemctl reboot --no-block"

  echo -e "  Testing new configuration live before committing profile..."
  ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "$TOPLEVEL/bin/switch-to-configuration test"

  echo -e "  Verifying fresh SSH, sshd, and eth0 gateway reachability..."
  if ! ssh $SSH_OPTS -o ControlPath=none "${TARGET_USER}@${TARGET_IP}" '
    set -euo pipefail
    systemctl is-active --quiet sshd.service
    gw=$(ip -4 route show default dev eth0 2>/dev/null | awk "{print \$3; exit}")
    [ -n "$gw" ]
    ping -c 2 -W 2 -I eth0 "$gw" >/dev/null
  '; then
    echo -e "${RED}Error: Post-test connectivity check failed! Leaving rpi-switch-rollback.timer armed (auto-reboot in <=180s).${NC}" >&2
    exit 1
  fi

  echo -e "  ${GREEN}✓ Reachability verified! Cancelling dead-man's switch & committing boot generation...${NC}"
  ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "systemctl stop rpi-switch-rollback.timer 2>/dev/null || true; systemctl reset-failed rpi-switch-rollback.service rpi-switch-rollback.timer 2>/dev/null || true"
  ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "nix-env -p /nix/var/nix/profiles/system --set $TOPLEVEL && $TOPLEVEL/bin/switch-to-configuration boot"
  ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "rm -f /run/rpi-check-update.cache 2>/dev/null; rpi-check-update --json >/dev/null 2>&1 || true"
else
  # Set the system profile generation only on mutating activation actions
  if [[ "$ACTION" == "switch" || "$ACTION" == "boot" ]]; then
    ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "nix-env -p /nix/var/nix/profiles/system --set $TOPLEVEL"
  fi

  # Run switch-to-configuration
  if [[ "$ACTION" != "dry-build" ]]; then
    ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "$TOPLEVEL/bin/switch-to-configuration $ACTION"
    # Invalidate stale update cache so the next check immediately reports fresh generation status
    ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "rm -f /run/rpi-check-update.cache 2>/dev/null; rpi-check-update --json >/dev/null 2>&1 || true"
  fi

  # Level 1 boot rollback marker for bare-metal Pis
  if [ "${IS_CONTAINER:-false}" != "true" ] && [ "$ACTION" = "boot" ]; then
    NEW_GEN=$(ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "readlink /nix/var/nix/profiles/system 2>/dev/null | sed -n 's/^system-\\([0-9]*\\)-link$/\\1/p'" 2>/dev/null || true)
    if [ -n "$PREV_GEN" ] && [ "$PREV_GEN" != "$NEW_GEN" ]; then
      if ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "grep -q '^LABEL nixos-${PREV_GEN}-default\$' /boot/extlinux/extlinux.conf"; then
        echo -e "  Writing Level 1 boot rollback marker -> ${BOLD}nixos-${PREV_GEN}-default${NC}"
        ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "printf 'FALLBACK_LABEL=nixos-${PREV_GEN}-default\nTARGET_LABEL=nixos-default\nTARGET_SYSTEM=${TOPLEVEL}\n' > /boot/extlinux/.rollback-target && sync"
      else
        echo -e "  ${YELLOW}Warning: Previous generation label nixos-${PREV_GEN}-default not found in extlinux.conf; rollback marker not written.${NC}"
      fi
    fi
    if [ "$REBOOT" = "true" ]; then
      KEEP_WATCHDOG_PAUSED_FOR_REBOOT=true
    fi
  fi
fi

# Automated garbage collection: prune historical generations to keep only latest 3 while root is RW
if [[ "$ACTION" == "switch" || "$ACTION" == "boot" ]]; then
  echo -e "\n${GREEN}==> Pruning historical generations (retaining latest 3) and collecting garbage...${NC}"
  ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "find /nix/var/nix/gcroots/auto -xtype l -delete 2>/dev/null || true; nix-env -p /nix/var/nix/profiles/system --delete-generations +3 2>/dev/null || true; if command -v ionice >/dev/null 2>&1; then nice -n 19 ionice -c 3 nix-collect-garbage 2>&1 | tail -n 5 || true; else nice -n 19 nix-collect-garbage 2>&1 | tail -n 5 || true; fi; docker image prune -f 2>/dev/null || true"
fi

if [ "${IS_CONTAINER:-false}" != "true" ]; then
  # Commit any pending overlay changes to SD card if tool is installed
  ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "if command -v rpi-persist-save >/dev/null 2>&1; then rpi-persist-save || true; fi"

  # Sync disks and restore Read-Only protection
  echo -e "\n${GREEN}==> Restoring SD card Read-Only protection...${NC}"
  ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "sync && mount -o remount,ro /boot/firmware 2>/dev/null || true; mount -o remount,ro / 2>/dev/null || true"
  TARGET_REMOUNTED_RW=false
  echo -e "  Root and firmware partitions restored to Read-Only."

  # Re-arm runtime hardware watchdog and restore normal SD dirty limits unless rebooting
  if [ "$TARGET_WATCHDOG_PAUSED" = "true" ] && [ "$KEEP_WATCHDOG_PAUSED_FOR_REBOOT" != "true" ]; then
    echo -e "  Re-arming runtime hardware watchdog & restoring normal SD dirty limits..."
    ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "rm -f /run/deploy-in-progress /run/systemd/system.conf.d/99-deploy-watchdog.conf && systemctl daemon-reload && sysctl -w vm.dirty_background_bytes=16777216 vm.dirty_bytes=33554432 >/dev/null 2>&1 || true"
    TARGET_WATCHDOG_PAUSED=false
  elif [ "$KEEP_WATCHDOG_PAUSED_FOR_REBOOT" = "true" ]; then
    echo -e "  Keeping runtime hardware watchdog disarmed through reboot (rpi-watchdog-arm.timer will arm it 5min after boot)."
  fi
fi

TOTAL_DURATION=$(( $(date +%s) - START_TIME ))

# Reboot if action is 'boot' or REBOOT=true (bare-metal targets only)
if [[ "$ACTION" == "boot" && "$REBOOT" == "true" ]]; then
  if [ "${IS_CONTAINER:-false}" = "true" ]; then
    echo -e "\n${GREEN}${BOLD}==> Boot Generation Updated (Container Target)!${NC}"
    echo -e "  New generation will activate on next 'docker restart nixos-system' (or re-run with 'switch' for live reload)."
  else
    echo -e "\n${GREEN}${BOLD}==> Rebuild Successful! Triggering clean reboot on ${TARGET_IP}...${NC}"
    ssh $SSH_OPTS "${TARGET_USER}@${TARGET_IP}" "sleep 1 && reboot" 2>/dev/null || true
    echo -e "  Reboot command issued. The node (${TARGET_HOST}) will boot into the new generation in ~30 seconds."
  fi
else
  echo -e "\n${GREEN}${BOLD}==> Deployment Complete!${NC}"
  echo -e "  Action '$ACTION' applied successfully in ${BOLD}${TOTAL_DURATION}s${NC}."
fi

echo -e "\n${BLUE}${BOLD}================================================================${NC}"
echo -e "${GREEN}${BOLD}   Update Successfully Deployed to ${TARGET_HOST}!              ${NC}"
echo -e "${BLUE}${BOLD}================================================================${NC}\n"
