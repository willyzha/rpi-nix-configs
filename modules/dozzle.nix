{ config, lib, pkgs, ... }:

let
  cfg = config.services.dozzle-cluster;
  logOpts = lib.optionals (cfg.logDriver == "json-file") [
    "--log-opt=max-size=5m"
    "--log-opt=max-file=2"
  ];
  commonExtraOptions = [
    "--network=host"
    "--read-only"
    "--memory=${if cfg.role == "hub" then "64m" else "48m"}"
    "--tmpfs=/tmp:size=8M"
    "--tmpfs=/data:size=4M,mode=1777"
  ] ++ logOpts;
in
{
  options.services.dozzle-cluster = {
    enable = lib.mkEnableOption "Dozzle container log viewer (hub or agent)";

    role = lib.mkOption {
      type = lib.types.enum [ "hub" "agent" ];
      default = "agent";
      description = "Run Dozzle as the central web UI hub or a lightweight node agent.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = if cfg.role == "hub" then 8088 else 7007;
      description = "Port to bind for the Dozzle hub HTTP UI or agent gRPC server.";
    };

    remoteAgents = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "List of remote Dozzle agent endpoints (host:port) connected by the hub.";
    };

    logDriver = lib.mkOption {
      type = lib.types.str;
      default = "journald";
      description = "Docker log driver for the Dozzle container.";
    };
  };

  config = lib.mkIf cfg.enable {
    virtualisation.oci-containers.backend = lib.mkDefault "docker";

    virtualisation.oci-containers.containers =
      if cfg.role == "hub" then {
        dozzle = {
          image = "amir20/dozzle:latest";
          autoStart = true;
          log-driver = cfg.logDriver;
          environment = {
            DOZZLE_ADDR = ":${toString cfg.port}";
            DOZZLE_HOSTNAME = config.networking.hostName;
            DOZZLE_NO_ANALYTICS = "true";
            DOZZLE_DISABLE_SETUP_WIZARD = "true";
          } // lib.optionalAttrs (cfg.remoteAgents != [ ]) {
            DOZZLE_REMOTE_AGENT = lib.concatStringsSep "," cfg.remoteAgents;
          };
          volumes = [
            "/var/run/docker.sock:/var/run/docker.sock:ro"
          ];
          extraOptions = commonExtraOptions;
        };
      } else {
        dozzle-agent = {
          image = "amir20/dozzle:latest";
          autoStart = true;
          log-driver = cfg.logDriver;
          cmd = [ "agent" ];
          environment = {
            DOZZLE_AGENT_ADDR = ":${toString cfg.port}";
            DOZZLE_HOSTNAME = config.networking.hostName;
            DOZZLE_NO_ANALYTICS = "true";
          };
          volumes = [
            "/var/run/docker.sock:/var/run/docker.sock:ro"
          ];
          extraOptions = commonExtraOptions;
        };
      };
  };
}
