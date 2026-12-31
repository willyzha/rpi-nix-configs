{ config, lib, pkgs, ... }:

let
  cfg = config.services.homepage-dashboard-cluster;
  logOpts = lib.optionals (cfg.logDriver == "json-file") [
    "--log-opt=max-size=5m"
    "--log-opt=max-file=2"
  ];

  settingsYaml = ''
    title: Homelab Dashboard
    theme: dark
    color: slate
    headerStyle: clean
    statusStyle: dot
    layout:
      Cluster HA & Observability:
        style: row
        columns: 3
      kir-pi-primary (192.168.1.11):
        style: row
        columns: 4
      kir-pi-secondary (192.168.1.12):
        style: row
        columns: 4
      kir-s26-ultra (192.168.1.14):
        style: row
        columns: 4
      kir-pixel9-pro (192.168.1.15):
        style: row
        columns: 4
      Network & Unraid (Wake-on-Demand):
        style: row
        columns: 4
  '';

  servicesYaml = ''
    - Cluster HA & Observability:
        - Dozzle (All Container Logs):
            icon: dozzle.png
            href: http://192.168.1.11:8088
            siteMonitor: http://192.168.1.11:8088
            description: Live logs for kir-pi-primary, kir-pi-secondary, kir-s26-ultra, and kir-pixel9-pro
        - SWAG Reverse Proxy (HA VIP):
            icon: nginx-proxy-manager.png
            siteMonitor: http://192.168.1.9:9199/tcp/443
            description: Reverse proxy (VIP 192.168.1.9:443)
            widget:
              type: customapi
              url: http://192.168.1.9:9199/vip
              refreshInterval: 30000
              mappings:
                - field: host
                  label: Active Node
                  format: text
                - field: ip
                  label: Node IP
                  format: text
        - Mosquitto MQTT (HA VIP):
            icon: mosquitto.png
            siteMonitor: http://192.168.1.9:9199/tcp/1883
            description: MQTT broker (VIP 192.168.1.9:1883)
            widget:
              type: customapi
              url: http://192.168.1.9:9199/vip
              refreshInterval: 30000
              mappings:
                - field: host
                  label: Active Node
                  format: text
                - field: ip
                  label: Node IP
                  format: text

    - kir-pi-primary (192.168.1.11):
        - AdGuard Home (Primary):
            icon: adguard-home.png
            href: http://192.168.1.11:3000
            siteMonitor: http://192.168.1.11:3000
            description: Primary DNS & ad blocker
        - UPSWake Health:
            icon: mdi-battery-charging
            href: http://192.168.1.11:8080/health
            siteMonitor: http://192.168.1.11:8080/health
            description: CyberPower UPS Wake-on-LAN monitor
        - NUT UPS Server:
            icon: mdi-battery-heart-variant
            siteMonitor: http://192.168.1.11:9199/tcp/3493
            description: CyberPower UPS daemon (port 3493)
        - Mosquitto (Primary):
            icon: mosquitto.png
            siteMonitor: http://192.168.1.11:9199/unit/mosquitto
            description: Native MQTT broker (port 1883)
        - SWAG (Primary):
            icon: nginx-proxy-manager.png
            siteMonitor: http://192.168.1.11:9199/unit/docker-swag
            description: Nginx reverse proxy container
        - Keepalived (Primary):
            icon: mdi-lan-connect
            siteMonitor: http://192.168.1.11:9199/unit/keepalived
            description: VRRP failover (priority 105)
        - Tailscale (Primary):
            icon: tailscale.png
            siteMonitor: http://192.168.1.11:9199/unit/tailscaled
            description: Subnet router & exit node
        - ESPresense Tracker:
            icon: mdi-bluetooth
            siteMonitor: http://192.168.1.11:9199/unit/espresense-tracker
            description: BLE presence tracker to MQTT
        - Cloudflare DDNS (Primary):
            icon: cloudflare.png
            siteMonitor: http://192.168.1.11:9199/unit/cloudflare-dyndns.timer
            description: WAN DNS updater timer
        - Restic Backup (Primary):
            icon: mdi-backup-restore
            siteMonitor: http://192.168.1.11:9199/unit/restic-backups-persist.timer
            description: Daily Dropbox backup timer
        - Unraid WoL Proxy (Primary):
            icon: mdi-power-standby
            siteMonitor: http://192.168.1.11:9199/unit/unraid-wol-proxy
            description: Auto-Wake Unraid on proxy access
        - iOS Backup Vault Coordinator (Primary):
            icon: mdi-cellphone-arrow-down
            siteMonitor: http://192.168.1.11:9199/unit/iphone-backup-coordinator
            description: HA iOS Backup Vault scheduler (VIP 9197)
        - HomeKit mDNS Relay (LAN):
            icon: mdi-apple
            siteMonitor: http://192.168.1.11:9199/unit/mdns-relay
            description: Multicast bridge to Pixel 9 Pro
        - dLight Multi-Client Relay:
            icon: mdi-lamp
            siteMonitor: http://192.168.1.11:9199/unit/dlight-relay
            description: TCP proxy for Bedroom dLight (port 3333)

    - kir-pi-secondary (192.168.1.12):
        - AdGuard Home (Secondary):
            icon: adguard-home.png
            href: http://192.168.1.12:3000
            siteMonitor: http://192.168.1.12:3000
            description: Secondary DNS & ad blocker
        - Home Assistant Matter Hub:
            icon: matter.png
            href: http://192.168.1.12:8482
            siteMonitor: http://192.168.1.12:8482
            description: Matter bridge to Apple/Google/Alexa
        - WireGuard VPN:
            icon: wireguard.png
            siteMonitor: http://192.168.1.12:9199/unit/wireguard-wg0.target
            description: Kernel VPN server (UDP 51821)
        - Mosquitto (Secondary):
            icon: mosquitto.png
            siteMonitor: http://192.168.1.12:9199/unit/mosquitto
            description: Native MQTT failover broker
        - SWAG (Secondary):
            icon: nginx-proxy-manager.png
            siteMonitor: http://192.168.1.12:9199/unit/docker-swag
            description: Failover Nginx reverse proxy
        - Keepalived (Secondary):
            icon: mdi-lan-connect
            siteMonitor: http://192.168.1.12:9199/unit/keepalived
            description: VRRP failover (priority 100)
        - Tailscale (Secondary):
            icon: tailscale.png
            siteMonitor: http://192.168.1.12:9199/unit/tailscaled
            description: Subnet router & exit node
        - Cloudflare DDNS (Secondary):
            icon: cloudflare.png
            siteMonitor: http://192.168.1.12:9199/unit/cloudflare-dyndns.timer
            description: Redundant WAN DNS updater timer
        - Dozzle Agent (Secondary):
            icon: dozzle.png
            siteMonitor: http://192.168.1.12:9199/unit/docker-dozzle-agent
            description: Container log agent (port 7007)
        - Restic Backup (Secondary):
            icon: mdi-backup-restore
            siteMonitor: http://192.168.1.12:9199/unit/restic-backups-persist.timer
            description: Daily Dropbox backup timer
        - Unraid WoL Proxy (Secondary):
            icon: mdi-power-standby
            siteMonitor: http://192.168.1.12:9199/unit/unraid-wol-proxy
            description: HA standby Wake-on-LAN proxy
        - iOS Backup Vault Coordinator (Secondary):
            icon: mdi-cellphone-arrow-down
            siteMonitor: http://192.168.1.12:9199/unit/iphone-backup-coordinator
            description: HA standby iOS Backup Vault scheduler
        - Bluetooth Proxy (ESPHome):
            icon: mdi-bluetooth
            siteMonitor: http://192.168.1.12:9199/unit/btproxy
            description: BLE proxy via USB UB500 (port 6053)

    - kir-s26-ultra (192.168.1.14):
        - Autobrr:
            icon: autobrr.png
            href: http://192.168.1.14:7474
            siteMonitor: http://192.168.1.14:7474
            description: Release automation
        - 3x-ui:
            icon: mdi-shield-lock
            href: "{{HOMEPAGE_VAR_XUI_URL}}"
            siteMonitor: http://127.0.0.1:9199/unit/docker-3x-ui
            description: Xray VPN panel & proxy
        - Tailscale (S26 Ultra):
            icon: tailscale.png
            siteMonitor: http://127.0.0.1:9199/unit/tailscaled
            description: Mesh VPN daemon
        - Dozzle Agent (S26 Ultra):
            icon: dozzle.png
            siteMonitor: http://127.0.0.1:9199/unit/docker-dozzle-agent
            description: Container log agent (port 7007)
        - Restic Backup (S26 Ultra):
            icon: mdi-backup-restore
            siteMonitor: http://127.0.0.1:9199/unit/restic-backups-persist.timer
            description: Daily Dropbox backup timer

    - kir-pixel9-pro (192.168.1.15):
        - Home Assistant (Kirkland):
            icon: home-assistant.png
            href: http://192.168.1.15:8123
            siteMonitor: http://192.168.1.15:8123
            description: Primary smart home hub
        - Home Assistant (Ottawa):
            icon: home-assistant.png
            href: http://192.168.1.15:8124
            siteMonitor: http://192.168.1.15:8124
            description: Remote Ottawa smart home hub
        - SmartThings Bridge:
            icon: mdi-home-automation
            href: http://192.168.1.15:8765/
            siteMonitor: http://192.168.1.15:8765/health
            description: SmartThings MQTT bridge & sign-in UI
        - Tailscale (Pixel 9 Pro):
            icon: tailscale.png
            siteMonitor: http://192.168.1.15:9199/unit/tailscaled
            description: Ottawa subnet client
        - HomeKit mDNS Relay:
            icon: mdi-apple
            siteMonitor: http://192.168.1.15:9199/unit/mdns-relay
            description: Multicast bridge via kir-pi-primary
        - Dozzle Agent (Pixel 9 Pro):
            icon: dozzle.png
            siteMonitor: http://192.168.1.15:9199/unit/docker-dozzle-agent
            description: Container log agent (port 7007)
        - Restic Backup (Pixel 9 Pro):
            icon: mdi-backup-restore
            siteMonitor: http://192.168.1.15:9199/unit/restic-backups-persist.timer
            description: Daily Dropbox backup timer

    - Network & Unraid (Wake-on-Demand):
        - kir-router (OpenWrt):
            icon: openwrt.png
            href: http://192.168.1.1
            siteMonitor: http://192.168.1.1
            description: Netgear WAX202 OpenWrt router
        - Unraid Server (Ditto):
            icon: unraid.png
            href: "https://unraid.{{HOMEPAGE_VAR_DOMAIN}}"
            description: Sleeping NAS (wakes via SWAG WoL; status is passive)
            widget:
              type: customapi
              url: http://192.168.1.9:9198/status?port=80
              refreshInterval: 30000
              mappings:
                - field: online
                  label: Online
                  format: text
        - iOS Backup Vault:
            icon: mdi-apple-ios
            description: Passive encrypted iOS Backup Vault status (never wakes Unraid)
            widget:
              type: customapi
              url: http://192.168.1.9:9197/status
              refreshInterval: 30000
              mappings:
                - field: summary
                  label: Status
                  format: text
                - field: state
                  label: Worker
                  format: text
                - field: role
                  label: Active Pi
                  format: text
        - Jellyfin:
            icon: jellyfin.png
            href: "https://jellyfin.{{HOMEPAGE_VAR_DOMAIN}}"
            description: Media server (auto-wakes Unraid)
        - Immich:
            icon: immich.png
            href: "https://immich.{{HOMEPAGE_VAR_DOMAIN}}"
            description: Photo backup & library (auto-wakes Unraid)
        - Jellyseerr:
            icon: overseerr.png
            href: "https://jellyseerr.{{HOMEPAGE_VAR_DOMAIN}}"
            description: Media requests (auto-wakes Unraid)
        - Frigate:
            icon: frigate.png
            href: "https://frigate.{{HOMEPAGE_VAR_DOMAIN}}"
            description: Camera NVR (auto-wakes Unraid)
        - Prowlarr:
            icon: prowlarr.png
            href: http://192.168.1.10:9696
            description: Indexer manager (Unraid)
  '';

  widgetsYaml = ''
    - resources:
        label: S26 Ultra
        cpu: true
        memory: true
    - datetime:
        text_size: xl
        format:
          timeStyle: short
  '';

  bookmarksYaml = ''
    []
  '';

  customCss = ''
    /* Visually distinguish clickable Web UI cards (with href -> <a>) from status-only cards (<div>) */
    .service-card:has(a.service-title-text) {
      border-left: 3px solid rgba(56, 189, 248, 0.7);
      cursor: pointer;
    }

    .service-card:has(a.service-title-text):hover {
      border-left-color: rgb(56, 189, 248);
    }

    a.service-title-text::after {
      content: "\2197";
      display: inline-flex;
      align-items: center;
      justify-content: center;
      align-self: flex-end;
      flex-shrink: 0;
      margin: 0 0.4rem 0.35rem 0.25rem;
      padding: 0 0.35rem;
      height: 1.25rem;
      font-size: 0.75rem;
      line-height: 1;
      font-weight: 600;
      color: rgba(186, 230, 253, 0.9);
      background: rgba(56, 189, 248, 0.14);
      border: 1px solid rgba(56, 189, 248, 0.35);
      border-radius: 0.375rem;
      transition: background-color 0.15s ease, color 0.15s ease, border-color 0.15s ease;
    }

    .service-card:hover a.service-title-text::after {
      background: rgba(56, 189, 248, 0.28);
      border-color: rgba(56, 189, 248, 0.7);
      color: rgb(224, 242, 254);
    }

    /* Keep status-only cards aligned cleanly without misleading hover highlight */
    .service-card:not(:has(a.service-title-text)) {
      border-left: 3px solid rgba(148, 163, 184, 0.18);
      cursor: default;
    }

    .service-card:not(:has(a.service-title-text)):hover {
      background-color: rgba(255, 255, 255, 0.05) !important;
      color: inherit !important;
    }
  '';

  homepageConfigDir = pkgs.runCommand "homepage-config" { } ''
    mkdir -p "$out/logs"
    cat <<'EOF' > "$out/settings.yaml"
    ${settingsYaml}
    EOF
    cat <<'EOF' > "$out/services.yaml"
    ${servicesYaml}
    EOF
    cat <<'EOF' > "$out/widgets.yaml"
    ${widgetsYaml}
    EOF
    cat <<'EOF' > "$out/bookmarks.yaml"
    ${bookmarksYaml}
    EOF
    cat <<'EOF' > "$out/custom.css"
    ${customCss}
    EOF
    : > "$out/custom.js"
    printf -- '---\n' > "$out/docker.yaml"
    printf -- '---\n' > "$out/kubernetes.yaml"
    printf -- '---\n' > "$out/proxmox.yaml"
  '';
