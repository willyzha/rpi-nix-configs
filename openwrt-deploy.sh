#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Declarative Nix -> OpenWrt Config Manager (backup / pull-secrets / diff / switch)
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

BOLD=$'\033[1m'
GREEN=$'\033[0;32m'
BLUE=$'\033[0;34m'
YELLOW=$'\033[1;33m'
RED=$'\033[0;31m'
NC=$'\033[0m'

usage() {
  cat <<'EOF'
Usage: ./openwrt-deploy.sh <command> [host] [--yes]

Commands:
  backup        Save a full `sysupgrade -b` tarball into openwrt/backups/
  pull-secrets  Populate gitignored openwrt/secrets.env from the live router
  diff          Build Nix config, validate via remote UCI, and show semantic diff
  switch        Backup, diff, install missing packages, apply with 75s auto-rollback

Options:
  host          Target router name under openwrt/hosts/ (default: kir-router)
  --yes         Skip confirmation prompt during 'switch'
EOF
  exit 1
}

[ "$#" -lt 1 ] && usage
COMMAND="$1"
shift

HOST="kir-router"
AUTO_YES=false
while [ "$#" -gt 0 ]; do
  case "$1" in
    --yes|-y)
      AUTO_YES=true
      ;;
    -h|--help)
      usage
      ;;
    *)
      HOST="$1"
      ;;
  esac
  shift
done

if [ -f "openwrt/hosts/${HOST}/default.nix" ]; then
  HOST_FILE="openwrt/hosts/${HOST}/default.nix"
elif [ -f "openwrt/hosts/${HOST}.nix" ]; then
  HOST_FILE="openwrt/hosts/${HOST}.nix"
else
  echo -e "${RED}Error: Unknown OpenWrt host '${HOST}' (neither openwrt/hosts/${HOST}/default.nix nor openwrt/hosts/${HOST}.nix found).${NC}" >&2
  exit 1
fi
SECRETS_FILE="openwrt/secrets.env"
BACKUP_DIR="openwrt/backups"

TARGET_IP=$(sed -n 's/^[[:space:]]*targetIp = "\([^"]*\)";/\1/p' "$HOST_FILE" | head -n 1)
if [ -z "$TARGET_IP" ]; then
  echo -e "${RED}Error: Could not determine targetIp from ${HOST_FILE}.${NC}" >&2
  exit 1
fi

SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=8)
SSH_CHECK_OPTS=(-o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=4)

remote_ssh() {
  ssh "${SSH_OPTS[@]}" "root@${TARGET_IP}" "$@"
}

remote_ssh_check() {
  ssh "${SSH_CHECK_OPTS[@]}" "root@${TARGET_IP}" "$@"
}

TMP_DIR=""
cleanup() {
  if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT

nix_arch() {
  case "$(uname -m)" in
    x86_64|amd64) echo "x86_64" ;;
    aarch64|arm64) echo "aarch64" ;;
    *)
      echo -e "${RED}Error: Unsupported host architecture $(uname -m).${NC}" >&2
      exit 1
      ;;
  esac
}

build_nix_output() {
  local out_dir="$1"
  local arch
  arch="$(nix_arch)"
  local attr="packages.${arch}-linux.openwrt-${HOST}"

  echo -e "${BLUE}==> Building declarative OpenWrt config (.#${attr})...${NC}"
  if command -v nix >/dev/null 2>&1; then
    local store_path
    store_path=$(nix build --extra-experimental-features 'nix-command flakes' --no-link --print-out-paths ".#${attr}")
    cp -a "${store_path}/." "$out_dir/"
  else
    local compose_cmd="docker compose"
    if ! docker compose version >/dev/null 2>&1; then
      compose_cmd="docker-compose"
    fi
    $compose_cmd run --rm -T --entrypoint bash rebuild -c "
      set -euo pipefail
      OUT=\$(nix build --extra-experimental-features 'nix-command flakes' --no-link --print-out-paths '/workspace#${attr}')
      tar -cf - -C \"\$OUT\" .
    " | tar -xf - -C "$out_dir"
  fi
  chmod -R u+w "$out_dir"
}

