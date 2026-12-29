{ pkgs }:

pkgs.writeShellScriptBin "rpi-set-swag" ''
  #!/usr/bin/env bash
  set -euo pipefail
  if [ "$EUID" -ne 0 ]; then
    echo "Error: Please run as root (e.g. sudo rpi-set-swag)" >&2
    exit 1
  fi

  echo "=========================================="
  echo "    SWAG Reverse Proxy Setup Wizard       "
  echo "=========================================="
  echo "All inputs are stored locally in /persist and NEVER tracked by Git."
  echo

  # 1. Domain URL
  CURRENT_URL=""
  if [ -f /persist/secrets/swag.env ]; then
    CURRENT_URL=$(grep -E '^URL=' /persist/secrets/swag.env | cut -d= -f2- || true)
  fi
  read -rp "Enter Root Domain (e.g. example.com) [$CURRENT_URL]: " INPUT_URL
  URL="''${INPUT_URL:-$CURRENT_URL}"
  if [ -z "$URL" ]; then
    echo "Error: Domain URL cannot be empty." >&2
    exit 1
  fi

  # 2. Contact Email
  CURRENT_EMAIL=""
  if [ -f /persist/secrets/swag.env ]; then
    CURRENT_EMAIL=$(grep -E '^EMAIL=' /persist/secrets/swag.env | cut -d= -f2- || true)
  fi
  read -rp "Enter Email for Let's Encrypt [$CURRENT_EMAIL]: " INPUT_EMAIL
  EMAIL="''${INPUT_EMAIL:-$CURRENT_EMAIL}"
  if [ -z "$EMAIL" ]; then
    echo "Error: Email cannot be empty." >&2
    exit 1
  fi

  # Cloudflare DNS setup for Kirkland
  mkdir -p /persist/secrets
  cat <<EOF > /persist/secrets/swag.env
URL=$URL
EMAIL=$EMAIL
EOF
  chmod 600 /persist/secrets/swag.env
  echo "==> Stored URL and EMAIL in /persist/secrets/swag.env"

  # 3. Cloudflare API Token
  CF_DIR="/persist/docker/swag/config/dns-conf"
  CF_INI="$CF_DIR/cloudflare.ini"
  mkdir -p "$CF_DIR"
  CURRENT_TOKEN=""
  if [ -f "$CF_INI" ]; then
    CURRENT_TOKEN=$(grep -E 'dns_cloudflare_api_token' "$CF_INI" | awk -F= '{gsub(/[ \t]/,"",$2); print $2}' || true)
  fi

  PROMPT_TEXT="Enter Cloudflare API Token"
  if [ -n "$CURRENT_TOKEN" ]; then
    PROMPT_TEXT="$PROMPT_TEXT [press Enter to keep existing token]"
  fi
  read -rsp "$PROMPT_TEXT: " INPUT_TOKEN
  echo

  TOKEN="''${INPUT_TOKEN:-$CURRENT_TOKEN}"
  if [ -n "$TOKEN" ]; then
    cat <<EOF > "$CF_INI"
