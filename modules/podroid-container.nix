{ config, lib, pkgs, ... }:

{
  # Run as a real systemd-based NixOS system container inside Podroid's Docker daemon
  boot.isContainer = true;
  boot.nixStoreMountOpts = lib.mkForce [ ];

  # Override container-config.nix default ("daemon") so root inside the container
  # can write directly to the persistent /nix/store mount via nix copy / nix-env.
  environment.variables.NIX_REMOTE = lib.mkForce "";

  # Disable bare-metal / Raspberry Pi hardware services inherited from common.nix
  services.timesyncd.enable = lib.mkForce false;
  services.earlyoom.enable = lib.mkForce false;
  zramSwap.enable = lib.mkForce false;
  services.avahi.enable = lib.mkForce false;

  # Disable DHCP and interface address management inside the container (Podroid manages host networking)
  networking.useDHCP = lib.mkForce false;
  networking.interfaces = lib.mkForce { };

  # Prevent EBUSY errors on Docker bind-mounted /etc/{resolv.conf,hosts,hostname}
  networking.useHostResolvConf = lib.mkForce false;
  networking.resolvconf.enable = lib.mkForce false;
  environment.etc."resolv.conf".enable = lib.mkForce false;
  environment.etc."hosts".enable = lib.mkForce false;
  environment.etc."hostname".enable = lib.mkForce false;

  # Dedicated NixOS OpenSSH daemon on port 2222 (key-only; Podroid Dropbear stays on 9922 as rescue)
  services.openssh = {
    startWhenNeeded = lib.mkForce false;
    ports = lib.mkDefault [ 2222 ];
    settings.PasswordAuthentication = lib.mkForce false;
    hostKeys = [
      {
        path = "/persist/etc/ssh/ssh_host_ed25519_key";
        type = "ed25519";
      }
      {
        path = "/persist/etc/ssh/ssh_host_rsa_key";
        type = "rsa";
        bits = 4096;
      }
    ];
  };

  # Host-Docker passthrough: virtualisation.oci-containers drives Podroid's host Docker
  # daemon via /mnt/docker.sock (symlinked to /run/docker.sock so /var/run remains a
  # symlink to /run) without running Docker-in-Docker.
  virtualisation.docker.enable = lib.mkForce false;
  virtualisation.docker.package = pkgs.docker-client;
  virtualisation.oci-containers.backend = lib.mkDefault "docker";

  # Keep Nix store and volatile logs bounded inside Podroid virtual disks
  nix.gc = {
    automatic = lib.mkForce true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };
  services.journald.settings.Journal = {
    Storage = lib.mkDefault "volatile";
    RuntimeMaxUse = lib.mkDefault "32M";
  };

  systemd.tmpfiles.rules = [
    "L+ /run/docker.sock - - - - /mnt/docker.sock"
  ];

  # Prevent privileged container from applying bare-metal sysctls & order host-Docker units after /run/docker.sock symlink
  systemd.services = {
    systemd-sysctl.enable = lib.mkForce false;
  } // lib.listToAttrs (map (name:
    lib.nameValuePair "docker-${name}" {
      after = [ "systemd-tmpfiles-setup.service" ];
      wants = [ "systemd-tmpfiles-setup.service" ];
    }
  ) (builtins.attrNames config.virtualisation.oci-containers.containers));

  environment.systemPackages = with pkgs; [
    docker-client
    docker-compose
  ];

  # Ensure persistent directories exist on first boot / activation
  # Note: /persist maps to /mnt/persist/nixos/persist on Podroid's Alpine host.
  system.activationScripts.initPodroidPersist = lib.stringAfter [ "var" ] ''
    mkdir -p /persist/secrets /persist/etc/ssh /persist/docker
    chmod 700 /persist/secrets
  '';
}
