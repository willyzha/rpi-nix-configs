{ config, lib, pkgs, ... }:

let
  cfg = config.services.restic-backup-cluster;
  hostName = config.networking.hostName;
  calendarTime =
    if hostName == "kir-pi-secondary" then "04:30"
    else if hostName == "kir-s26-ultra" then "04:00"
    else if hostName == "kir-pixel9-pro" then "03:30"
    else "03:00";

  prepareScript = ''
    if [ "$(${pkgs.coreutils}/bin/tr -d '[:space:]' < /persist/secrets/restic-password 2>/dev/null || true)" = "changeme" ]; then
      echo "Refusing Restic backup with placeholder password 'changeme'. Run sudo rpi-set-restic-password first." >&2
      exit 1
    fi
  '' + lib.concatMapStringsSep "\n" (db: ''
    if [ -f "${db}" ]; then
      ${pkgs.sqlite}/bin/sqlite3 "${db}" ".timeout 10000" ".backup '${db}.restic-snap'"
    fi
  '') cfg.sqliteDatabases;

  cleanupScript = lib.concatMapStringsSep "\n" (db: ''
    ${pkgs.coreutils}/bin/rm -f "${db}.restic-snap"
  '') cfg.sqliteDatabases;

  postBackupScript = pkgs.writeShellScript "restic-post-backup" ''
    if [ "$SERVICE_RESULT" = "success" ]; then
      ${pkgs.coreutils}/bin/mkdir -p /persist/var/cache/restic
      ${pkgs.coreutils}/bin/date -u +%Y-%m-%dT%H:%M:%SZ > /persist/var/cache/restic/last_success
      if command -v rpi-persist-save >/dev/null 2>&1; then
        rpi-persist-save var/cache/restic || true
      fi
    fi
  '';
in
{
  options.services.restic-backup-cluster = {
    sqliteDatabases = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "SQLite databases to snapshot safely via sqlite3 .backup before Restic runs.";
    };
  };

  config = {
    # Native Restic backup of /persist to Dropbox via Rclone
    services.restic.backups.persist = {
      initialize = true;
      repository = lib.mkDefault "rclone:dropbox:backups/${hostName}";
      rcloneConfigFile = "/persist/secrets/rclone.conf";
      passwordFile = "/persist/secrets/restic-password";
      paths = lib.mkDefault [
        "/persist"
      ];
      exclude = lib.mkDefault [
        "/persist/var/lib/docker"
        "/persist/var/cache"
      ];
      extraBackupArgs = lib.mkDefault [
        "--no-cache"
      ];
      backupPrepareCommand = prepareScript;
      backupCleanupCommand = lib.mkIf (cfg.sqliteDatabases != [ ]) cleanupScript;
      timerConfig = {
        OnCalendar = lib.mkDefault calendarTime;
        Persistent = true;
      };
      pruneOpts = [
        "--keep-daily 7"
        "--keep-weekly 4"
        "--keep-monthly 3"
      ];
    };

    # Resource throttling & safeguards: prevent Restic from pinning CPU/RAM and starving the runtime watchdog
    systemd.services."restic-backups-persist" = {
      serviceConfig = {
        Nice = 19;
        CPUSchedulingPolicy = "idle";
        IOSchedulingClass = "idle";
        IOSchedulingPriority = 7;
        MemoryMax = lib.mkDefault "250M";
        MemoryHigh = lib.mkDefault "180M";
        ExecStopPost = [
          "-${postBackupScript}"
        ];
      };
      environment = {
        GOMAXPROCS = "1";
        GOGC = "20";
      };
    };
  };
}
