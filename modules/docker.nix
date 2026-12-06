{ config, lib, pkgs, ... }:

{
  # Docker container runtime configuration
  virtualisation.docker = {
    enable = true;
    enableOnBoot = true;

    # Point docker storage directly to the raw ext4 persistent partition (/persist-raw)
    # rather than the /persist OverlayFS, because Linux kernel overlay2 cannot run on an OverlayFS.
    # Send container logs to volatile journald (RAM) instead of writing *-json.log to SD card.
    daemon.settings = {
      data-root = "/persist-raw/var/lib/docker";
      storage-driver = "overlay2";
      log-driver = "journald";
    };
  };

  systemd.services.docker = {
    after = [ "persist\\x2draw.mount" "persist.mount" ];
    requires = [ "persist\\x2draw.mount" "persist.mount" ];
  };

  # Make docker-compose CLI available
  environment.systemPackages = with pkgs; [
    docker-compose
  ];
}
