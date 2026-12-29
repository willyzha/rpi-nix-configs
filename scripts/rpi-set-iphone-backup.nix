{ pkgs }:

pkgs.writeShellScriptBin "rpi-set-iphone-backup" ''
  #!/usr/bin/env bash
  set -euo pipefail

  if [ "''${EUID:-$(id -u)}" -ne 0 ]; then
    echo "Error: Please run as root (e.g. sudo rpi-set-iphone-backup [DEVICES] [WORKER_TOKEN] [DISCORD_WEBHOOK])" >&2
    exit 1
  fi

  ENV_FILE="/persist/secrets/iphone-backup.env"
  DEFAULT_WORKER_URL="http://192.168.1.10:9872"
  DEFAULT_DEVICES="willy-iphone=192.168.1.50"

  mkdir -p /persist/secrets
  chmod 700 /persist/secrets

  read_env_val() {
    local key="$1"
    if [ -f "$ENV_FILE" ]; then
      grep -E "^''${key}=" "$ENV_FILE" | head -n 1 | cut -d= -f2- | tr -d '\r\n"' || true
    fi
  }

  CURRENT_DEVICES=$(read_env_val "DEVICES")
  CURRENT_WORKER_URL=$(read_env_val "WORKER_URL")
  CURRENT_TOKEN=$(read_env_val "WORKER_AUTH_TOKEN")
  CURRENT_COORD_TOKEN=$(read_env_val "COORDINATOR_AUTH_TOKEN")
  CURRENT_WEBHOOK=$(read_env_val "DISCORD_WEBHOOK_URL")

  if [ -z "$CURRENT_WORKER_URL" ]; then
    CURRENT_WORKER_URL="$DEFAULT_WORKER_URL"
  fi
  if [ "$CURRENT_TOKEN" = "changeme" ]; then
    CURRENT_TOKEN=""
  fi

  DEVICES=""
  WORKER_URL="$CURRENT_WORKER_URL"
  TOKEN=""
  COORD_TOKEN="$CURRENT_COORD_TOKEN"
  WEBHOOK=""

  if [ $# -gt 0 ]; then
    DEVICES="$1"
    if [ $# -gt 1 ]; then
      TOKEN="$2"
    else
      TOKEN="$CURRENT_TOKEN"
    fi
    if [ $# -gt 2 ]; then
      WEBHOOK="$3"
    else
      WEBHOOK="$CURRENT_WEBHOOK"
    fi
  else
    echo "=================================================="
    echo "     iPhone Backup Coordinator Setup Wizard       "
    echo "=================================================="
    echo "Configures Unraid worker credentials, monitored iOS"
    echo "devices, and optional Discord alerts in /persist."
    echo ""

    DISPLAY_DEVICES="''${CURRENT_DEVICES:-$DEFAULT_DEVICES}"
    read -rp "Enter DEVICES (comma-separated name=ip) [$DISPLAY_DEVICES]: " INPUT_DEVICES
    DEVICES="''${INPUT_DEVICES:-$CURRENT_DEVICES}"

    read -rp "Enter Unraid Worker URL [$CURRENT_WORKER_URL]: " INPUT_URL
    WORKER_URL="''${INPUT_URL:-$CURRENT_WORKER_URL}"

    PROMPT_TOKEN="Enter Worker Bearer Auth Token"
    if [ -n "$CURRENT_TOKEN" ]; then
      MASKED_TOKEN="''${CURRENT_TOKEN:0:4}...''${CURRENT_TOKEN: -4}"
      PROMPT_TOKEN="$PROMPT_TOKEN [current: $MASKED_TOKEN, press Enter to keep]"
    fi
    read -rsp "$PROMPT_TOKEN: " INPUT_TOKEN
    echo ""
    TOKEN="''${INPUT_TOKEN:-$CURRENT_TOKEN}"

    PROMPT_COORD="Enter Coordinator /trigger Token (optional, Enter = reuse Worker Token)"
    if [ -n "$CURRENT_COORD_TOKEN" ]; then
      MASKED_COORD="''${CURRENT_COORD_TOKEN:0:4}...''${CURRENT_COORD_TOKEN: -4}"
      PROMPT_COORD="Enter Coordinator /trigger Token [current: $MASKED_COORD, Enter to keep]"
    fi
    read -rsp "$PROMPT_COORD: " INPUT_COORD
    echo ""
    COORD_TOKEN="''${INPUT_COORD:-$CURRENT_COORD_TOKEN}"

    PROMPT_WEBHOOK="Enter Discord Webhook URL (optional)"
    if [ -n "$CURRENT_WEBHOOK" ]; then
      PROMPT_WEBHOOK="$PROMPT_WEBHOOK [configured, press Enter to keep]"
    fi
    read -rsp "$PROMPT_WEBHOOK: " INPUT_WEBHOOK
    echo ""
    WEBHOOK="''${INPUT_WEBHOOK:-$CURRENT_WEBHOOK}"
  fi

  if [ -z "$DEVICES" ]; then
    echo "Error: DEVICES cannot be empty (example: willy-iphone=192.168.1.50)." >&2
    exit 1
  fi

  if [ -z "$TOKEN" ] || [ "$TOKEN" = "changeme" ]; then
    echo "Error: WORKER_AUTH_TOKEN cannot be empty or 'changeme'." >&2
    exit 1
  fi

  DEVICES=$(echo "$DEVICES" | tr -d '[:space:]')
  WORKER_URL="''${WORKER_URL:-$DEFAULT_WORKER_URL}"

  cat <<EOF > "$ENV_FILE"
DEVICES=$DEVICES
WORKER_URL=$WORKER_URL
WORKER_AUTH_TOKEN=$TOKEN
COORDINATOR_AUTH_TOKEN=$COORD_TOKEN
DISCORD_WEBHOOK_URL=$WEBHOOK
EOF
  chmod 600 "$ENV_FILE"
  echo "==> Stored configuration in $ENV_FILE"

  if command -v rpi-persist-save >/dev/null 2>&1; then
    echo "==> Committing secret to physical SD card (/persist-raw)..."
    rpi-persist-save secrets/iphone-backup.env
  fi

  if systemctl list-unit-files | grep -q iphone-backup-coordinator.service; then
    echo "==> Restarting iphone-backup-coordinator.service..."
    systemctl reset-failed iphone-backup-coordinator.service 2>/dev/null || true
    systemctl restart iphone-backup-coordinator.service 2>/dev/null || true
    sleep 2

    echo ""
    echo "--------------------------------------------------"
    echo " Live Service Execution Log:"
    echo "--------------------------------------------------"
    journalctl -u iphone-backup-coordinator.service -n 12 --no-pager || true
    echo "--------------------------------------------------"
  fi

  echo ""
  echo "==> iPhone Backup Coordinator configuration saved and persisted!"
''