apply_secrets() {
  local out_dir="$1"
  if [ ! -f "$SECRETS_FILE" ]; then
    echo -e "${RED}Error: Missing ${SECRETS_FILE}.${NC}" >&2
    echo "Run: ./openwrt-deploy.sh pull-secrets ${HOST}" >&2
    echo "Or copy openwrt/secrets.env.example -> ${SECRETS_FILE} and fill values." >&2
    exit 1
  fi

  python3 - "$SECRETS_FILE" "$out_dir/etc/config" <<'PY'
import pathlib, re, sys

secrets_path = pathlib.Path(sys.argv[1])
cfg_dir = pathlib.Path(sys.argv[2])

secrets = {}
for raw_line in secrets_path.read_text(encoding="utf-8").splitlines():
    line = raw_line.strip()
    if not line or line.startswith("#") or "=" not in line:
        continue
    k, v = line.split("=", 1)
    secrets[k.strip()] = v

pattern = re.compile(r"@([A-Z0-9_]+)@")
missing = set()

for file_path in sorted(cfg_dir.iterdir()):
    if not file_path.is_file():
        continue
    text = file_path.read_text(encoding="utf-8")
    for match in pattern.finditer(text):
        key = match.group(1)
        if key not in secrets:
            missing.add(key)

if missing:
    print("Error: Missing placeholder keys in openwrt/secrets.env:", file=sys.stderr)
    for k in sorted(missing):
        print(f"  - {k}", file=sys.stderr)
    sys.exit(1)

for file_path in sorted(cfg_dir.iterdir()):
    if not file_path.is_file():
        continue
    text = file_path.read_text(encoding="utf-8")
    replaced = pattern.sub(lambda m: secrets[m.group(1)].replace("'", "'\\''"), text)
    file_path.write_text(replaced, encoding="utf-8")
PY
}

do_backup() {
  mkdir -p "$BACKUP_DIR"
  chmod 700 "$BACKUP_DIR"
  local ts backup_file
  ts="$(date '+%Y%m%d-%H%M%S')"
  backup_file="${BACKUP_DIR}/${HOST}-${ts}.tar.gz"

  echo -e "${BLUE}==> Taking sysupgrade backup from root@${TARGET_IP}...${NC}"
  remote_ssh "sysupgrade -b -" > "$backup_file"
  chmod 600 "$backup_file"
  if [ ! -s "$backup_file" ] || ! gzip -t "$backup_file" 2>/dev/null; then
    rm -f "$backup_file"
    echo -e "${RED}Error: Backup archive failed validation.${NC}" >&2
    exit 1
  fi
  local size
  size=$(du -h "$backup_file" | awk '{print $1}')
  echo -e "${GREEN}✓ Backup saved: ${backup_file} (${size})${NC}"
}

do_pull_secrets() {
  echo -e "${BLUE}==> Pulling live secrets and hardware MACs from root@${TARGET_IP}...${NC}"
  local umask_old
  umask_old=$(umask)
  umask 077

  remote_ssh '
    set -eu
    k_main=$(uci -q get wireless.default_radio0.key || uci -q get wireless.default_radio1.key || true)
    k_private=$(uci -q get wireless.private_radio0.key || uci -q get wireless.private_radio1.key || true)
    k_iot=$(uci -q get wireless.iot_radio0.key || true)
    printf "KV\tWIFI_KEY_MAIN\t%s\n" "$k_main"
    if [ -n "$k_private" ]; then
      printf "KV\tWIFI_KEY_PRIVATE\t%s\n" "$k_private"
    fi
    if [ -n "$k_iot" ]; then
      printf "KV\tWIFI_KEY_IOT\t%s\n" "$k_iot"
    fi

    i=0
    while uci -q get "network.@device[$i]" >/dev/null 2>&1; do
      dname=$(uci -q get "network.@device[$i].name" || true)
      dmac=$(uci -q get "network.@device[$i].macaddr" || true)
      case "$dname" in
        lan1) printf "KV\tMAC_LAN\t%s\n" "$dmac" ;;
        wan)  printf "KV\tMAC_WAN\t%s\n" "$dmac" ;;
      esac
      i=$((i + 1))
    done

    i=0
    while uci -q get "dhcp.@host[$i]" >/dev/null 2>&1; do
      hname=$(uci -q get "dhcp.@host[$i].name" || true)
      hmac=$(uci -q get "dhcp.@host[$i].mac" || true)
      if [ -n "$hname" ] && [ -n "$hmac" ]; then
        printf "HOST\t%s\t%s\n" "$hname" "$hmac"
      fi
      i=$((i + 1))
    done
  ' | python3 -c '