in
{
  options.services.homepage-dashboard-cluster = {
    enable = lib.mkEnableOption "Homepage homelab dashboard container";

    port = lib.mkOption {
      type = lib.types.port;
      default = 3001;
      description = "HTTP port for Homepage Web UI (avoiding AdGuard 3000).";
    };

    logDriver = lib.mkOption {
      type = lib.types.str;
      default = "journald";
      description = "Docker log driver for the Homepage container.";
    };

    configHostPrefix = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "Host path prefix for Nix store mounts (e.g., /mnt/persist on Podroid).";
    };

    environmentFiles = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Optional env files passed to the Homepage container (e.g. HOMEPAGE_VAR_* secrets).";
    };
  };

  config = lib.mkIf cfg.enable {
    virtualisation.oci-containers.backend = lib.mkDefault "docker";

    virtualisation.oci-containers.containers.homepage = {
      image = "ghcr.io/gethomepage/homepage:latest";
      autoStart = true;
      log-driver = cfg.logDriver;
      environmentFiles = cfg.environmentFiles;
      environment = {
        PORT = toString cfg.port;
        HOMEPAGE_ALLOWED_HOSTS = "*";
        NODE_OPTIONS = "--max-old-space-size=96";
        TZ = lib.mkDefault "America/Los_Angeles";
      };
      volumes = [
        "${cfg.configHostPrefix}${homepageConfigDir}:/app/config:ro"
      ];
      extraOptions = [
        "--network=host"
        "--read-only"
        "--tmpfs=/app/config/logs:size=4M,mode=1777"
        "--tmpfs=/app/.next/cache:size=16M,mode=1777"
        "--tmpfs=/tmp:size=16M,mode=1777"
      ] ++ logOpts;
    };
  };
}
