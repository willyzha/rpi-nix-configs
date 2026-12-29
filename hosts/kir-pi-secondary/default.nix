{ config, lib, pkgs, ... }:

{
  imports = [
    ../../modules/common.nix
    ../../modules/sd-protection.nix
    ../../modules/hardware-rpi3.nix
    ../../modules/docker.nix
    ../../modules/adguard.nix
    ../../modules/swag.nix
    ../../modules/cloudflare-ddns.nix
    ../../modules/dozzle.nix
    ../../modules/mosquitto.nix
    ../../modules/health-endpoint.nix
    ../../modules/unraid-wol-proxy.nix
    ../../modules/iphone-backup-coordinator.nix
    ../../modules/btproxy.nix
    ../../modules/container-auto-update.nix
    ../../modules/peer-crashlog.nix
  ];

  networking = {
    hostName = "kir-pi-secondary";
    firewall.checkReversePath = "loose"; # Required for Tailscale subnet router/exit node
    nameservers = [ "127.0.0.1" "192.168.1.9" "1.1.1.1" ];

    # In-Kernel WireGuard VPN server (0 MB daemon RAM, runs directly in Linux kernel)
    wireguard.interfaces.wg0 = {
      ips = [ "10.13.13.1/24" ];
      listenPort = 51821;
      # Load private key from persistent storage (untracked by git):
      # Generate with: wg genkey > /persist/secrets/wireguard/private.key
      privateKeyFile = "/persist/secrets/wireguard/private.key";
      peers = [
        # Static peers can be defined here, or generated dynamically via 'sudo rpi-wg-client'
      ];

      # Automatically restore all client peers saved in /persist/secrets/wireguard/peers on boot
      postSetup = ''
        if [ -d /persist/secrets/wireguard/peers ]; then
          for peer_file in /persist/secrets/wireguard/peers/*.conf; do
            if [ -f "$peer_file" ]; then
              ${pkgs.wireguard-tools}/bin/wg addconf wg0 "$peer_file" 2>/dev/null || true
            fi
          done
        fi
      '';
    };

    # NAT Masquerade so WireGuard clients can reach the LAN and Internet
    nat = {
      enable = true;
      externalInterface = "eth0";
      internalInterfaces = [ "wg0" ];
    };
  };

  # ---------------------------------------------------------------------------
  # Native NixOS Services
  # ---------------------------------------------------------------------------

  services.tailscale = {
    enable = true;
    useRoutingFeatures = "both"; # Allow exit node/subnet router functionality
    extraUpFlags = [
      "--advertise-routes=192.168.1.0/24"
      "--advertise-exit-node"
      "--stateful-filtering=false"
      "--accept-dns=false"
    ];
  };

  # 1. Keepalived VRRP Backup Node (~4MB RAM, monitors port 443 for SWAG)
  services.keepalived = {
    enable = true;
    extraGlobalDefs = ''
      enable_script_security
      vrrp_garp_master_repeat 5
      vrrp_garp_master_refresh 60
    '';
    vrrpScripts.check_swag = {
      script = "${pkgs.writeShellScript "check-swag" ''
        ${pkgs.iproute2}/bin/ss -Htl sport = :443 | ${pkgs.gnugrep}/bin/grep -q .
      ''}";
      interval = 2;
      timeout = 2;
      fall = 2;
      rise = 2;
      weight = -20;
      user = "root";
    };
    vrrpScripts.check_mosquitto = {
      script = "${pkgs.writeShellScript "check-mosquitto" ''
        ${pkgs.iproute2}/bin/ss -Htl sport = :1883 | ${pkgs.gnugrep}/bin/grep -q .
      ''}";
      interval = 2;
      timeout = 2;
      fall = 2;
      rise = 2;
      weight = -10;
      user = "root";
    };
    vrrpInstances.VI_1 = {
      interface = "eth0";
      state = "BACKUP";
      virtualRouterId = 51;
      priority = 100;
      unicastSrcIp = "192.168.1.12";
      unicastPeers = [ "192.168.1.11" ];
      virtualIps = [
        { addr = "192.168.1.9/32"; }
      ];
      trackScripts = [ "check_swag" "check_mosquitto" ];
      extraConfig = ''
        include /persist/secrets/keepalived-auth.conf
        nopreempt
        use_vmac
        vmac_xmit_base
      '';
    };
  };

  systemd.services.keepalived = {
    after = [ "persist.mount" ];
    wants = [ "persist.mount" ];
  };

  # 2. Cloudflare Dynamic DNS Updater (Secondary Node - Redundant HA)
  services.rpi-cloudflare-ddns.enable = true;

  # 3. Dozzle Log Agent (Streams container logs to kir-pi-primary Dozzle Hub)
  services.dozzle-cluster = {
    enable = true;
    role = "agent";
    port = 7007;
  };

  # 4. Automatic Unraid Wake-on-LAN Proxy & iPhone Backup Coordinator (HA standby)
  services.unraid-wol-proxy.enable = true;
  services.iphone-backup-coordinator.enable = true;

  # 5. ESPHome Bluetooth Proxy (USB TP-Link UB500 dongle -> Home Assistant)
  services.btproxy = {
    enable = true;
    name = "btproxy-kir-pi-secondary";
    friendlyName = "Kirkland Secondary BT Proxy";
    mdnsInterface = "eth0";
  };

  # 6. Bidirectional UDP crash-log capture with kir-pi-primary (zero SD wear when healthy)
  services.peer-crashlog = {
    enable = true;
    peerHost = "192.168.1.11";
    peerName = "kir-pi-primary";
  };

  # ---------------------------------------------------------------------------
  # Docker Containers
  # ---------------------------------------------------------------------------
  virtualisation.oci-containers = {
    backend = "docker";
    containers = {
      # Home Assistant Matter Hub (Matter bridge to Apple Home, Google Home, Alexa)
      # Allocated to secondary node to balance memory load with primary (NUT/UPS)
      matter-hub = {
        image = "ghcr.io/riddix/home-assistant-matter-hub:latest";
        autoStart = true;
        environmentFiles = [ "/persist/secrets/matter-hub.env" ];
        environment = {
          HAMH_LOG_LEVEL = "info";
          HAMH_HTTP_PORT = "8482";
          HAMH_HTTP_IP_WHITELIST = "192.168.1.0/24";
          HAMH_MDNS_NETWORK_INTERFACE = "eth0";
          NODE_OPTIONS = "--max-old-space-size=256";
        };
        volumes = [
          "/persist/docker/ha-matter-hub:/data"
        ];
        extraOptions = [
          "--network=host"
          "--memory=384m"
        ];
      };
    };
  };

  # Weekly automated update for public-facing SWAG reverse proxy (standby canary runs first)
  services.container-auto-update = {
    enable = true;
    onCalendar = "Sun *-*-* 04:00:00";
    containers = [
      {
        name = "swag";
        healthCheckUrl = "https://127.0.0.1:443";
        healthCheckRequire2xx = true;
        healthTimeout = 90;
      }
    ];
  };

  system.stateVersion = "24.05";
}
