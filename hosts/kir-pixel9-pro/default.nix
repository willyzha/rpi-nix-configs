{ config, pkgs, lib, ... }:

{
  imports = [
    ../../modules/common.nix
    ../../modules/podroid-container.nix
    ../../modules/dozzle.nix
    ../../modules/health-endpoint.nix
    ../../modules/mdns-relay.nix
    ../../modules/container-auto-update.nix
  ];

  networking.hostName = "kir-pixel9-pro";

  # 1. Tailscale client for Ottawa subnet access (keeps 192.168.1.0/24 direct)
  services.tailscale = {
    enable = true;
    useRoutingFeatures = "client";
    extraUpFlags = [
      "--accept-routes"
      "--accept-dns=false"
    ];
  };

  # Ensure Kirkland LAN (192.168.1.0/24) always prefers main routing table over Tailscale routes
  systemd.services.tailscale-lan-route-fix = {
    description = "Keep 192.168.1.0/24 in main routing table alongside Tailscale accept-routes";
    after = [ "network-online.target" "tailscaled.service" ];
    wants = [ "network-online.target" "tailscaled.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      Restart = "on-failure";
      RestartSec = "5s";
      ExecStart = "${pkgs.writeShellScript "tailscale-lan-route-fix" ''
        GW=$(${pkgs.iproute2}/bin/ip route show default | ${pkgs.gawk}/bin/awk '/default/ {print $3; exit}')
        DEV=$(${pkgs.iproute2}/bin/ip route show default | ${pkgs.gawk}/bin/awk '/default/ {print $5; exit}')
        if [ -z "$GW" ] || [ -z "$DEV" ]; then
          echo "Default route not ready yet; retrying..." >&2
          exit 1
        fi
        ${pkgs.iproute2}/bin/ip route replace 192.168.1.0/25 via "$GW" dev "$DEV"
        ${pkgs.iproute2}/bin/ip route replace 192.168.1.128/25 via "$GW" dev "$DEV"
      ''}";
    };
  };

  # 2. Dozzle Log Agent (Streams container logs to kir-pi-primary Dozzle Hub)
  services.dozzle-cluster = {
    enable = true;
    role = "agent";
    port = 7007;
    logDriver = "json-file";
  };

  # 3. Bidirectional HomeKit mDNS Relay (bridges Podroid NAT via kir-pi-primary)
  services.mdns-relay = {
    enable = true;
    role = "remote";
    peerHost = "192.168.1.11";
    relayPort = 5354;
  };

  # 4. Restic daily backup of persistent NixOS state, Tailscale state, and HA appdata
  services.restic-backup-cluster.sqliteDatabases = [ ];

  services.restic.backups.persist = {
    paths = [
      "/persist"
      "/var/lib/tailscale"
    ];
    extraBackupArgs = [ ];
    exclude = [
      "/persist/var/cache"
      "**/__pycache__"
      "/persist/docker/homeassistant/backups"
      "/persist/docker/homeassistant/.cache"
      "/persist/docker/homeassistant/tts"
      "/persist/docker/homeassistant/home-assistant.log*"
      "/persist/docker/homeassistant/home-assistant_v2.db*"
      "/persist/docker/homeassistant-ottawa/backups"
      "/persist/docker/homeassistant-ottawa/.cache"
      "/persist/docker/homeassistant-ottawa/tts"
      "/persist/docker/homeassistant-ottawa/home-assistant.log*"
      "/persist/docker/homeassistant-ottawa/home-assistant_v2.db*"
    ];
  };

  systemd.services."restic-backups-persist".serviceConfig = {
    MemoryMax = "512M";
    MemoryHigh = "400M";
  };

  # Keep only 1 copy of Home Assistant SQLite databases to save Dropbox space
  services.restic.backups.ha-db = let
    haDatabases = [
      "/persist/docker/homeassistant/home-assistant_v2.db"
      "/persist/docker/homeassistant-ottawa/home-assistant_v2.db"
    ];
  in {
    repository = "rclone:dropbox:backups/kir-pixel9-pro-db";
    initialize = true;
    rcloneConfigFile = "/persist/secrets/rclone.conf";
    passwordFile = "/persist/secrets/restic-password";
    paths = map (db: "${db}.restic-snap") haDatabases;
    extraBackupArgs = [ ];
    backupPrepareCommand = ''
      if [ "$(${pkgs.coreutils}/bin/tr -d '[:space:]' < /persist/secrets/restic-password 2>/dev/null || true)" = "changeme" ]; then
        echo "Refusing restic backup: restic-password is still the placeholder 'changeme'." >&2
        exit 1
      fi
      ${builtins.concatStringsSep "\n" (map (db: ''
        if [ -f "${db}" ]; then
          ${pkgs.sqlite}/bin/sqlite3 "${db}" ".timeout 10000" ".backup '${db}.restic-snap'"
        fi
      '') haDatabases)}
    '';
    backupCleanupCommand = ''
      ${builtins.concatStringsSep "\n" (map (db: ''
        rm -f "${db}.restic-snap"
      '') haDatabases)}
    '';
    timerConfig = {
      OnCalendar = "03:40";
      Persistent = true;
    };
    pruneOpts = [
      "--keep-last 1"
    ];
  };

  systemd.services."restic-backups-ha-db" = {
    serviceConfig = {
      Nice = 19;
      CPUSchedulingPolicy = "idle";
      IOSchedulingClass = "idle";
      IOSchedulingPriority = 7;
      MemoryMax = "512M";
      MemoryHigh = "400M";
    };
    environment = {
      GOMAXPROCS = "1";
      GOGC = "20";
    };
  };

  # ---------------------------------------------------------------------------
  # Docker Containers (Managed declaratively via Podroid host Docker socket)
  # Note: Host volume paths resolve in Podroid's Alpine namespace, where NixOS
  # /persist resides at /mnt/persist/nixos/persist.
  # ---------------------------------------------------------------------------
  virtualisation.oci-containers.containers = {
    homeassistant = {
      image = "ghcr.io/home-assistant/home-assistant:stable";
      autoStart = true;
      log-driver = "json-file";
      environment = {
        TZ = "America/Los_Angeles";
      };
      volumes = [
        "/mnt/persist/nixos/persist/docker/homeassistant:/config"
      ];
      extraOptions = [
        "--network=host"
        "--log-opt=max-size=5m"
        "--log-opt=max-file=2"
      ];
    };

    homeassistant-ottawa = {
      image = "ghcr.io/home-assistant/home-assistant:stable";
      autoStart = true;
      log-driver = "json-file";
      ports = [ "8124:8123" ];
      environment = {
        TZ = "America/Toronto";
      };
      volumes = [
        "/mnt/persist/nixos/persist/docker/homeassistant-ottawa:/config"
      ];
      extraOptions = [
        "--log-opt=max-size=5m"
        "--log-opt=max-file=2"
      ];
    };

    smartthings-mqtt-bridge = {
      image = "ghcr.io/willyzha/smartthings-mqtt-bridge:latest";
      autoStart = true;
      log-driver = "json-file";
      ports = [ "8765:8765" ];
      environment = {
        TZ = "America/Los_Angeles";
        MQTT_HOST = "192.168.1.9";
        MQTT_PORT = "1883";
        MQTT_TOPIC_PREFIX = "smartthings";
        MQTT_DISCOVERY_PREFIX = "homeassistant";
      };
      volumes = [
        "/mnt/persist/nixos/persist/docker/smartthings-mqtt-bridge:/app/data"
      ];
      extraOptions = [
        "--log-opt=max-size=5m"
        "--log-opt=max-file=2"
      ];
    };
  };

  # Weekly automated updates for public-facing Home Assistant containers (after 03:30/03:40 backups)
  services.container-auto-update = {
    enable = true;
    onCalendar = "Sun *-*-* 04:45:00";
    containers = [
      {
        name = "homeassistant";
        healthCheckUrl = "http://127.0.0.1:8123/manifest.json";
        healthCheckRequire2xx = true;
        healthTimeout = 180;
      }
      {
        name = "homeassistant-ottawa";
        healthCheckUrl = "http://127.0.0.1:8124/manifest.json";
        healthCheckRequire2xx = true;
        healthTimeout = 180;
      }
    ];
  };

  system.stateVersion = "24.05";
}
