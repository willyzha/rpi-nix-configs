{ config, lib, pkgs, ... }:

{
  imports = [
    ../../modules/common.nix
    ../../modules/sd-protection.nix
    ../../modules/hardware-rpi3.nix
    ../../modules/docker.nix
    ../../modules/adguard.nix
    ../../modules/swag.nix
    ../../modules/espresense-tracker.nix
    ../../modules/cloudflare-ddns.nix
    ../../modules/dozzle.nix
    ../../modules/mosquitto.nix
    ../../modules/health-endpoint.nix
    ../../modules/unraid-wol-proxy.nix
    ../../modules/iphone-backup-coordinator.nix
    ../../modules/mdns-relay.nix
    ../../modules/dlight-relay.nix
    ../../modules/adb-phone-manager.nix
    ../../modules/container-auto-update.nix
    ../../modules/peer-crashlog.nix
  ];

  networking = {
    hostName = "kir-pi-primary";
    firewall.checkReversePath = "loose"; # Required for Tailscale subnet router/exit node
    nameservers = [ "127.0.0.1" "192.168.1.9" "1.1.1.1" ];
  };

  # ---------------------------------------------------------------------------
  # Native NixOS Services (Substantially saves RAM on 1 GB Pi 3B)
  # ---------------------------------------------------------------------------

  # 1. Tailscale Subnet Router & Exit Node (~20MB RAM, no container overhead)
  services.tailscale = {
    enable = true;
    useRoutingFeatures = "both";
    extraUpFlags = [
      "--advertise-routes=192.168.1.0/24"
      "--advertise-exit-node"
      "--stateful-filtering=false"
      "--accept-dns=false"
    ];
  };

  # 2. Keepalived VRRP Master (~4MB RAM, monitors port 443 for SWAG)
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
      priority = 105;
      unicastSrcIp = "192.168.1.11";
      unicastPeers = [ "192.168.1.12" ];
      virtualIps = [
        { addr = "192.168.1.9/32"; }
      ];
      trackScripts = [ "check_swag" "check_mosquitto" ];
      # Auth config loaded from persistent untracked secret file if present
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

  # 4. Network UPS Tools (NUT) Server (~4MB RAM, CyberPower PR1500LCDRT2U)
  power.ups = {
    enable = true;
    mode = "netserver";
    upsmon.enable = false;
    ups."cyberpower" = {
      driver = "usbhid-ups";
      port = "auto";
      description = "CyberPower PR1500LCDRT2U";
      directives = [
        "vendorid = 0764"
        "productid = 0601"
        "pollonly"
        "pollinterval = 10"
      ];
    };
    upsd = {
      enable = true;
      listen = [
        { address = "0.0.0.0"; port = 3493; }
      ];
    };
    users.monuser = {
      passwordFile = "/persist/secrets/nut-monuser-password";
      upsmon = "primary";
    };
  };

  # 5. Cloudflare Dynamic DNS Updater (Primary Node)
  services.rpi-cloudflare-ddns.enable = true;

  # 6. Cluster Observability (Dozzle Hub)
  services.dozzle-cluster = {
    enable = true;
    role = "hub";
    port = 8088;
    remoteAgents = [
      "192.168.1.12:7007"
      "192.168.1.14:7007"
      "192.168.1.15:7007"
    ];
  };

  # 7. Automatic Unraid Wake-on-LAN Proxy, iPhone Backup Coordinator, HomeKit mDNS Relay & dLight Relay
  services.unraid-wol-proxy.enable = true;
  services.iphone-backup-coordinator.enable = true;
  services.mdns-relay = {
    enable = true;
    role = "lan";
    peerHost = "192.168.1.15";
    relayPort = 5354;
  };
  services.dlight-relay = {
    enable = true;
    targetHost = "192.168.20.215";
    listenPort = 3333;
    targetPort = 3333;
  };

  # ---------------------------------------------------------------------------
  # Remaining Docker Containers (Kept in Docker per configuration)
  # ---------------------------------------------------------------------------
  virtualisation.oci-containers = {
    backend = "docker";
    containers = {
      # UPS Wake-on-LAN client (connects to native NUT server on localhost:3493)
      upswake = {
        image = "thedarthmole/upswake:latest";
        autoStart = true;
        extraOptions = [
          "--network=host"
          "--read-only"
          "--memory=64m"
        ];
        volumes = [
          "/persist/docker/nut_server/upswake/upswake-config.yaml:/config.yaml:ro"
          "/persist/docker/nut_server/upswake/upswake-rules:/rules/:ro"
        ];
        cmd = [ "serve" ];
      };
    };
  };

  # ESPresense Simple Tracker
  services.espresense-tracker = {
    enable = true;
    mqttHost = "192.168.1.9";
    envFile = "/persist/secrets/espresense-tracker.env";
  };

  # USB ADB Server, Battery Telemetry & Wi-Fi Watchdog for attached Pixel/S26 Ultra
  services.adb-phone-manager.enable = true;

  # Bidirectional UDP crash-log capture with kir-pi-secondary (zero SD wear when healthy)
  services.peer-crashlog = {
    enable = true;
    peerHost = "192.168.1.12";
    peerName = "kir-pi-secondary";
  };

  # Weekly automated update for public-facing SWAG reverse proxy (runs after kir-pi-secondary succeeds)
  services.container-auto-update = {
    enable = true;
    onCalendar = "Sun *-*-* 04:30:00";
    preCheckUrls = [
      "http://192.168.1.12:9199/unit/docker-swag"
      "http://192.168.1.12:9199/tcp/443"
    ];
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
