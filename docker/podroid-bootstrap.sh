#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Initial NixOS System Container Bootstrap for Samsung Galaxy S26 Ultra (Podroid)
# Streams the compiled aarch64 NixOS closure to /mnt/persist/nix over Podroid's
# Dropbear SSH (port 9922), registers the Nix DB, and installs a persistent OpenRC
# service that launches the NixOS systemd container and forwards SSH port 2222.
# ==============================================================================

TARGET_IP="${1:-192.168.1.14}"
PODROID_PORT="${PODROID_PORT:-9922}"
NIXOS_PORT="${NIXOS_PORT:-2222}"
if [ -n "${2:-}" ]; then
  TARGET_HOST="$2"
elif [ -z "${TARGET_HOST:-}" ]; then
  case "$TARGET_IP" in
    192.168.1.14) TARGET_HOST="kir-s26-ultra" ;;
    192.168.1.15) TARGET_HOST="kir-pixel9-pro" ;;
    *)
      echo "Error: Unknown Podroid IP '${TARGET_IP}'. Pass TARGET_HOST as 2nd arg or env var." >&2
      exit 1
      ;;
  esac
fi

echo "==> Bootstrap Target: ${TARGET_HOST} @ ${TARGET_IP} (Podroid :${PODROID_PORT}, NixOS :${NIXOS_PORT})"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_DIR"

if docker compose version >/dev/null 2>&1; then
  COMPOSE_CMD="docker compose"
elif command -v docker-compose >/dev/null 2>&1; then
  COMPOSE_CMD="docker-compose"
else
  echo "Error: Docker Compose is required on the host." >&2
  exit 1
fi