import os, pathlib, re, sys

out = pathlib.Path(sys.argv[1])
existing = {}
if out.exists():
    for raw in out.read_text(encoding="utf-8").splitlines():
        if "=" in raw and not raw.lstrip().startswith("#"):
            ek, ev = raw.split("=", 1)
            existing[ek.strip()] = ev

seen = set()
lines = []
for raw in sys.stdin.read().splitlines():
    parts = raw.split("\t", 2)
    if len(parts) != 3:
        continue
    kind, key, val = parts
    if kind == "HOST":
        norm = re.sub(r"[^A-Z0-9_]", "_", key.upper()).strip("_")
        lines.append(f"MAC_{norm}={val}")
        seen.add(f"MAC_{norm}")
    elif kind == "KV":
        lines.append(f"{key}={val}")
        seen.add(key)

if "WIFI_KEY_PRIVATE" not in seen and "WIFI_KEY_PRIVATE" in existing:
    existing_private = existing["WIFI_KEY_PRIVATE"]
    lines.insert(1 if len(lines) >= 1 else len(lines), f"WIFI_KEY_PRIVATE={existing_private}")
    seen.add("WIFI_KEY_PRIVATE")

if "WIFI_KEY_IOT" not in seen and "WIFI_KEY_IOT" in existing:
    existing_iot = existing["WIFI_KEY_IOT"]
    lines.insert(1 if len(lines) >= 1 else len(lines), f"WIFI_KEY_IOT={existing_iot}")
    seen.add("WIFI_KEY_IOT")

for k, v in existing.items():
    if k not in seen:
        lines.append(f"{k}={v}")

tmp_out = out.with_name(f".{out.name}.tmp.{os.getpid()}")
tmp_out.write_text("\n".join(lines) + "\n", encoding="utf-8")
os.chmod(tmp_out, 0o600)
os.replace(tmp_out, out)
' "$SECRETS_FILE"

  chmod 600 "$SECRETS_FILE"
  umask "$umask_old"
  local line_count
  line_count=$(wc -l < "$SECRETS_FILE")
  echo -e "${GREEN}✓ Wrote ${line_count} entries to ${SECRETS_FILE} (mode 600, gitignored).${NC}"
}

# Populates TMP_DIR with rendered+substituted config, runs remote UCI semantic diff,
# prints diff & missing packages, and outputs CHANGED_CONFIGS and MISSING_PKGS into vars.
CHANGED_CONFIGS=()
MISSING_PKGS=()

