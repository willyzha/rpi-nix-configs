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

  # ---------------------------------------------------------------------------
  # Docker Containers (Offloaded from Unraid via Podroid host Docker socket)
  # ---------------------------------------------------------------------------
  # Example container declaration using Podroid's host Docker daemon:
  #   virtualisation.oci-containers.containers = {
  #     example-app = {
  #       image = "ghcr.io/example/app:latest";
  #       autoStart = true;
  #       ports = [ "8080:8080" ];
  #       volumes = [ "/mnt/persist/docker/example-app:/data" ];
  #       extraOptions = [ "--restart=unless-stopped" ];
  #     };
  #   };
  virtualisation.oci-containers.containers = { };

  system.stateVersion = "24.05";
}
