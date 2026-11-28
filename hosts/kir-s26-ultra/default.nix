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
  # Docker Containers (Managed declaratively via Podroid host Docker socket)
  # ---------------------------------------------------------------------------
  virtualisation.oci-containers.containers = { };

  system.stateVersion = "24.05";
}
