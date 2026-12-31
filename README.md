# Homelab Nix Configurations

Declarative NixOS and OpenWrt configurations across Raspberry Pi nodes (built with **zero-wear SD card protection** using read-only system partitions, an OverlayFS RAM layer on `/persist`, and atomic updates), Android Podroid NixOS system containers (`kir-s26-ultra`, `kir-pixel9-pro`), and a declarative UCI-managed OpenWrt router (`kir-router`).

---

## Hosts & Services Architecture

### `kir-pi-primary` (`kir-pi-primary.local` - Raspberry Pi 3 Model B)
- **Native Services**:
  - [**AdGuard Home**](https://github.com/AdguardTeam/AdGuardHome): Local DNS server and network-wide ad blocker (Port `53`, Web UI on port `3000`).
  - [**Tailscale**](https://tailscale.com/): Mesh VPN with subnet routing (`192.168.1.0/24`) and exit node support.
  - [**Keepalived**](https://www.keepalived.org/): VRRP non-preemptive sticky failover (`priority 105`, VMAC `vrrp.51`, VIP `192.168.1.9`) monitoring reverse proxy and MQTT broker health.
  - [**Eclipse Mosquitto**](https://mosquitto.org/): Native HA MQTT Broker in RAM `tmpfs` (Port `1883`, accessible via Keepalived VIP `192.168.1.9:1883`).
  - [**NUT Server**](https://networkupstools.org/): Network UPS Tools daemon for CyberPower PR1500LCDRT2U battery backup (Port `3493`).
  - [**Unraid WoL Proxy**](modules/unraid-wol-proxy.nix): Wake-on-LAN HTTP proxy (Port `9198`) invoked by SWAG `@wake_unraid` plus `02:00` daily `unraid-nightly-wake.timer` for Unraid overnight maintenance.
  - [**iOS Backup Vault Coordinator**](modules/iphone-backup-coordinator.nix): Native VIP-gated HA scheduler (`MemoryMax = 32M`, Port `9197`, zero SD wear) polling local `eth0` iOS device presence, piggybacking on awake Unraid (`24h`) or triggering WoL (`72h`) to run encrypted backups on `iOS Backup Vault` (`ios-backup-vault`).
  - [**dLight Relay**](modules/dlight-relay.nix): Lightweight TCP relay (`192.168.1.11` -> Bedroom dLight) for `kir-pixel9-pro` Home Assistant across Podroid NAT.
  - [**HomeKit mDNS Relay**](modules/mdns-relay.nix): Multicast UDP relay hub (Port `5354`) bridging HomeKit `_hap._tcp` advertisements between Kirkland LAN and `kir-pixel9-pro`.
  - [**Health Endpoint**](modules/health-endpoint.nix): Node & systemd unit HTTP health API (Port `9199`).
  - [**MQTT Telemetry Monitor**](docs/monitoring.md): Lightweight native Home Assistant telemetry reporter (`rpi-mqtt-monitor`) publishing CPU, memory, temperature, uptime, VRRP role, and service health.
  - [**Cloudflare Dynamic DNS**](https://github.com/skud/cloudflare-dyndns): Native DDNS client updating Cloudflare A records (`example.com`, `*.example.com`) to the Kirkland public WAN IP every 5 minutes with zero SD wear (ephemeral RAM cache).
  - [**Restic Backup**](https://restic.net/): Automated daily snapshot backup of `/persist` to Dropbox via Rclone backend (`03:00` daily timer).
- **Docker Containers**:
  - [**SWAG**](https://github.com/linuxserver/docker-swag): Reverse proxy with automated SSL certificate generation (Port `443`).
  - [**UPSWake**](https://github.com/TheDarthMole/UPSWake): Wake-on-LAN service polling NUT server status.
  - [**Dozzle**](https://dozzle.dev/): Central live container log viewer hub aggregating `kir-pi-primary`, `kir-pi-secondary`, `kir-s26-ultra`, and `kir-pixel9-pro` (Port `8088`).

### `kir-pi-secondary` (`kir-pi-secondary.local` - Raspberry Pi 3 Model B)
- **Native Services**:
  - [**WireGuard**](https://www.wireguard.com/): VPN server running via kernel module (Port `51821/udp`, `10.13.13.1/24`).
  - [**Tailscale**](https://tailscale.com/): Mesh VPN with subnet routing (`192.168.1.0/24`) and exit node support.
  - [**AdGuard Home**](https://github.com/AdguardTeam/AdGuardHome): Secondary DNS server and network-wide ad blocker (Port `53`, Web UI on port `3000`).
  - [**Keepalived**](https://www.keepalived.org/): VRRP non-preemptive sticky failover (`priority 100`, VMAC `vrrp.51`, VIP `192.168.1.9`) monitoring reverse proxy and MQTT broker health.
  - [**Eclipse Mosquitto**](https://mosquitto.org/): Native HA failover MQTT Broker in RAM `tmpfs` (Port `1883`, accessible via Keepalived VIP `192.168.1.9:1883`).
  - [**Unraid WoL Proxy**](modules/unraid-wol-proxy.nix): High-availability standby Wake-on-LAN HTTP proxy (Port `9198`).
  - [**iOS Backup Vault Coordinator**](modules/iphone-backup-coordinator.nix): High-availability standby iOS Backup Vault coordinator (Port `9197`, active only when holding Keepalived VIP `192.168.1.9`).
  - [**Bluetooth Proxy (ESPHome)**](modules/btproxy.nix): Native BLE proxy over USB UB500 adapter exposing SwitchBot locks and Bluetooth sensors to Home Assistant (Port `6053`).
  - [**Health Endpoint**](modules/health-endpoint.nix): Node & systemd unit HTTP health API (Port `9199`).
  - [**Cloudflare Dynamic DNS**](https://github.com/skud/cloudflare-dyndns): Redundant high-availability DDNS updater mirroring primary node with staggered check timers and zero SD wear.
  - [**MQTT Telemetry Monitor**](docs/monitoring.md): Lightweight native Home Assistant telemetry reporter (`rpi-mqtt-monitor`) publishing CPU, memory, temperature, uptime, VRRP role, and service health.
  - [**Restic Backup**](https://restic.net/): Automated daily snapshot backup of `/persist` to Dropbox via Rclone backend (`04:30` daily timer).
- **Docker Containers**:
  - [**SWAG**](https://github.com/linuxserver/docker-swag): Failover reverse proxy (Port `443`).
  - [**Home Assistant Matter Hub**](https://github.com/riddix/home-assistant-matter-hub): Matter bridge exposing Pixel Home Assistant (`192.168.1.15:8123`) entities to Apple Home/Google Home/Alexa (Web UI on port `8482`, Matter Commissioning on port `5540`, allocated to secondary node to balance memory load with primary NUT server).
  - [**Dozzle Agent**](https://dozzle.dev/): Lightweight log streaming agent connected by `kir-pi-primary` Dozzle Hub (Port `7007`).

### `ott-pi-primary` (Remote Node - Raspberry Pi 4 Model B)
- **Native Services**:
  - [**Eclipse Mosquitto**](https://mosquitto.org/): Native local MQTT Broker (Port `1883`).
  - [**Tailscale**](https://tailscale.com/): Mesh VPN with exit node support.
  - [**WireGuard**](https://www.wireguard.com/): Kernel VPN integration.
  - [**MQTT Telemetry Monitor**](docs/monitoring.md): Lightweight native Home Assistant telemetry reporter (`rpi-mqtt-monitor`) publishing CPU, memory, temperature, uptime, and service health.
  - [**Restic Backup**](https://restic.net/): Automated daily snapshot backup of `/persist` to Dropbox via Rclone backend (`03:00` daily timer).
- **Docker Containers**:
  - [**SWAG**](https://github.com/linuxserver/docker-swag): Nginx reverse proxy with automated SSL certificate generation (Port `443`).
  - [**Home Assistant Matter Hub**](https://github.com/t0bst4r/home-assistant-matter-hub): Matter translation layer connecting custom entities to Home Assistant.
  - [**Wyze Bridge**](https://github.com/mrlt8/docker-wyze-bridge): Bridges Wyze cameras to WebRTC/RTSP local network streams.
  - [**Room Assistant**](https://github.com/mKeRix/room-assistant): Room-level presence tracking.

### `kir-s26-ultra` (Samsung Galaxy S26 Ultra - Podroid NixOS System Container)
- Runs as a persistent systemd-based NixOS system container (`boot.isContainer = true`) inside Podroid's Alpine Linux VM (`192.168.1.14`), with Nix store/state stored in `/mnt/persist/nix` and `/mnt/persist/nixos/`.
- **Native Services**:
  - [**Tailscale**](https://tailscale.com/): Mesh VPN running in Podroid's host network namespace (`--accept-dns=false`).
  - [**OpenSSH**](https://www.openssh.com/): Dedicated key-only NixOS SSH daemon on port `2222` (forwarded via `podroid-forward`), leaving Podroid's Dropbear on port `9922` intact as a rescue shell.
  - [**MQTT Telemetry Monitor**](docs/monitoring.md): Lightweight native Home Assistant telemetry reporter (`rpi-mqtt-monitor`) publishing CPU, memory, uptime, backup status, and service health.
  - [**Restic Backup**](https://restic.net/): Automated daily snapshot backup of `/persist` (including `/persist/docker` container appdata) and `/var/lib/tailscale` to Dropbox via Rclone backend (`04:00` daily timer).
- **Docker Containers** (via Podroid host Docker passthrough `/mnt/docker.sock` -> `/run/docker.sock`):
  - [**Autobrr**](https://autobrr.com/): Release automation and IRC/RSS announcer monitoring (Port `7474`).
  - [**Dozzle Agent**](https://dozzle.dev/): Lightweight log streaming agent connected by `kir-pi-primary` Dozzle Hub (Port `7007`).
  - [**Homepage**](https://gethomepage.dev/): Read-only declarative homelab dashboard linking all cluster services (Port `3001`).
  - [**3x-ui**](https://github.com/MHSanaei/3x-ui): Xray VPN panel, subscription server, and proxy (Ports `16802`, `20443`, `25482`).
  - [**SmartThings MQTT Bridge**](https://github.com/willyzha/smartthings-mqtt-bridge): SmartThings API-to-MQTT bridge for Home Assistant (Port `8765`).

### `kir-pixel9-pro` (Google Pixel 9 Pro - Podroid AVF/pKVM NixOS Container)
- Runs as a persistent systemd-based NixOS system container (`boot.isContainer = true`) inside Podroid's AVF/pKVM Linux VM (`192.168.1.15`), with Nix store/state stored in `/mnt/persist/nix` and `/mnt/persist/nixos/`.
- **Native Services**:
  - [**Tailscale**](https://tailscale.com/): Mesh VPN client (`--accept-routes --accept-dns=false`) paired with `tailscale-lan-route-fix` so `192.168.1.0/24` stays on the local LAN table while reaching Ottawa `192.168.2.0/24`.
  - [**OpenSSH**](https://www.openssh.com/): Dedicated key-only NixOS SSH daemon on port `2222` (Podroid Dropbear stays on port `9922` as a rescue shell).
  - [**HomeKit mDNS Relay**](modules/mdns-relay.nix): Remote peer forwarding HomeKit mDNS traffic across Podroid NAT via `kir-pi-primary` (`192.168.1.11:5354`).
  - [**Health Endpoint**](modules/health-endpoint.nix): Node & systemd unit HTTP health API (Port `9199`).
  - [**MQTT Telemetry Monitor**](docs/monitoring.md): Native telemetry reporter (`rpi-mqtt-monitor`) publishing CPU, memory, uptime, backup status, and unit health to Kirkland Mosquitto VIP (`192.168.1.9:1883`).
  - [**Restic Backup**](https://restic.net/): Automated daily snapshot backup of `/persist` (both Home Assistant appdata dirs, excluding logs/cache/tts/WAL files) and `/var/lib/tailscale` to Dropbox.
- **Docker Containers** (via Podroid host Docker socket):
  - [**Home Assistant (Kirkland)**](https://www.home-assistant.io/): Primary smart home hub (`--network=host`, Port `8123`), bridged to HomeKit/Alexa/Google via `kir-pi-primary` mDNS relay, `kir-pi-secondary` Matter Hub, and ESPHome Bluetooth Proxy.
  - [**Home Assistant (Ottawa)**](https://www.home-assistant.io/): Secondary Home Assistant instance for the remote Ottawa site (`8124:8123`).
  - [**Dozzle Agent**](https://dozzle.dev/): Lightweight log streaming agent connected to `kir-pi-primary` Dozzle Hub (Port `7007`).

### `kir-router` (`192.168.1.1` - Netgear WAX202 / OpenWrt 24.10.5)
- Managed declaratively via Nix UCI generation ([`openwrt/hosts/kir-router.nix`](openwrt/hosts/kir-router.nix), [`openwrt/lib/uci.nix`](openwrt/lib/uci.nix)) and [`./openwrt-deploy.sh`](openwrt-deploy.sh), without requiring a full NixOS system on the router.
- **Configured Features & Packages**:
  - **Dual-SSID & Isolated IoT VLAN**: Main trusted LAN (`192.168.1.0/24`) plus an isolated IoT bridge/interface (`br-iot`, `192.168.20.0/24`) with Wi-Fi client isolation, `iot -> lan` blocked (`REJECT`), DHCP (`67-68/udp`), AdGuard HA DNS pinhole (`53`) + transparent DNS hijack, and Mosquitto MQTT pinhole (`1883/tcp`).
  - **Traffic Shaping & Offload**: Cake SQM (`sqm-scripts`, `luci-app-sqm`), `irqbalance`, WAN firewall port forwards, and static DHCP reservations.
  - **Upgrades & Secrets**: `owut` + `luci-app-attendedsysupgrade`, with Wi-Fi PSKs injected from gitignored [`openwrt/secrets.env`](openwrt/secrets.env.example) at deploy time.

---

## SD Card Zero-Wear Architecture

Traditional systems write continuously to the SD card (systemd journals, logrotate, atime updates, caches, container layers), which degrades flash cells and eventually causes corruption.

This setup prevents wear while preserving convenience:

```
┌────────────────────────────────────────────────────────────┐
│                        RAM (Volatile)                      │
│  ├─ /tmp (tmpfs, 256MB)        <── Temporary files         │
│  ├─ /var/cache (tmpfs, 64M)    <── Ephemeral service cache │
│  ├─ journald (volatile)        <── In-memory logs (32MB)   │
│  └─ /persist (OverlayFS)       <── Volatile upper layer    │
│       ├─ Accidental & runtime writes absorbed into RAM     │
│       └─ 'rpi-persist-save' explicitly commits to SD card  │
└──────────────────────────┬─────────────────────────────────┘
                           │
┌──────────────────────────▼─────────────────────────────────┐
│                      SD CARD (Physical Flash)              │
│  ├─ /boot/firmware             <── Read-Only (vfat)        │
│  ├─ / (root filesystem)        <── Read-Only (ext4)        │
│  └─ /persist-raw (ext4)        <── Lower layer for /persist│
│       ├─ /persist-raw/etc/ssh/ (host keys)                 │
│       ├─ /persist-raw/var/lib/docker/ (container storage)  │
│       └─ /persist-raw/secrets/ (passwords & keys)          │
└────────────────────────────────────────────────────────────┘
```

1. **Read-Only Root (`/`) and Firmware (`/boot/firmware`)**: The entire root filesystem and boot firmware are mounted read-only (`ro,noatime`). No runtime execution writes to the SD card.
2. **Volatile RAM for Ephemeral State**: `/tmp`, `/var/cache`, and systemd journals live entirely in RAM (`tmpfs`), allowing services with `CacheDirectory=` (like Tailscale) to operate normally without flash wear.
3. **OverlayFS on `/persist` with Zero Accidental SD Writes**: The `/persist` mount is backed by an OverlayFS. Runtime writes (logs, temporary container files, accidental writes) are absorbed into volatile RAM (`tmpfs`). Only explicit commits via `rpi-persist-save` (or built-in setup wizards) write to the physical SD card (`/persist-raw`).
4. **Automated First-Boot Persistence**: The `PERSIST` partition is automatically created, formatted, and initialized on first boot, filling the remaining capacity of the SD card.
5. **`rpi-rebuild` command**: Built-in helper that auto-detects the host, checks network and disk space, allocates temporary 2GB swap on `/persist-raw`, reclaims RAM by stopping heavy services, executes `nixos-rebuild`, restores read-only mounts, and reboots cleanly (with automatic rollback on failure).
6. **`rpi-persist-save` command**: Built-in helper to commit modified files/directories from the `/persist` overlay down to physical SD card storage (`/persist-raw`). Detects identical contents to prevent unnecessary flash writes (supports aliases such as `secrets`, `tailscale`, `certs`, and `iphone-backup`).
7. **`rpi-check-update` command**: Built-in helper that checks if the running system is in sync with the latest GitHub commit in ~0.3s via the Git wire protocol.
8. **`rpi-vrrp-status` command**: Built-in helper that queries local network interfaces to report whether the node is `MASTER` or `BACKUP` for Keepalived.
9. **`rpi-services-status` command**: Built-in helper that verifies the health of all cluster services (`keepalived`, `adguardhome`, `docker`, `docker-swag`, `rpi-mqtt-monitor`, `upsd`, `tailscaled`).
10. **`rpi-add-ssh-key` command**: Built-in helper to install private authorized SSH keys locally on the device (in `/persist/etc/ssh/authorized_keys.d/`) without committing them to Git or GitHub. Auto-commits to physical SD card.
11. **`rpi-set-iphone-backup` command**: Interactive or argument-driven wizard (`sudo rpi-set-iphone-backup [DEVICES] [WORKER_TOKEN] [DISCORD_WEBHOOK]`) configuring `/persist/secrets/iphone-backup.env` (`DEVICES`, `WORKER_URL`, `WORKER_AUTH_TOKEN`, `COORDINATOR_AUTH_TOKEN`, `DISCORD_WEBHOOK_URL`), persisting via `rpi-persist-save`, and restarting `iphone-backup-coordinator`.

---


## SD Card Partitioning Layout

When formatting or flashing an SD card for these configurations, partition labels are used:

| Partition | Size | Type | Label | Mount Point | Options |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `1` | 30 MB | FAT32 | `FIRMWARE` | `/boot/firmware` | `ro,noatime` |
| `2` | ~3.7 GB | ext4 | `NIXOS_SD` | `/` (root) | `ro,noatime` |
| `3` | Remaining (~26 GB) | ext4 | `PERSIST` | `/persist-raw` (backing for `/persist` OverlayFS) | `noatime` |

---

## Applying Updates

Building directly on a Raspberry Pi can trigger OOM crashes and heavy SD card swap wear. Instead, we use a containerized cross-compilation environment that builds the system closure on your fast x86_64 host and deploys it over SSH.

> **Note:** For a deep dive into the update mechanics, fallback standalone on-device builds (`sudo rpi-rebuild`), and how the zero-wear lifecycle scripts work under the hood, see the [Full Update Documentation (docs/updates.md)](docs/updates.md).

### Method 1: Build & Deploy via Local Repository

If you have cloned this repository, use the convenient wrapper script:

> **Note:** Do **not** prefix the hostname with `pi@` (e.g. run `./docker-rebuild.sh kir-pi-primary`, not `pi@kir-pi-primary`). The deployment script automatically connects as `root` via SSH using your host's keys in `~/.ssh` to build and activate system profiles.
>
> **Safety Guard**: The deployer automatically verifies the remote node's hostname over SSH before building. If `kir-pi-primary` (or its designated IP) is targeted with a different configuration (e.g. `kir-pi-secondary`), the deployment halts, displays a high-visibility warning detailing the affected cluster services, and requires explicit confirmation (`Type 'yes' to proceed` or `--confirm` / `--force`) to prevent accidental cross-node deployments.

<details>
<summary><b>Deploy to <code>kir-pi-primary</code></b></summary>

```bash
# Auto-detect, build, and deploy (reboots when done):
./docker-rebuild.sh kir-pi-primary

# Switch services immediately without rebooting:
./docker-rebuild.sh kir-pi-primary switch
```

</details>

<details>
<summary><b>Deploy to <code>kir-pi-secondary</code></b></summary>

```bash
# Auto-detect, build, and deploy (reboots when done):
./docker-rebuild.sh kir-pi-secondary

# Switch services immediately without rebooting:
./docker-rebuild.sh kir-pi-secondary switch
```

</details>

<details>
<summary><b>Deploy to <code>ott-pi-primary</code></b></summary>

```bash
# Auto-detect, build, and deploy (reboots when done):
./docker-rebuild.sh ott-pi-primary

# Switch services immediately without rebooting:
./docker-rebuild.sh ott-pi-primary switch
```

</details>

<details>
<summary><b>Bootstrap & Deploy to <code>kir-s26-ultra</code> (Samsung S26 Ultra / Podroid)</b></summary>

```bash
# 1. Initial one-time bootstrap over Podroid SSH (port 9922):
./docker/podroid-bootstrap.sh 192.168.1.14

# 2. Subsequent declarative NixOS updates (auto-uses SSH port 2222 and defaults to 'switch'):
./docker-rebuild.sh kir-s26-ultra

# 3. Authenticate Tailscale inside NixOS:
ssh -p 2222 root@192.168.1.14 "tailscale up --accept-dns=false"
```

</details>

<details>
<summary><b>Bootstrap & Deploy to <code>kir-pixel9-pro</code> (Google Pixel 9 Pro / Podroid)</b></summary>

```bash
# 1. Initial one-time bootstrap over Podroid SSH (port 9922):
TARGET_HOST=kir-pixel9-pro ./docker/podroid-bootstrap.sh 192.168.1.15

# 2. Subsequent declarative NixOS updates (auto-uses SSH port 2222 and defaults to 'switch'):
./docker-rebuild.sh kir-pixel9-pro

# 3. Authenticate Tailscale inside NixOS (accepts Ottawa subnet routes):
ssh -p 2222 root@192.168.1.15 "tailscale up --accept-routes --accept-dns=false"
```

</details>

<details>
<summary><b>Deploy to <code>kir-router</code> (OpenWrt Netgear WAX202)</b></summary>

```bash
# Preview semantic UCI diff against the live router:
./openwrt-deploy.sh diff kir-router

# Backup, install missing opkg packages, and apply with 90s auto-rollback guard:
./openwrt-deploy.sh switch kir-router
```

</details>

### Method 2: Zero-Repo Deployment

You do **not** need to clone this repository to deploy updates! By using `docker run` directly, the container automatically pulls the latest `main` branch configuration straight from GitHub. 

Because `--rm` is used and no storage volumes are mounted, the deployment runs completely statelessly and leaves zero residual files, directories, or cache on your host when finished.

> **DNS / mDNS Resolution:** Because Docker containers run in an isolated environment without an mDNS daemon, `.local` hostnames must be resolved on your host machine. Use `getent hosts <node>.local | awk '{print $1}'` (standard on Linux) to resolve the IP and pass it into `TARGET_IP`.

<details>
<summary><b>Deploy to <code>kir-pi-primary</code></b></summary>

```bash
# 1. Resolve node IP via local DNS / mDNS:
TARGET_IP=$(getent hosts kir-pi-primary.local | awk '{print $1}')

# 2. Run the builder container:
docker run --rm -it --net=host \
  -e TARGET_IP="$TARGET_IP" \
  -v ~/.ssh:/root/.ssh:ro \
  -v ${SSH_AUTH_SOCK:-/dev/null}:/ssh-agent:ro \
  ghcr.io/willyzha/rpi-nix-builder:latest kir-pi-primary switch
```

</details>

<details>
<summary><b>Deploy to <code>kir-pi-secondary</code></b></summary>

```bash
# 1. Resolve node IP via local DNS / mDNS:
TARGET_IP=$(getent hosts kir-pi-secondary.local | awk '{print $1}')

# 2. Run the builder container:
docker run --rm -it --net=host \
  -e TARGET_IP="$TARGET_IP" \
  -v ~/.ssh:/root/.ssh:ro \
  -v ${SSH_AUTH_SOCK:-/dev/null}:/ssh-agent:ro \
  ghcr.io/willyzha/rpi-nix-builder:latest kir-pi-secondary switch
```

</details>

<details>
<summary><b>Deploy to <code>ott-pi-primary</code></b></summary>

```bash
# 1. Resolve node IP via local DNS / mDNS:
TARGET_IP=$(getent hosts ott-pi-primary.local | awk '{print $1}')

# 2. Run the builder container:
docker run --rm -it --net=host \
  -e TARGET_IP="$TARGET_IP" \
  -v ~/.ssh:/root/.ssh:ro \
  -v ${SSH_AUTH_SOCK:-/dev/null}:/ssh-agent:ro \
  ghcr.io/willyzha/rpi-nix-builder:latest ott-pi-primary switch
```

</details>

<details>
<summary><b>Deploy to <code>kir-s26-ultra</code></b></summary>

```bash
# 1. Use the static LAN IP (or mDNS hostname):
TARGET_IP="192.168.1.14"

# 2. Run the builder container (SSH port 2222 is auto-selected):
docker run --rm -it --net=host \
  -e TARGET_IP="$TARGET_IP" \
  -v ~/.ssh:/root/.ssh:ro \
  -v ${SSH_AUTH_SOCK:-/dev/null}:/ssh-agent:ro \
  ghcr.io/willyzha/rpi-nix-builder:latest kir-s26-ultra switch
```

</details>

<details>
<summary><b>Deploy to <code>kir-pixel9-pro</code></b></summary>

```bash
# 1. Use the static LAN IP (or mDNS hostname):
TARGET_IP="192.168.1.15"

# 2. Run the builder container (SSH port 2222 is auto-selected):
docker run --rm -it --net=host \
  -e TARGET_IP="$TARGET_IP" \
  -v ~/.ssh:/root/.ssh:ro \
  -v ${SSH_AUTH_SOCK:-/dev/null}:/ssh-agent:ro \
  ghcr.io/willyzha/rpi-nix-builder:latest kir-pixel9-pro switch
```

</details>

---

---

## Initial Installation on Fresh Raspberry Pi

Initial setup is fully automated using flashable SD card images released directly by GitHub Actions.

### Installation Steps

1. **Download Image**:
   - Go to your repository's **Releases** tab on GitHub (or the **Actions** tab artifacts).
   - Download the image for your target node:
     - `kir-pi-primary-nixos.img.zst` (for `kir-pi-primary.local`)
     - `kir-pi-secondary-nixos.img.zst` (for `kir-pi-secondary.local`)
     - `ott-pi-primary-nixos.img.zst` (for remote site)
2. **Burn to SD Card**:
   - Open **Raspberry Pi Imager** or **Balena Etcher**.
   - Select **Use Custom** -> choose the downloaded `.img.zst` file (Raspberry Pi Imager supports `.zst` directly).
   - Select your SD card and click **Write**.
3. **Power On**:
   - Insert the SD card into your Raspberry Pi and connect Ethernet.
   - Power on the Pi.
   - On first boot, the system automatically:
     - Detects the unallocated space on your SD card.
     - Partitions and formats `/persist` as ext4.
     - Generates persistent SSH host keys and initializes directory structures.
     - Boots into zero-wear read-only mode.
4. **SSH In (Local Network)**:
   - Connect using your configured SSH key (via mDNS hostname or local DHCP IP):
     ```bash
     ssh pi@kir-pi-primary.local
     ssh pi@kir-pi-secondary.local
     ssh pi@ott-pi-primary.local
     ```

5. **Enable Tailscale & Persist State**:
   Authenticate your node with Tailscale first to establish secure remote mesh networking. Open the displayed URL in your browser to approve the node in your Tailscale admin console.
   
   Once authenticated, run `sudo rpi-persist-save tailscale` to immediately commit your node's authentication state to the physical SD card so it permanently survives reboots!

   <details>
   <summary><b>Enable on <code>kir-pi-primary</code></b> (Subnet Router + Exit Node)</summary>

   ```bash
   sudo tailscale up --advertise-exit-node --advertise-routes=192.168.1.0/24
   sudo rpi-persist-save tailscale
   ```

   > **Subnet Route Approval**:
   > 1. Go to your [Tailscale Admin Console](https://login.tailscale.com/admin/machines).
   > 2. Click **...** next to **`kir-pi-primary`** -> **Edit route settings...** -> check **`192.168.1.0/24`**.

   </details>

   <details>
   <summary><b>Enable on <code>ott-pi-primary</code></b> (Subnet Router + Exit Node)</summary>

   ```bash
   sudo tailscale up --advertise-exit-node --advertise-routes=192.168.2.0/24
   sudo rpi-persist-save tailscale
   ```

   > **Subnet Route Approval**:
   > 1. Go to your [Tailscale Admin Console](https://login.tailscale.com/admin/machines).
   > 2. Click **...** next to **`ott-pi-primary`** -> **Edit route settings...** -> check **`192.168.2.0/24`**.
   > 3. If replacing an older node (e.g. `ottawahome`), remove or disable its routes so Tailscale routes `192.168.2.x` traffic directly to the new Pi.
   >
   > **Note:** Do not pass `--accept-routes` on `ott-pi-primary` itself, as accepting routes for its own physical LAN causes Tailscale's routing policy table to intercept local traffic.

   </details>

   <details>
   <summary><b>Enable on <code>kir-pi-secondary</code></b> (Subnet Router + Exit Node - HA Redundancy)</summary>

   ```bash
   sudo tailscale up --advertise-exit-node --advertise-routes=192.168.1.0/24
   sudo rpi-persist-save tailscale
   ```

   > **Subnet Route Approval**:
   > In [Tailscale Admin Console](https://login.tailscale.com/admin/machines), click **...** next to **`kir-pi-secondary`** -> **Edit route settings...** -> check **`192.168.1.0/24`** for high-availability automatic failover.

   </details>

6. **Configure Secrets**:
   Run the interactive master onboarding wizard. It will auto-detect which node you are on and securely prompt you for only the relevant API keys and passwords required for that node. It features auto-resume, so you can safely abort and rerun it at any time without losing progress.
   ```bash
   sudo rpi-onboard
   ```
   > **Note:** For a deeper breakdown of how the zero-wear persistence layer works, or how to manually update individual credentials later, see the [Secrets & Persistence Documentation (docs/secrets.md)](docs/secrets.md).

7. **Restart Affected Services & Test Backup**:
   *(Alternatively, simply `sudo reboot` to start all services cleanly with the new secrets).*

   <details>
   <summary><b>Test on <code>kir-pi-primary</code></b></summary>

   ```bash
   sudo systemctl restart keepalived
   sudo systemctl start restic-backups-persist.service
   sudo journalctl -u restic-backups-persist.service -f
   sudo RCLONE_CONFIG=/persist/secrets/rclone.conf restic -r rclone:dropbox:backups/kir-pi-primary --password-file /persist/secrets/restic-password --no-cache snapshots
   ```

   </details>

   <details>
   <summary><b>Test on <code>kir-pi-secondary</code></b></summary>

   ```bash
   sudo systemctl restart keepalived wireguard-wg0
   sudo systemctl start restic-backups-persist.service
   sudo journalctl -u restic-backups-persist.service -f
   sudo RCLONE_CONFIG=/persist/secrets/rclone.conf restic -r rclone:dropbox:backups/kir-pi-secondary --password-file /persist/secrets/restic-password --no-cache snapshots
   ```

   </details>

   <details>
   <summary><b>Test on <code>ott-pi-primary</code></b></summary>

   ```bash
   sudo systemctl restart wg-quick-wg0
   sudo systemctl start restic-backups-persist.service
   sudo journalctl -u restic-backups-persist.service -f
   sudo RCLONE_CONFIG=/persist/secrets/rclone.conf restic -r rclone:dropbox:backups/ott-pi-primary --password-file /persist/secrets/restic-password --no-cache snapshots
   ```

   </details>

---

## Initial Setup on Samsung Galaxy S26 Ultra (Podroid)

Unlike the Raspberry Pi nodes, `kir-s26-ultra` runs as a persistent systemd-based **NixOS system container** (`boot.isContainer = true`) inside [Podroid](https://github.com/ExTV/Podroid)'s ARM64 Alpine Linux VM with host-Docker passthrough.

### 1. Install Podroid APK & Configure Android
1. **Install the Podroid APK** on the Samsung Galaxy S26 Ultra and start the Alpine Linux VM.
2. **Enable SSH & Static IP**:
   - Assign a static DHCP reservation on your router (`192.168.1.14`).
   - Enable **SSH** inside Podroid settings (Podroid's Dropbear rescue shell listens on port `9922`).
3. **Prevent Android Background Kills**:
   - Enable **Auto-start / Auto-restart VM** inside Podroid settings.
   - In Android **Settings -> Apps -> Podroid -> Battery**, set battery usage to **Unrestricted** so Samsung One UI does not sleep or kill the VM when the screen locks.
4. **Allocate VM RAM & Backend**:
   - Allocate **6 GB RAM** in Podroid VM settings (`2 GB` is too tight once multiple containers run).
   - Keep the **QEMU** virtualization backend (Samsung/Qualcomm locks out non-protected AVF/pKVM on the S26 Ultra, and UML fails to boot cleanly on this kernel).

### 2. Bootstrap the NixOS System Container
From your workstation (in this repository), run the one-time bootstrap script against Podroid's Dropbear SSH port (`9922`):

```bash
# Prompts for your Podroid SSH password (or set PODROID_SSH_PASS env var):
./docker/podroid-bootstrap.sh 192.168.1.14
```

This builds the `kir-s26-ultra` closure in Docker, streams `/nix/store` onto Podroid's persistent disk, and sets up:
- **Persistent storage**: `/mnt/persist/nix` (Nix store & profiles), `/mnt/persist/nixos/persist` (`/persist` secrets, SSH host keys, and `/persist/docker` container appdata), and `/mnt/persist/nixos/var/lib/tailscale`.
- **Boot persistence**: `/etc/init.d/nixos-podroid` added to Podroid's `default` OpenRC runlevel to start `nixos-system` automatically on VM boot and forward SSH port `2222`.
- **Key-only NixOS SSH**: OpenSSH on port `2222` pre-populated with your authorized SSH public keys from [`modules/common.nix`](modules/common.nix) (leaving Podroid Dropbear on port `9922` untouched as a rescue shell).

Verify the bootstrapped container:
```bash
ssh -p 2222 root@192.168.1.14 "hostname && systemctl --failed && rpi-services-status"
```

### 3. Configure Persistent Podroid Port Forwards
Podroid's Alpine VM sits behind Android user-mode NAT, so each host-bound NixOS container port must be registered with `podroid-forward`. Over Podroid's SSH port (`9922`), write `/mnt/persist/nixos/podroid-forwards.conf` and activate the live forwards (`/etc/init.d/nixos-podroid` automatically re-applies this file alongside SSH port `2222` on every VM boot):

```bash
ssh -p 9922 root@192.168.1.14 '
  cat <<'\''EOF'\'' > /mnt/persist/nixos/podroid-forwards.conf
3001 3001 tcp
7007 7007 tcp
7474 7474 tcp
8765 8765 tcp
16802 16802 tcp
20443 20443 tcp
25482 25482 tcp
EOF
  while read -r h g proto _; do
    /usr/local/bin/podroid-forward add "$h" "$g" "$proto"
  done < /mnt/persist/nixos/podroid-forwards.conf
  /usr/local/bin/podroid-forward list
'
```

### 4. Authenticate Tailscale
Tailscale (`services.tailscale`) runs inside Podroid's host network namespace (`useRoutingFeatures = "none"`, `--accept-dns=false`), with state persisted in `/mnt/persist/nixos/var/lib/tailscale`:

```bash
ssh -p 2222 root@192.168.1.14 "tailscale up --accept-dns=false"
```
Open the printed `https://login.tailscale.com/a/...` link to approve `kir-s26-ultra` in the Tailscale Admin Console.

### 5. Configure Secrets & Telemetry (`rpi-onboard`)
Run the interactive onboarding wizard over NixOS SSH (`port 2222`). Because `kir-s26-ultra` mounts `/persist` directly onto Podroid persistent storage (no OverlayFS), changes under `/persist` take effect immediately without running `rpi-persist-save`:

```bash
ssh -p 2222 -t root@192.168.1.14 "rpi-onboard"
```

Configure these three core files when prompted:
1. **MQTT Monitor (`/persist/secrets/mqtt.env`)**: Point `MQTT_HOST=192.168.1.9` (the Kirkland Pi HA Mosquitto Keepalived VIP) and `MQTT_PORT=1883` (leave user/pass blank).
2. **Restic Encryption Password (`/persist/secrets/restic-password`)**: Your Restic repository password.
3. **Rclone Dropbox Config (`/persist/secrets/rclone.conf`)**: Your `[dropbox]` Rclone remote token for automated `04:00` backups to `rclone:dropbox:backups/kir-s26-ultra`.

Restart telemetry after onboarding and verify secret status:
```bash
ssh -p 2222 root@192.168.1.14 "systemctl restart rpi-mqtt-monitor && rpi-onboard --check"
```

### 6. Restore or Initialize Container Appdata & Service Settings
Container appdata lives in `/persist/docker/` (visible on the Podroid host at `/mnt/persist/nixos/persist/docker/`) and is included in nightly Restic backups.

<details>
<summary><b>Option A: Restore All Container Appdata from Restic Backup (Disaster Recovery)</b></summary>

After finishing Step 5 (`restic-password` and `rclone.conf` configured), restore `/persist/docker` from your latest Dropbox snapshot:

```bash
ssh -p 2222 root@192.168.1.14 '
  RCLONE_CONFIG=/persist/secrets/rclone.conf \
    restic -r rclone:dropbox:backups/kir-s26-ultra \
    --password-file /persist/secrets/restic-password --no-cache \
    restore latest --target / --include /persist/docker
  systemctl restart \
    docker-autobrr \
    docker-smartthings-mqtt-bridge docker-3x-ui
'
```

</details>

<details>
<summary><b>Option B: Fresh Appdata Directories & Per-Service Settings</b></summary>

1. **Create persistent directories** with UID `1000:1000` ownership for non-root containers:
   ```bash
   ssh -p 2222 root@192.168.1.14 '
     mkdir -p /persist/docker/{autobrr,3x-ui,smartthings-mqtt-bridge}
     chown -R 1000:1000 /persist/docker/autobrr
   '
   ```

2. **Service-by-service configuration**:
   - **Homepage (`http://192.168.1.14:3001/`)** & **Dozzle Agent (`192.168.1.14:7007`)**: 100% declarative in Nix ([`modules/homepage.nix`](modules/homepage.nix) / [`modules/dozzle.nix`](modules/dozzle.nix)); no appdata setup required.
   - **Autobrr (`http://192.168.1.14:7474/`)**: Stored in `/persist/docker/autobrr` (`autobrr.db`, `config.toml`). Configure indexers, IRC networks, and download client (`http://192.168.1.10:8081` for qBittorrent) in the Web UI.
   - **SmartThings MQTT Bridge (`http://192.168.1.14:8765/health`)**: Connects declaratively to HA Mosquitto VIP `192.168.1.9:1883` (`hosts/kir-s26-ultra/default.nix`). Copy or authenticate `storage_state.json` at `/persist/docker/smartthings-mqtt-bridge/storage_state.json`, then restart `docker-smartthings-mqtt-bridge`.

</details>

### 7. Verify Services & Test Backups
```bash
ssh -p 2222 root@192.168.1.14 '
  docker ps
  rpi-services-status
  systemctl start restic-backups-persist.service
  journalctl -u restic-backups-persist.service -n 20 --no-pager
  RCLONE_CONFIG=/persist/secrets/rclone.conf \
    restic -r rclone:dropbox:backups/kir-s26-ultra \
    --password-file /persist/secrets/restic-password --no-cache snapshots
'
```

### 8. Deploying Future Updates
After editing Nix configurations, build and live-activate updates over NixOS SSH port `2222` (`docker-rebuild.sh` detects the container target and automatically uses `switch` for zero-reboot activation; `podroid-bootstrap.sh` is only needed once on a fresh Podroid setup):

```bash
# Local repository:
./docker-rebuild.sh kir-s26-ultra

# Or zero-repo Docker deployment:
docker run --rm -it --net=host -e TARGET_IP=192.168.1.14 \
  -v ~/.ssh:/root/.ssh:ro -v ${SSH_AUTH_SOCK:-/dev/null}:/ssh-agent:ro \
  ghcr.io/willyzha/rpi-nix-builder:latest kir-s26-ultra switch
```

---

## Initial Setup on Google Pixel 9 Pro (Podroid)

Like `kir-s26-ultra`, `kir-pixel9-pro` runs as a persistent NixOS system container (`boot.isContainer = true`) inside [Podroid](https://github.com/ExTV/Podroid), using the Pixel 9 Pro's **AVF / pKVM** virtualization backend (`192.168.1.15`).

### 1. Podroid VM & Port Forwards
1. Install Podroid on the Pixel 9 Pro, enable **SSH** (Dropbear `:9922`), enable **Auto-start / Auto-restart VM**, set Android Battery usage to **Unrestricted**, and allocate **8 GB RAM**.
2. Assign static DHCP reservation `192.168.1.15` on `kir-router`.
3. Bootstrap the NixOS container and verify SSH on `:2222`:
   ```bash
   TARGET_HOST=kir-pixel9-pro ./docker/podroid-bootstrap.sh 192.168.1.15
   ssh -p 2222 root@192.168.1.15 "hostname && rpi-services-status"
   ```
4. Register persistent Podroid port forwards (Dozzle, Kirkland HA, Ottawa HA, Health API, and HomeKit bridges):
   ```bash
   ssh -p 9922 root@192.168.1.15 '
     cat <<'\''EOF'\'' > /mnt/persist/nixos/podroid-forwards.conf
   7007 7007 tcp
   8123 8123 tcp
   8124 8124 tcp
   9199 9199 tcp
   21064 21064 tcp
   21065 21065 tcp
   21066 21066 tcp
   EOF
     while read -r h g proto _; do
       /usr/local/bin/podroid-forward add "$h" "$g" "$proto"
     done < /mnt/persist/nixos/podroid-forwards.conf
     /usr/local/bin/podroid-forward list
   '
   ```

### 2. Tailscale, Secrets & Home Assistant Appdata
1. Connect Tailscale (`--accept-routes` for Ottawa `192.168.2.0/24`; `tailscale-lan-route-fix.service` keeps Kirkland `192.168.1.0/24` local):
   ```bash
   ssh -p 2222 root@192.168.1.15 "tailscale up --accept-routes --accept-dns=false"
   ```
2. Run onboarding (`ssh -p 2222 -t root@192.168.1.15 "rpi-onboard"`) for `mqtt.env` (`MQTT_HOST=192.168.1.9`), `restic-password`, and `rclone.conf`.
3. Place or restore Home Assistant `/config` directories under `/persist/docker/homeassistant` (`:8123`) and `/persist/docker/homeassistant-ottawa` (`:8124`), then deploy updates anytime via `./docker-rebuild.sh kir-pixel9-pro`.

---

## Declarative OpenWrt Router Management (`kir-router`)

The Netgear WAX202 router (`192.168.1.1`) is configured declaratively from [`openwrt/hosts/kir-router.nix`](openwrt/hosts/kir-router.nix) and compiled into deterministic UCI commands by [`openwrt/lib/uci.nix`](openwrt/lib/uci.nix).

### Secrets Setup
Sensitive credentials (Wi-Fi passphrases, root password hash if managed) are kept in a gitignored env file and substituted cleanly at deploy time:
```bash
cp openwrt/secrets.env.example openwrt/secrets.env
# Or pull current secrets directly from the running router:
./openwrt-deploy.sh pull-secrets kir-router
```

### Deployment Workflow ([`./openwrt-deploy.sh`](openwrt-deploy.sh))
| Command | Description |
| :--- | :--- |
| `./openwrt-deploy.sh backup kir-router` | Saves a timestamped `sysupgrade -b` tarball under gitignored `openwrt/backups/` |
| `./openwrt-deploy.sh diff kir-router` | Evaluates the Nix config, validates UCI syntax on `192.168.1.1`, and prints semantic diffs |
| `./openwrt-deploy.sh switch kir-router` | Runs `backup` + `diff`, installs missing `opkg` packages, reloads affected services, and arms a **90-second auto-rollback** timer until SSH confirmation completes |

---

## Automated Testing & CI

### 1. Fast Systemd Container Integration Test

A dedicated integration test runner ([`tests/test-systemd-container.sh`](tests/test-systemd-container.sh)) validates the complete system closure, in-container activation, starter secret stubs, onboarding wizard, custom utility syntax, and systemd service declarations:

```bash
# Test all nodes in Docker (fast ~15s cached):
./docker-rebuild.sh test-container

# Test a single node:
./docker-rebuild.sh ott-pi-primary test-container
./docker-rebuild.sh kir-pi-primary test-container
./docker-rebuild.sh kir-pi-secondary test-container
./docker-rebuild.sh kir-s26-ultra test-container
./docker-rebuild.sh kir-pixel9-pro test-container
```

**What the test verifies:**
1. **Flake Evaluation**: Evaluates NixOS configuration without syntax or attribute errors.
2. **System Closure Build**: Builds system toplevel (`system.build.toplevel`).
3. **In-Container Activation**: Boots the activation script in an isolated container environment.
4. **Starter Secret Stubs**: Runs `rpi-init-secrets`, verifies `0700` secret directory permissions, and validates that all required secret files and starter keypairs exist so no services crash on first boot.
5. **Onboarding Check**: Executes `rpi-onboard --check` non-interactively to ensure all secrets are accounted for.
6. **Utility Syntax**: Validates bash syntax (`bash -n`) across all custom management scripts (`rpi-check-update`, `rpi-mqtt-monitor`, `rpi-persist-save`, `rpi-services-status`, `rpi-rebuild`, `rpi-wg-client`).
7. **Service Unit Declarations**: Verifies that all expected systemd unit files are declared and compiled into the target system profile.

### 2. Daily GitHub Actions Workflow (Zero-Waste Gating)

A scheduled GitHub Actions workflow ([`.github/workflows/daily-test.yml`](.github/workflows/daily-test.yml)) runs daily at 04:00 UTC on native `ubuntu-24.04-arm` runners.

- **24-Hour Commit Gating**: A lightweight gatekeeper step runs first. If no commits were pushed to `main` in the last 24 hours, the test suite is skipped automatically in ~3 seconds, consuming zero ARM runner minutes.
- **Manual & PR Triggers**: Can be triggered manually via **Actions -> Daily Systemd Integration Test -> Run workflow** or on any pull request targeting `main`.

---

### Automated Image Generation (GitHub Actions)

Images are built automatically by GitHub Actions:
- **On Tag**: Push any version tag (e.g. `git tag v0.2.6 && git push --tags`) to trigger a build and publish a GitHub Release with the flashable images and checksums.
- **On Demand**: Go to the **Actions** tab in GitHub -> select **Build & Release Flashable SD Images** -> click **Run workflow** -> choose `kir-pi-primary`, `kir-pi-secondary`, `ott-pi-primary`, or `all`.