dns_cloudflare_api_token = $TOKEN
EOF
    chmod 600 "$CF_INI"
    echo -n "$TOKEN" > /persist/secrets/cloudflare-api-token
    chmod 600 /persist/secrets/cloudflare-api-token

    # Update CLOUDFLARE_API_TOKEN in-place while preserving CLOUDFLARE_DOMAINS etc.
    CF_ENV="/persist/secrets/cloudflare.env"
    if [ -f "$CF_ENV" ]; then
      grep -v -E '^[[:space:]]*CLOUDFLARE_API_TOKEN=' "$CF_ENV" > "$CF_ENV.tmp" || true
      printf 'CLOUDFLARE_API_TOKEN=%s\n' "$TOKEN" >> "$CF_ENV.tmp"
      mv "$CF_ENV.tmp" "$CF_ENV"
    else
      printf 'CLOUDFLARE_API_TOKEN=%s\n' "$TOKEN" > "$CF_ENV"
    fi
    chmod 600 "$CF_ENV"
    echo "==> Stored Cloudflare token in $CF_INI and $CF_ENV"
  fi

  # 4. Proxy Configurations Check & Reminder
  PROXY_CONFS_DIR="/persist/docker/swag/config/nginx/proxy-confs"
  mkdir -p "$PROXY_CONFS_DIR"
  echo
  echo "=========================================="
  echo "    Proxy Configurations (Nginx)          "
  echo "=========================================="
  CONF_COUNT=$(find "$PROXY_CONFS_DIR" -maxdepth 1 -name "*.conf" 2>/dev/null | wc -l)
  if [ "$CONF_COUNT" -eq 0 ]; then
    echo "NOTICE: No active proxy configuration files found in:"
    echo "  $PROXY_CONFS_DIR"
    echo
    echo "REMINDER: Place your *.subdomain.conf files in that directory to reverse proxy your services."
    echo "Example:"
    echo "  sudo cp /path/to/my-service.subdomain.conf $PROXY_CONFS_DIR/"
    echo "Or copy from pi-primary:"
    echo "  sudo scp pi@192.168.1.11:$PROXY_CONFS_DIR/*.subdomain.conf $PROXY_CONFS_DIR/"
    echo
  else
    echo "Found $CONF_COUNT active proxy configuration file(s) in:"
    echo "  $PROXY_CONFS_DIR"
    ls -1 "$PROXY_CONFS_DIR"/*.conf 2>/dev/null | sed 's/^/  - /'

    if [ -f "$PROXY_CONFS_DIR/unraid.subdomain.conf" ]; then
      echo
      echo "  ⚠️ WARNING: unraid.subdomain.conf detected without enforced authentication!"
      echo "     Exposing Unraid directly to WAN is strongly discouraged due to WebGUI/PHP CVEs."
      echo "     Access Unraid via Tailscale/WireGuard or rename to unraid.subdomain.conf.disabled."
    fi
  fi

  # 5. Security Hardening: Disable internal PHP execution in default.conf (pure reverse proxy mode)
  SITE_CONF="/persist/docker/swag/config/nginx/site-confs/default.conf"
  if [ -f "$SITE_CONF" ]; then
    echo "==> Hardening Nginx site configuration (disabling PHP execution)..."
    sed -i 's/index index.html index.htm index.php;/index index.html index.htm;/g' "$SITE_CONF"
    sed -i 's/fastcgi_pass 127\.0\.0\.1:9000;/return 404; # disabled PHP-FPM for security/g' "$SITE_CONF"
  fi

  # 6. Ensure logrotate configs exist (required by Docker volume mounts and tmpfs RAM log cap)
  LOGROTATE_DIR="/persist/docker/swag/logrotate"
  mkdir -p "$LOGROTATE_DIR/logrotate.d"
  if [ ! -s "$LOGROTATE_DIR/logrotate.conf" ]; then
    cat <<'EOF' > "$LOGROTATE_DIR/logrotate.conf"
daily
rotate 3
maxsize 2M
compress
missingok
notifempty

include /etc/logrotate.d
EOF
    chmod 644 "$LOGROTATE_DIR/logrotate.conf"
  fi
  if [ ! -s "$LOGROTATE_DIR/logrotate.d/nginx" ]; then
    cat <<'EOF' > "$LOGROTATE_DIR/logrotate.d/nginx"
/config/log/nginx/*.log {
    su abc abc
    daily
    rotate 3
    maxsize 2M
    missingok
    notifempty
    compress
    create 0644 abc abc
    sharedscripts
    postrotate
        [ -s /run/nginx.pid ] && kill -USR1 "$(cat /run/nginx.pid)" || true
    endscript
}
EOF
    chmod 644 "$LOGROTATE_DIR/logrotate.d/nginx"
  fi
  if [ ! -s "$LOGROTATE_DIR/logrotate.d/php-fpm" ]; then
    cat <<'EOF' > "$LOGROTATE_DIR/logrotate.d/php-fpm"
/config/log/php/*.log {
    su abc abc
    daily
    rotate 2
    maxsize 1M
    missingok
    notifempty
    compress
    copytruncate
}
EOF
    chmod 644 "$LOGROTATE_DIR/logrotate.d/php-fpm"
  fi
  if [ ! -s "$LOGROTATE_DIR/logrotate.d/lerotate" ]; then
    cat <<'EOF' > "$LOGROTATE_DIR/logrotate.d/lerotate"
/config/log/letsencrypt/*.log {
    su abc abc
    daily
    rotate 2
    maxsize 1M
    missingok
    notifempty
    compress
    copytruncate
}
EOF
    chmod 644 "$LOGROTATE_DIR/logrotate.d/lerotate"
  fi
  if [ ! -s "$LOGROTATE_DIR/logrotate.d/fail2ban" ]; then
    cat <<'EOF' > "$LOGROTATE_DIR/logrotate.d/fail2ban"
# fail2ban disabled (DISABLE_F2B=true)
EOF
    chmod 644 "$LOGROTATE_DIR/logrotate.d/fail2ban"
  fi

  echo
  echo "==> SWAG credentials, hardened Nginx configs, and volume stubs successfully created in /persist."
  if command -v rpi-persist-save >/dev/null 2>&1; then
    echo "==> Committing SWAG secrets and proxy config to SD card..."
    rpi-persist-save secrets/swag.env secrets/cloudflare.env docker/swag/config/dns-conf docker/swag/config/nginx/proxy-confs docker/swag/config/nginx/site-confs docker/swag/logrotate
  fi
  if systemctl list-unit-files | grep -q cloudflare-dyndns.service; then
    echo "==> Triggering cloudflare-dyndns.service..."
    systemctl restart cloudflare-dyndns.service 2>/dev/null || true
  fi
  if systemctl list-unit-files | grep -q docker-swag.service; then
    echo "==> Resetting failed units and restarting docker-swag.service..."
    systemctl reset-failed docker-swag.service 2>/dev/null || true
    systemctl restart docker-swag.service
    echo
    echo "=========================================="
    echo "    Service Commands & Monitoring         "
    echo "=========================================="
    echo "1. On first run, SWAG requests wildcard SSL certificates via Cloudflare."
    echo "   Monitor live startup and certificate generation with:"
    echo "     sudo docker logs -f swag"
    echo
    echo "2. Once the container is running and initialized, reload Nginx after config edits with:"
    echo "     sudo docker exec swag nginx -s reload"
    echo
    echo "3. To restart or start the SWAG service at any time:"
    echo "     sudo systemctl restart docker-swag"
    echo "=========================================="
  fi
''
