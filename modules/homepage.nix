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
      Cluster Observability:
        style: row
        columns: 2
      kir-pi-primary (192.168.1.11):
        style: row
        columns: 3
      kir-pi-secondary (192.168.1.12):
        style: row
        columns: 2
      kir-s26-ultra (192.168.1.14):
        style: row
        columns: 3
      Unraid (192.168.1.10):
        style: row
        columns: 4
  '';

  servicesYaml = ''
    - Cluster Observability:
        - Dozzle (All Container Logs):
            icon: dozzle.png
            href: http://192.168.1.11:8088
            siteMonitor: http://192.168.1.11:8088
            description: Live logs for kir-pi-primary, kir-pi-secondary, and kir-s26-ultra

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
        - SWAG Reverse Proxy (VIP):
            icon: nginx-proxy-manager.png
            href: https://192.168.1.9
            description: Highly available Keepalived VIP reverse proxy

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

    - kir-s26-ultra (192.168.1.14):
        - Cleanuparr:
            icon: mdi-broom
            href: http://192.168.1.14:11011
            siteMonitor: http://192.168.1.14:11011
            description: Automated download queue cleaner
        - Autobrr:
            icon: autobrr.png
            href: http://192.168.1.14:7474
            siteMonitor: http://192.168.1.14:7474
            description: Release automation
        - Prowlarr:
            icon: prowlarr.png
            href: http://192.168.1.14:9696
            siteMonitor: http://192.168.1.14:9696
            description: Indexer manager
        - Seerr:
            icon: overseerr.png
            href: http://192.168.1.14:6055
            siteMonitor: http://192.168.1.14:6055
            description: Media requests
        - SmartThings Bridge:
            icon: mdi-home-automation
            href: http://192.168.1.14:8765/health
            siteMonitor: http://192.168.1.14:8765/health
            description: SmartThings MQTT bridge

    - Unraid (192.168.1.10):
        - Unraid Web UI:
            icon: unraid.png
            href: http://192.168.1.10
            siteMonitor: http://192.168.1.10
            description: Unraid NAS & Docker host
        - Home Assistant:
            icon: home-assistant.png
            href: http://192.168.1.10:8123
            siteMonitor: http://192.168.1.10:8123
            description: Smart home automation
        - Jellyfin:
            icon: jellyfin.png
            href: http://192.168.1.10:8096
            siteMonitor: http://192.168.1.10:8096
            description: Media server
        - Immich:
            icon: immich.png
            href: http://192.168.1.10:8080
            siteMonitor: http://192.168.1.10:8080
            description: Photo & video backup
        - Frigate:
            icon: frigate.png
            href: http://192.168.1.10:8971
            siteMonitor: http://192.168.1.10:8971
            description: Camera NVR & detection
        - Sonarr:
            icon: sonarr.png
            href: http://192.168.1.10:8990
            siteMonitor: http://192.168.1.10:8990
            description: TV shows
        - Radarr:
            icon: radarr.png
            href: http://192.168.1.10:7878
            siteMonitor: http://192.168.1.10:7878
            description: Movies
        - qBittorrent:
            icon: qbittorrent.png
            href: http://192.168.1.10:8081
            siteMonitor: http://192.168.1.10:8081
            description: Download client
        - FlareSolverr:
            icon: mdi-shield-check
            href: http://192.168.1.10:8191
            siteMonitor: http://192.168.1.10:8191
            description: Cloudflare challenge proxy
  '';

  widgetsYaml = ''
    - resources:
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
    : > "$out/custom.css"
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
  };

  config = lib.mkIf cfg.enable {
    virtualisation.oci-containers.backend = lib.mkDefault "docker";

    virtualisation.oci-containers.containers.homepage = {
      image = "ghcr.io/gethomepage/homepage:latest";
      autoStart = true;
      log-driver = cfg.logDriver;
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
