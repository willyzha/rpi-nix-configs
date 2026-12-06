{ config, lib, pkgs, ... }:

{
  imports = [
    ../../modules/common.nix
    ../../modules/podroid-container.nix
    ../../modules/dozzle.nix
    ../../modules/homepage.nix
    ../../modules/health-endpoint.nix
  ];

  networking.hostName = "kir-s26-ultra";

  # Native Tailscale running inside Podroid's host network namespace (/dev/net/tun)
  services.tailscale = {
    enable = true;
    useRoutingFeatures = "none";
    extraUpFlags = [
      "--accept-dns=false"
    ];
  };

  # Dozzle Log Agent (Streams container logs to kir-pi-primary Dozzle Hub)
  services.dozzle-cluster = {
    enable = true;
    role = "agent";
    port = 7007;
    logDriver = "json-file";
  };

  # Homepage Homelab Dashboard (Moved from kir-pi-primary to save ~100 MiB RAM on 1 GB Pi)
  services.homepage-dashboard-cluster = {
    enable = true;
    port = 3001;
    logDriver = "json-file";
    configHostPrefix = "/mnt/persist";
    environmentFiles = [ "/persist/secrets/homepage.env" ];
  };

  # Restic daily backup of persistent NixOS state, Tailscale state, and container appdata
  services.restic-backup-cluster.sqliteDatabases = [
    "/persist/docker/prowlarr/prowlarr.db"
    "/persist/docker/autobrr/autobrr.db"
    "/persist/docker/3x-ui/db/x-ui.db"
  ];

  services.restic.backups.persist = {
    paths = [
      "/persist"
      "/var/lib/tailscale"
    ];
    extraBackupArgs = [ ];
    exclude = [
      "/persist/var/cache"
      "/persist/docker/prowlarr/logs"
      "/persist/docker/prowlarr/Backups"
      "/persist/docker/prowlarr/prowlarr.db"
      "/persist/docker/prowlarr/prowlarr.db-wal"
      "/persist/docker/prowlarr/prowlarr.db-shm"
      "/persist/docker/prowlarr/logs.db"
      "/persist/docker/prowlarr/logs.db-shm"
      "/persist/docker/prowlarr/logs.db-wal"
      "/persist/docker/autobrr/autobrr.db"
      "/persist/docker/autobrr/autobrr.db-wal"
      "/persist/docker/autobrr/autobrr.db-shm"
      "/persist/docker/3x-ui/db/x-ui.db"
      "/persist/docker/3x-ui/db/x-ui.db-wal"
      "/persist/docker/3x-ui/db/x-ui.db-shm"
    ];
  };

  systemd.services."restic-backups-persist".serviceConfig = {
    MemoryMax = "512M";
    MemoryHigh = "400M";
  };

  # ---------------------------------------------------------------------------
  # Docker Containers (Managed declaratively via Podroid host Docker socket)
  # Note: Host volume paths resolve in Podroid's Alpine namespace, where NixOS
  # /persist resides at /mnt/persist/nixos/persist.
  # ---------------------------------------------------------------------------
  virtualisation.oci-containers.containers = {
    autobrr = {
      image = "ghcr.io/autobrr/autobrr:latest";
      autoStart = true;
      log-driver = "json-file";
      user = "1000:1000";
      ports = [ "7474:7474" ];
      environment = {
        TZ = "America/Los_Angeles";
      };
      volumes = [
        "/mnt/persist/nixos/persist/docker/autobrr:/config"
      ];
      extraOptions = [
        "--log-opt=max-size=5m"
        "--log-opt=max-file=2"
      ];
    };

    prowlarr = {
      image = "linuxserver/prowlarr:latest";
      autoStart = true;
      log-driver = "json-file";
      ports = [ "9696:9696" ];
      environment = {
        PUID = "1000";
        PGID = "1000";
        UMASK = "022";
        TZ = "America/Los_Angeles";
      };
      volumes = [
        "/mnt/persist/nixos/persist/docker/prowlarr:/config"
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
        ENABLE_PAT_ROTATION = "false";
      };
      volumes = [
        "/mnt/persist/nixos/persist/docker/smartthings-mqtt-bridge:/app/data"
      ];
      extraOptions = [
        "--log-opt=max-size=5m"
        "--log-opt=max-file=2"
      ];
    };

    "3x-ui" = {
      image = "ghcr.io/mhsanaei/3x-ui:latest";
      autoStart = true;
      log-driver = "json-file";
      ports = [
        "16802:16802"
        "20443:20443"
        "25482:25482"
      ];
      environment = {
        TZ = "America/Los_Angeles";
        XRAY_VMESS_AEAD_FORCED = "false";
        XUI_ENABLE_FAIL2BAN = "true";
      };
      volumes = [
        "/mnt/persist/nixos/persist/docker/3x-ui/db:/etc/x-ui"
        "/mnt/persist/nixos/persist/docker/3x-ui/cert:/root/cert"
      ];
      extraOptions = [
        "--log-opt=max-size=5m"
        "--log-opt=max-file=2"
      ];
    };
  };

  system.stateVersion = "24.05";
}
