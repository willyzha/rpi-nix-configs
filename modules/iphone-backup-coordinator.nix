{ config, lib, pkgs, ... }:

let
  cfg = config.services.iphone-backup-coordinator;

  coordinatorScript = pkgs.writers.writePython3 "iphone-backup-coordinator" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ../scripts/iphone-backup-coordinator.py);
in
{
  options.services.iphone-backup-coordinator = {
    enable = lib.mkEnableOption "HA iPhone/iPad backup coordinator";

    port = lib.mkOption {
      type = lib.types.port;
      default = 9197;
      description = "HTTP listen port for /health, passive /status, and /trigger.";
    };

    vipIp = lib.mkOption {
      type = lib.types.str;
      default = "192.168.1.9";
      description = "Keepalived VIP address; only the node holding this IP runs scheduling and backups.";
    };

    envFile = lib.mkOption {
      type = lib.types.str;
      default = "/persist/secrets/iphone-backup.env";
      description = "Path to env file defining DEVICES, WORKER_AUTH_TOKEN, and optional Discord webhook.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/persist/var/cache/iphone-backup";
      description = "Directory in /persist OverlayFS storing state.json with zero SD wear.";
    };

    wolProxyUrl = lib.mkOption {
      type = lib.types.str;
      default = "http://127.0.0.1:9198";
      description = "Local unraid-wol-proxy HTTP base URL.";
    };

    workerUrl = lib.mkOption {
      type = lib.types.str;
      default = "http://192.168.1.10:9872";
      description = "Unraid iphone-backup-worker HTTP base URL.";
    };

    timezone = lib.mkOption {
      type = lib.types.str;
      default = "America/Los_Angeles";
      description = "IANA timezone used for awake window evaluation.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0755 root root -"
    ];

    systemd.services.iphone-backup-coordinator = {
      description = "HA Encrypted iPhone Backup Coordinator";
      after = [ "network-online.target" "persist.mount" ];
      wants = [ "network-online.target" "persist.mount" ];
      wantedBy = [ "multi-user.target" ];

      path = with pkgs; [
        iproute2
        iputils
        avahi
        systemd
        config.system.path
      ];

      environment = {
        ENV_FILE = cfg.envFile;
        STATE_DIR = cfg.stateDir;
        LISTEN_PORT = toString cfg.port;
        VIP_IP = cfg.vipIp;
        WOL_PROXY_URL = cfg.wolProxyUrl;
        WORKER_URL = cfg.workerUrl;
        NODE_NAME = config.networking.hostName;
        TIMEZONE = cfg.timezone;
        TZ = cfg.timezone;
        TZDIR = "${pkgs.tzdata}/share/zoneinfo";
      };

      serviceConfig = {
        ExecStart = "${coordinatorScript}";
        EnvironmentFile = [ "-${cfg.envFile}" ];
        User = "root";
        Restart = "always";
        RestartSec = "5s";
        MemoryMax = "32M";
      };
    };
  };
}