compute_diff() {
  TMP_DIR="$(mktemp -d -t openwrt-deploy-XXXXXX)"
  chmod 700 "$TMP_DIR"

  build_nix_output "$TMP_DIR"
  if [ -f "$TMP_DIR/meta.env" ]; then
    # shellcheck disable=SC1091
    source "$TMP_DIR/meta.env"
  fi
  apply_secrets "$TMP_DIR"

  echo -e "${BLUE}==> Validating and comparing UCI config against root@${TARGET_IP}...${NC}"
  local managed_list pkg_list
  managed_list=$(cat "$TMP_DIR/managed-configs.txt")
  pkg_list=$(tr '\n' ' ' < "$TMP_DIR/packages.txt" | xargs || true)

  # Stage rendered configs on router RAM (/tmp) for authentic `uci show` parsing,
  # then return delimiter-separated `uci show` streams and cleanup /tmp/openwrt-nix-stage.
  local remote_dump="$TMP_DIR/remote_uci.dump"
  tar -cf - -C "$TMP_DIR/etc/config" . | remote_ssh "
    set -eu
    STAGE=/tmp/openwrt-nix-stage
    rm -rf \"\$STAGE\"
    mkdir -p \"\$STAGE\"
    trap 'rm -rf \"\$STAGE\"' EXIT
    tar -xf - -C \"\$STAGE\"

    for pkg in ${managed_list//$'\n'/ }; do
      echo \"===UCI_PKG_START:\${pkg}===\"
      echo \"---LIVE---\"
      uci -q show \"\$pkg\" || true
      echo \"---STAGED---\"
      uci -c \"\$STAGE\" show \"\$pkg\"
      echo \"===UCI_PKG_END:\${pkg}===\"
    done

    echo \"===INSTALLED_PKGS===\"
    opkg list-installed | awk -F' - ' '{print \$1}'
  " > "$remote_dump"

  local result_env="$TMP_DIR/diff_result.env"
  python3 - "$remote_dump" "$TMP_DIR/packages.txt" "$result_env" <<'PY'
import difflib, pathlib, re, sys

dump_text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace")
want_pkgs = [p.strip() for p in pathlib.Path(sys.argv[2]).read_text().splitlines() if p.strip()]
result_path = pathlib.Path(sys.argv[3])

installed_match = re.search(r"===INSTALLED_PKGS===\n(.*)", dump_text, re.S)
installed = set(installed_match.group(1).splitlines()) if installed_match else set()
missing_pkgs = [p for p in want_pkgs if p not in installed]

secret_re = re.compile(r"^([^\s=]+\.(?:key|password|secret|private_key|preshared_key|token|api_key))=(.*)$")

def mask_line(line: str, tag: str = "REDACTED") -> str:
    m = secret_re.match(line)
    if not m:
        return line
    return f"{m.group(1)}='<{tag}>'"

changed = []
for m in re.finditer(
    r"===UCI_PKG_START:([^\n=]+)===\n---LIVE---\n(.*?)---STAGED---\n(.*?)===UCI_PKG_END:\1===",
    dump_text,
    re.S,
):
    pkg = m.group(1)
    def canonicalize_uci(lines):
        sections = []
        current_header = None
        current_opts = []
        for l in lines:
            if not l:
                continue
            lhs = l.split("=", 1)[0]
            if lhs.count(".") == 1:
                if current_header is not None:
                    sections.append([current_header] + sorted(current_opts))
                current_header = l
                current_opts = []
            else:
                current_opts.append(l)
        if current_header is not None:
            sections.append([current_header] + sorted(current_opts))
        return [item for sec in sections for item in sec]

    live_lines = canonicalize_uci(m.group(2).splitlines())
    staged_lines = canonicalize_uci(m.group(3).splitlines())
    if live_lines != staged_lines:
        changed.append(pkg)
        # Mask secrets cleanly: if a secret line changed, mark it changed without revealing value
        live_map = {}
        staged_map = {}
        for l in live_lines:
            sm = secret_re.match(l)
            if sm:
                live_map[sm.group(1)] = sm.group(2)
        for l in staged_lines:
            sm = secret_re.match(l)
            if sm:
                staged_map[sm.group(1)] = sm.group(2)

        def sanitize_seq(lines, is_staged):
            out = []
            for l in lines:
                sm = secret_re.match(l)
                if sm:
                    k = sm.group(1)
                    differs = live_map.get(k) != staged_map.get(k)
                    tag = ("REDACTED:new" if is_staged else "REDACTED:old") if differs else "REDACTED"
                    out.append(mask_line(l, tag))
                else:
                    out.append(l)
            return out

        diff = list(
            difflib.unified_diff(
                sanitize_seq(live_lines, False),
                sanitize_seq(staged_lines, True),
                fromfile=f"live:/etc/config/{pkg}",
                tofile=f"nix:/etc/config/{pkg}",
                lineterm="",
            )
        )
        use_color = sys.stdout.isatty()
        for line in diff:
            if use_color:
                if line.startswith(("+++", "---")):
                    print(f"\033[1m{line}\033[0m")
                elif line.startswith("+"):
                    print(f"\033[0;32m{line}\033[0m")
                elif line.startswith("-"):
                    print(f"\033[0;31m{line}\033[0m")
                elif line.startswith("@@"):
                    print(f"\033[0;36m{line}\033[0m")
                else:
                    print(line)
            else:
                print(line)

if missing_pkgs:
    print("Missing packages to install:", " ".join(missing_pkgs))

result_path.write_text(
    f"CHANGED='{' '.join(changed)}'\nMISSING='{' '.join(missing_pkgs)}'\n",
    encoding="utf-8",
)
PY

  # shellcheck disable=SC1090
  source "$result_env"
  read -r -a CHANGED_CONFIGS <<< "${CHANGED:-}"
  read -r -a MISSING_PKGS <<< "${MISSING:-}"
}

do_diff() {
  compute_diff
  if [ "${#CHANGED_CONFIGS[@]}" -eq 0 ] && [ "${#MISSING_PKGS[@]}" -eq 0 ]; then
    echo -e "${GREEN}✓ No differences — live router matches declarative Nix config.${NC}"
  else
    if [ "${#CHANGED_CONFIGS[@]}" -gt 0 ]; then
      echo -e "${YELLOW}Changed configs: ${CHANGED_CONFIGS[*]}${NC}"
    fi
    if [ "${#MISSING_PKGS[@]}" -gt 0 ]; then
      echo -e "${YELLOW}Missing packages: ${MISSING_PKGS[*]}${NC}"
    fi
  fi
}

do_switch() {
  do_backup
  compute_diff

  if [ "${#CHANGED_CONFIGS[@]}" -eq 0 ] && [ "${#MISSING_PKGS[@]}" -eq 0 ]; then
    echo -e "${GREEN}✓ Already up to date — nothing to apply.${NC}"
    return 0
  fi

  [ "${#CHANGED_CONFIGS[@]}" -gt 0 ] && echo -e "${YELLOW}Configs to update: ${CHANGED_CONFIGS[*]}${NC}"
  [ "${#MISSING_PKGS[@]}" -gt 0 ] && echo -e "${YELLOW}Packages to install: ${MISSING_PKGS[*]}${NC}"

  if [ "$AUTO_YES" != "true" ]; then
    read -r -p "Apply changes to ${TARGET_IP} with 75s auto-rollback guard? [y/N] " ans
    case "$ans" in
      y|Y|yes|YES) ;;
      *)
        echo "Aborted."
        return 1
        ;;
    esac
  fi

  if [ "${#MISSING_PKGS[@]}" -gt 0 ]; then
    echo -e "${BLUE}==> Installing missing packages on root@${TARGET_IP}...${NC}"
    remote_ssh "
      set -eu
      opkg update
      opkg install ${MISSING_PKGS[*]}
      for pkg in ${MISSING_PKGS[*]}; do
        case \"\$pkg\" in
          sqm-scripts) [ -x /etc/init.d/sqm ] && /etc/init.d/sqm enable && /etc/init.d/sqm restart || true ;;
          irqbalance)  [ -x /etc/init.d/irqbalance ] && /etc/init.d/irqbalance enable && /etc/init.d/irqbalance restart || true ;;
        esac
      done
    "
  fi

  if [ "${#CHANGED_CONFIGS[@]}" -gt 0 ]; then
    echo -e "${BLUE}==> Arming 75s rollback guard & applying updated UCI configs...${NC}"

    local rollback_token
    rollback_token=$(python3 -c 'import secrets; print(secrets.token_hex(12))')

    remote_ssh "
      set -eu
      rm -rf /tmp/openwrt-rollback /tmp/openwrt-nix-stage
      mkdir -p /tmp/openwrt-rollback /tmp/openwrt-nix-stage
      cp -a /etc/config/. /tmp/openwrt-rollback/
      printf '%s\n' '${rollback_token}' > /tmp/openwrt-rollback.armed
      nohup sh -c '
        sleep 75
        if [ -f /tmp/openwrt-rollback.armed ] && [ \"\$(cat /tmp/openwrt-rollback.armed 2>/dev/null || true)\" = \"${rollback_token}\" ]; then
          cp -a /tmp/openwrt-rollback/. /etc/config/
          [ -f /etc/config/wireless ] && { chmod 600 /etc/config/wireless; chown root:root /etc/config/wireless; }
          reload_config || true
          /etc/init.d/network restart >/dev/null 2>&1 || true
          /etc/init.d/firewall restart >/dev/null 2>&1 || true
          /etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
          /etc/init.d/dropbear restart >/dev/null 2>&1 || true
          /etc/init.d/uhttpd restart >/dev/null 2>&1 || true
          [ -x /etc/init.d/sqm ] && /etc/init.d/sqm restart >/dev/null 2>&1 || true
          wifi reload >/dev/null 2>&1 || true
          rm -rf /tmp/openwrt-rollback /tmp/openwrt-rollback.armed
        fi
      ' </dev/null >/dev/null 2>&1 &
    "

    tar -cf - -C "$TMP_DIR/etc/config" "${CHANGED_CONFIGS[@]}" | remote_ssh "
      set -eu
      tar -xf - -C /etc/config
      if [ -f /etc/config/wireless ]; then
        chmod 600 /etc/config/wireless
        chown root:root /etc/config/wireless
      fi
      reload_config
      for cfg in ${CHANGED_CONFIGS[*]}; do
        case \"\$cfg\" in
          system)     /etc/init.d/system reload || true ;;
          network)    /etc/init.d/network reload || true ;;
          wireless)   wifi reload ;;
          firewall)   /etc/init.d/firewall reload ;;
          dhcp)       /etc/init.d/dnsmasq restart; /etc/init.d/odhcpd restart || true ;;
          sqm)        [ -x /etc/init.d/sqm ] && { /etc/init.d/sqm enable; /etc/init.d/sqm restart; } || true ;;
          irqbalance) [ -x /etc/init.d/irqbalance ] && { /etc/init.d/irqbalance enable; /etc/init.d/irqbalance restart; } || true ;;
          uhttpd)     /etc/init.d/uhttpd restart ;;
          dropbear)   /etc/init.d/dropbear restart ;;
        esac
      done
    "

    echo -e "${BLUE}==> Verifying connectivity to root@${TARGET_IP} before disarming rollback...${NC}"
    local ok=false
    for _ in $(seq 1 12); do
      if remote_ssh_check "
        set -eu
        if [ -f /tmp/openwrt-rollback.armed ] && [ \"\$(cat /tmp/openwrt-rollback.armed 2>/dev/null || true)\" = '${rollback_token}' ]; then
          rm -f /tmp/openwrt-rollback.armed
          rm -rf /tmp/openwrt-rollback /tmp/openwrt-nix-stage
        else
          exit 1
        fi
      " 2>/dev/null; then
        ok=true
        break
      fi
      sleep 3
    done

    if [ "$ok" != "true" ]; then
      echo -e "${RED}ERROR: Lost SSH connectivity or rollback token mismatch on ${TARGET_IP}; 75s auto-rollback will restore previous config!${NC}" >&2
      exit 1
    fi
  fi

  echo -e "${GREEN}✓ Successfully switched ${HOST} (${TARGET_IP}) and disarmed rollback guard.${NC}"
}

case "$COMMAND" in
  backup)       do_backup ;;
  pull-secrets) do_pull_secrets ;;
  diff)         do_diff ;;
  switch)       do_switch ;;
  *)            usage ;;
esac
