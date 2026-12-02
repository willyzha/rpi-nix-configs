{ config, pkgs, lib, ... }:

{
  imports = [
    ../../modules/common.nix
    ../../modules/podroid-container.nix
    ../../modules/mqtt-monitor.nix
    ../../modules/restic.nix
    ../../modules/dozzle.nix
    ../../modules/health-endpoint.nix
    ../../modules/mdns-relay.nix
  ];

  networking.hostName = "kir-pixel9-pro";

  # 1. Tailscale client for Ottawa subnet access (keeps 192.168.1.0/24 direct)
  services.tailscale = {
    enable = true;
    useRoutingFeatures = "client";
    extraUpFlags = [
      "--accept-routes"
      "--accept-dns=false"
    ];
  };

  # Ensure Kirkland LAN (192.168.1.0/24) always prefers main routing table over Tailscale routes
  systemd.services.tailscale-lan-route-fix = {
    description = "Keep 192.168.1.0/24 in main routing table alongside Tailscale accept-routes";
    after = [ "tailscaled.service" ];
    wants = [ "tailscaled.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.writeShellScript "tailscale-lan-route-fix" ''
        GW=$(${pkgs.iproute2}/bin/ip route show default | ${pkgs.gawk}/bin/awk '/default/ {print $3; exit}')
        DEV=$(${pkgs.iproute2}/bin/ip route show default | ${pkgs.gawk}/bin/awk '/default/ {print $5; exit}')
        if [ -n "$GW" ] && [ -n "$DEV" ]; then
          ${pkgs.iproute2}/bin/ip route replace 192.168.1.0/25 via "$GW" dev "$DEV" 2>/dev/null || true
          ${pkgs.iproute2}/bin/ip route replace 192.168.1.128/25 via "$GW" dev "$DEV" 2>/dev/null || true
        fi
      ''}";
    };
  };

  # 2. Dozzle Log Agent (Streams container logs to kir-pi-primary Dozzle Hub)
  services.dozzle-cluster = {
    enable = true;
    role = "agent";
    port = 7007;
    logDriver = "json-file";
  };

  # 3. Bidirectional HomeKit mDNS Relay (bridges Podroid NAT via kir-pi-primary)
  services.mdns-relay = {
    enable = true;
    role = "remote";
    peerHost = "192.168.1.11";
    relayPort = 5354;
  };

  # 4. Restic daily backup of persistent NixOS state, Tailscale state, and HA/3x-ui appdata
  services.restic.backups.persist = {
    paths = [
      "/persist"
      "/var/lib/tailscale"
    ];
    exclude = [
      "/persist/var/cache"
      "/persist/docker/homeassistant/backups"
      "/persist/docker/homeassistant/.cache"
      "/persist/docker/homeassistant/tts"
      "/persist/docker/homeassistant/home-assistant.log*"
      "/persist/docker/homeassistant/home-assistant_v2.db-wal"
      "/persist/docker/homeassistant/home-assistant_v2.db-shm"
      "/persist/docker/homeassistant-ottawa/backups"
      "/persist/docker/homeassistant-ottawa/.cache"
      "/persist/docker/homeassistant-ottawa/tts"
      "/persist/docker/homeassistant-ottawa/home-assistant.log*"
      "/persist/docker/homeassistant-ottawa/home-assistant_v2.db-wal"
      "/persist/docker/homeassistant-ottawa/home-assistant_v2.db-shm"
    ];
  };

  # ---------------------------------------------------------------------------
  # Docker Containers (Managed declaratively via Podroid host Docker socket)
  # Note: Host volume paths resolve in Podroid's Alpine namespace, where NixOS
  # /persist resides at /mnt/persist/nixos/persist.
  # ---------------------------------------------------------------------------
  virtualisation.oci-containers.containers = {
    homeassistant = {
      image = "ghcr.io/home-assistant/home-assistant:stable";
      autoStart = true;
      log-driver = "json-file";
      environment = {
        TZ = "America/Los_Angeles";
      };
      volumes = [
        "/mnt/persist/nixos/persist/docker/homeassistant:/config"
      ];
      extraOptions = [
        "--network=host"
        "--log-opt=max-size=5m"
        "--log-opt=max-file=2"
      ];
    };

    homeassistant-ottawa = {
      image = "ghcr.io/home-assistant/home-assistant:stable";
      autoStart = true;
      log-driver = "json-file";
      ports = [ "8124:8123" ];
      environment = {
        TZ = "America/Los_Angeles";
      };
      volumes = [
        "/mnt/persist/nixos/persist/docker/homeassistant-ottawa:/config"
      ];
      extraOptions = [
        "--log-opt=max-size=5m"
        "--log-opt=max-file=2"
      ];
    };
  };

  system.stateVersion = "24.05";
}
