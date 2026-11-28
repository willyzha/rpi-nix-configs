{ config, lib, pkgs, ... }:

{
  imports = [
    ../../modules/common.nix
    ../../modules/podroid-container.nix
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

  # Restic daily backup of persistent NixOS state, Tailscale state, and container appdata
  services.restic.backups.persist = {
    paths = [
      "/persist"
      "/var/lib/tailscale"
    ];
    exclude = [
      "/persist/var/cache"
      "/persist/docker/cleanuparr/logs"
    ];
  };

  # ---------------------------------------------------------------------------
  # Docker Containers (Managed declaratively via Podroid host Docker socket)
  # Note: Host volume paths resolve in Podroid's Alpine namespace, where NixOS
  # /persist resides at /mnt/persist/nixos/persist.
  # ---------------------------------------------------------------------------
  virtualisation.oci-containers.containers = {
    cleanuparr = {
      image = "ghcr.io/cleanuparr/cleanuparr:latest";
      autoStart = true;
      log-driver = "json-file";
      ports = [ "11011:11011" ];
      environment = {
        PUID = "1000";
        PGID = "1000";
        UMASK = "022";
        TZ = "America/Los_Angeles";
      };
      volumes = [
        "/mnt/persist/nixos/persist/docker/cleanuparr:/config"
      ];
      extraOptions = [
        "--log-opt=max-size=5m"
        "--log-opt=max-file=2"
      ];
    };
  };

  system.stateVersion = "24.05";
}