COMPOSE_RUN_FLAGS=(--rm -T --entrypoint bash)
if [ -f /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
  COMPOSE_RUN_FLAGS+=(--no-deps)
fi

SSH_OPTS="-p ${PODROID_PORT} -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/tmp/podroid_known_hosts -o ConnectTimeout=15 -o ServerAliveInterval=30"
if [ -n "${SSH_KEY:-}" ] && [ -f "$SSH_KEY" ]; then
  SSH_OPTS="$SSH_OPTS -i $SSH_KEY -o IdentitiesOnly=yes"
fi

podroid_ssh() {
  if [ -n "${PODROID_SSH_PASS:-}" ]; then
    if ! command -v sshpass >/dev/null 2>&1; then
      echo "Error: PODROID_SSH_PASS is set, but 'sshpass' is not installed." >&2
      exit 1
    fi
    SSHPASS="$PODROID_SSH_PASS" sshpass -e ssh $SSH_OPTS "root@${TARGET_IP}" "$@"
  else
    ssh $SSH_OPTS "root@${TARGET_IP}" "$@"
  fi
}

echo "==> [1/6] Verifying connectivity to Podroid VM (${TARGET_IP}:${PODROID_PORT})..."
if ! podroid_ssh "true"; then
  echo "Error: Could not connect to root@${TARGET_IP}:${PODROID_PORT}." >&2
  echo "Set PODROID_SSH_PASS or configure SSH keys on Podroid first." >&2
  exit 1
fi

echo "==> [2/6] Building NixOS system closure for '${TARGET_HOST}' in Docker..."
BUILD_INFO=$($COMPOSE_CMD run "${COMPOSE_RUN_FLAGS[@]}" rebuild -c "
  set -euo pipefail
  TOPLEVEL=\$(nix build --extra-experimental-features 'nix-command flakes' --option extra-platforms 'aarch64-linux armv7l-linux' --no-link --print-out-paths '/workspace#nixosConfigurations.${TARGET_HOST}.config.system.build.toplevel')
  NIX_PKG=\$(nix eval --extra-experimental-features 'nix-command flakes' --raw '/workspace#nixosConfigurations.${TARGET_HOST}.config.nix.package.outPath')
  echo \"TOPLEVEL=\$TOPLEVEL\"
  echo \"NIX_PKG=\$NIX_PKG\"
")

TOPLEVEL=$(echo "$BUILD_INFO" | awk -F= '/^TOPLEVEL=/{print $2}')
NIX_PKG=$(echo "$BUILD_INFO" | awk -F= '/^NIX_PKG=/{print $2}')

if [ -z "$TOPLEVEL" ] || [ -z "$NIX_PKG" ]; then
  echo "Error: Failed to build '${TARGET_HOST}' toplevel or resolve nix package path." >&2
  echo "$BUILD_INFO" >&2
  exit 1
fi

echo "  Toplevel : $TOPLEVEL"
echo "  Nix Pkg  : $NIX_PKG"

echo "==> [3/6] Preparing persistent directories and scratch base image on Podroid..."
podroid_ssh "
  set -eu
  mkdir -p \
    /mnt/persist/nix/store \
    /mnt/persist/nix/var/nix/profiles \
    /mnt/persist/nix/var/nix/gcroots \
    /mnt/persist/nix/var/nix/db \
    /mnt/persist/nixos/persist/secrets \
    /mnt/persist/nixos/persist/etc/ssh \
    /mnt/persist/nixos/var/lib/tailscale
  chmod 700 /mnt/persist/nixos/persist/secrets

  TMPD=\$(mktemp -d)
  mkdir -p \
    \"\$TMPD/nix\" \"\$TMPD/etc\" \"\$TMPD/run\" \"\$TMPD/tmp\" \
    \"\$TMPD/proc\" \"\$TMPD/sys\" \"\$TMPD/dev\" \
    \"\$TMPD/var/lib/tailscale\" \"\$TMPD/persist\" \
    \"\$TMPD/root\" \"\$TMPD/home\"
  chmod 1777 \"\$TMPD/tmp\"
  chmod 0700 \"\$TMPD/root\"
  tar -cf - -C \"\$TMPD\" . | docker import --change 'ENTRYPOINT [\"/nix/var/nix/profiles/system/init\"]' - nixos-podroid-base:latest >/dev/null
  rm -rf \"\$TMPD\"
"

echo "==> [4/6] Streaming Nix closure and registration DB to /mnt/persist/nix (this may take a minute)..."
$COMPOSE_CMD run "${COMPOSE_RUN_FLAGS[@]}" rebuild -c "
  set -euo pipefail
  nix-store -qR '$TOPLEVEL' | while IFS= read -r p; do printf '%s\n' \"\${p#/nix/store/}\"; done | tar -cf - -C /nix/store -T - | gzip -1
" | podroid_ssh "gzip -dc | tar -xf - -C /mnt/persist/nix/store"

$COMPOSE_CMD run "${COMPOSE_RUN_FLAGS[@]}" rebuild -c "
  set -euo pipefail
  nix-store --dump-db \$(nix-store -qR '$TOPLEVEL')
" | podroid_ssh "cat > /mnt/persist/nix/initial-registration"

echo "==> [5/6] Registering Nix store DB and system profile on Podroid..."
podroid_ssh "
  set -eu
  docker run --rm \
    -v /mnt/persist/nix:/nix \
    --entrypoint '$TOPLEVEL/sw/bin/bash' \
    nixos-podroid-base:latest -c '
      set -euo pipefail
      export PATH=\"${NIX_PKG}/bin:${TOPLEVEL}/sw/bin\"
      nix-store --load-db < /nix/initial-registration
      nix-env -p /nix/var/nix/profiles/system --set \"$TOPLEVEL\"
      rm -f /nix/initial-registration
    '
"

echo "==> [6/6] Installing OpenRC service '/etc/init.d/nixos-podroid' and starting container..."
podroid_ssh "
  set -eu
  cat <<'EOF' > /etc/init.d/nixos-podroid
#!/sbin/openrc-run
description=\"NixOS System Container (${TARGET_HOST})\"

depend() {
    need docker podroid-hostd
    after podroid-network podroid-vsock
}

start() {
    ebegin \"Launching NixOS system container (${TARGET_HOST}) asynchronously\"
    (
        sleep 2
        if docker inspect nixos-system >/dev/null 2>&1; then
            docker start nixos-system
        else
            docker run -d \
                --name nixos-system \
                --hostname ${TARGET_HOST} \
                --add-host ${TARGET_HOST}:127.0.0.1 \
                --restart unless-stopped \
                --privileged \
                --cgroupns=private \
                --network=host \
                --stop-signal=SIGRTMIN+3 \
                -e container=docker \
                --tmpfs /run:rw,nosuid,nodev,exec,size=128m \
                --tmpfs /run/lock:rw,nosuid,nodev,noexec,size=16m \
                --tmpfs /tmp:rw,nosuid,nodev,exec,size=256m \
                -v /mnt/persist/nix:/nix \
                -v /mnt/persist/nixos/persist:/persist \
                -v /mnt/persist/nixos/var/lib/tailscale:/var/lib/tailscale \
                -v /var/run/docker.sock:/mnt/docker.sock \
                nixos-podroid-base:latest
        fi
        sleep 2
        timeout 5 /usr/local/bin/podroid-forward add ${NIXOS_PORT} ${NIXOS_PORT} tcp >/dev/null 2>&1 || true
        if [ -f /mnt/persist/nixos/podroid-forwards.conf ]; then
            while read -r hport gport proto _; do
                case \"\$hport\" in
                    \"\"|\\#*) continue ;;
                esac
                timeout 5 /usr/local/bin/podroid-forward add \"\$hport\" \"\$gport\" \"\${proto:-tcp}\" >/dev/null 2>&1 || true
            done < /mnt/persist/nixos/podroid-forwards.conf
        fi
    ) </dev/null >/var/log/nixos-podroid.log 2>&1 &
    eend 0
}

stop() {
    ebegin \"Stopping NixOS system container (${TARGET_HOST})\"
    docker stop -t 30 nixos-system || true
    eend \$?
}
EOF
  chmod +x /etc/init.d/nixos-podroid
  rc-update add nixos-podroid default >/dev/null 2>&1 || true

  # Stop/remove any previous nixos-system container so updated volume/runtime flags apply cleanly
  rc-service nixos-podroid stop >/dev/null 2>&1 || true
  docker rm -f nixos-system >/dev/null 2>&1 || true
  rc-service nixos-podroid start
"

echo "==> Waiting for NixOS sshd on ${TARGET_IP}:${NIXOS_PORT}..."
READY=false
for _ in $(seq 1 30); do
  if ssh -p "${NIXOS_PORT}" -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=3 "root@${TARGET_IP}" "true" 2>/dev/null; then
    READY=true
    break
  fi
  sleep 2
done

if [ "$READY" = "true" ]; then
  echo ""
  echo "================================================================"
  echo "  ✓ NixOS container (${TARGET_HOST}) is up and reachable!"
  echo "    SSH:     ssh -p ${NIXOS_PORT} root@${TARGET_IP}"
  echo "    Deploy:  ./docker-rebuild.sh ${TARGET_HOST} switch"
  echo "================================================================"
else
  echo "Error: Timed out waiting for NixOS sshd on ${TARGET_IP}:${NIXOS_PORT}." >&2
  podroid_ssh "docker ps -a && docker logs --tail 40 nixos-system" || true
  exit 1
fi
