{ config, lib, pkgs, ... }:

{
  # Native Eclipse Mosquitto MQTT Broker (~9-10 MiB RAM, zero SD card writes)
  services.mosquitto = {
    enable = true;
    listeners = [
      {
        port = 1883;
        omitPasswordAuth = true;
        settings.allow_anonymous = true;
        acl = [
          "topic readwrite #"
          "pattern readwrite #"
        ];
      }
    ];
  };

  systemd.services.mosquitto.serviceConfig = {
    Restart = lib.mkForce "always";
    RestartSec = lib.mkForce "3s";
  };

  # Volatile Mosquitto state in RAM: allows mosquitto to save in-memory DB on read-only root
  fileSystems."/var/lib/mosquitto" = {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [ "nosuid" "nodev" "noatime" "mode=0700" "uid=mosquitto" "gid=mosquitto" "size=16M" ];
  };
}
