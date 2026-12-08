{ config, lib, pkgs, ... }:

{
  imports = [
    ../scripts
    ./mqtt-monitor.nix
    ./restic.nix
  ];
  # Time zone matching your existing setup (defaults to America/Los_Angeles, overrideable per host)
  time.timeZone = lib.mkDefault "America/Los_Angeles";

  # Localization
  i18n.defaultLocale = "en_US.UTF-8";

  # Hardware clock fallback: Pi 3 has no RTC. Use raw IP time servers so clock syncs immediately without DNS
  services.timesyncd = {
    enable = true;
    servers = [
      "216.239.35.0" # time.google.com IP fallback
      "216.239.35.4" # time.google.com IP fallback
      "1.1.1.1"      # Cloudflare NTP IP fallback
      "time.google.com"
      "pool.ntp.org"
    ];
  };

  # Enable zram compressed swap to prevent OOM on 1GB RAM Pi 3 (compressed RAM, zero SD wear)
  # Enable EarlyOOM to prevent RCU kernel stall during heavy memory pressure
  services.earlyoom = {
    enable = true;
    freeMemThreshold = 10; # kill when < 10% RAM
    freeSwapThreshold = 30; # kill when < 30% swap free (intervene before zram thrashing pegs CPU)
    extraArgs = [
      "--avoid" "^(sshd|tailscaled|keepalived|AdGuardHome|mosquitto)$" # Protect remote access & core cluster daemons
      "--prefer" "^(restic|docker)$" # Aggressively kill backup/docker if OOM
    ];
  };

  # Hardware Watchdog & Auto-Reboot on Kernel Panic
  # Note: Runtime watchdog pinging is relaxed on Pi 3B to prevent false-positive soft-resets
  # which hang the BCM2837 bootloader (PMIC/LAN9514 not power-cycled).
  systemd.settings.Manager = {
    RebootWatchdogSec = "30s";
    KExecWatchdogSec = "30s";
  };

  zramSwap = {
    enable = true;
    algorithm = "lz4"; # lz4 has near-zero CPU overhead on Cortex-A53 compared to zstd
    memoryPercent = 75; # Prevent zram compression buffer from exhausting real RAM
  };

  # Disable host logrotate on read-only root (Docker/Swag containers handle their own RAM logs)
  services.logrotate.enable = lib.mkDefault false;

  # Nix configuration
  nix = {
    settings = {
      experimental-features = [ "nix-command" "flakes" ];
      auto-optimise-store = false; # Avoid heavy disk writes on SD
      warn-dirty = false;
      trusted-users = [ "root" "@wheel" ];
    };
    gc = {
      automatic = false;
    };
  };

  # Expose configuration revision directly in /run/current-system/configuration-revision
  system.systemBuilderCommands = lib.optionalString (config.system.configurationRevision != null) ''
    echo -n "${config.system.configurationRevision}" > $out/configuration-revision
  '';


  # Networking
  networking = {
    usePredictableInterfaceNames = lib.mkDefault false; # Keep eth0 interface name for SMSC9514 USB-Ethernet
    useDHCP = lib.mkDefault false; # Avoid acquiring DHCP leases on virtual interfaces (vrrp.51, wg0, docker0)
    interfaces.eth0.useDHCP = lib.mkDefault true; # Auto-detect IP on physical eth0
    firewall.enable = false; # Disable internal firewall by default (handled by container/services)
    nameservers = lib.mkDefault [ "1.1.1.1" "9.9.9.9" ];
  };

  # Kernel sysctl tuning for SD I/O, zram, Keepalived VMAC, and panic recovery
  boot.kernel.sysctl = {
    # Prevent dirty page write spikes on slow SD cards from starving I/O
    "vm.dirty_background_bytes" = 16777216; # 16 MB: flush early in small increments
    "vm.dirty_bytes" = 33554432;            # 32 MB: throttle writes before dirty buffer grows too large

    # Zram paging tuning (single-page reads, prefer compressing cold anon pages before OOM)
    "vm.page-cluster" = 0;
    "vm.swappiness" = 100;

    # IP forwarding and routing marks for containers, WireGuard, and Tailscale
    "net.ipv4.ip_forward" = 1;
    "net.ipv6.conf.all.forwarding" = 1;
    "net.ipv4.conf.all.src_valid_mark" = 1;

    # Auto-reboot safely on kernel panics (e.g. RCU starvation or soft lockups) instead of freezing forever
    "kernel.panic" = 10;
    "kernel.panic_on_oops" = 1;
    "kernel.softlockup_panic" = 1;
    "kernel.hung_task_panic" = 1;
    "kernel.hung_task_timeout_secs" = 120;
    "vm.panic_on_oom" = 0; # Let earlyoom handle OOM natively, but panic if kernel OOM fails


    # Disable strict reverse path filtering so packets routed to VMAC (vrrp.51) aren't dropped
    "net.ipv4.conf.all.rp_filter" = 0;
    "net.ipv4.conf.default.rp_filter" = 0;
    "net.ipv4.conf.eth0.rp_filter" = 0;

    # Allow services (AdGuard, Docker, reverse proxy) to bind/listen seamlessly during failover
    "net.ipv4.ip_nonlocal_bind" = 1;

    # Ensure ARP queries for the VIP answer strictly with the Virtual MAC address
    "net.ipv4.conf.all.arp_ignore" = 1;
    "net.ipv4.conf.all.arp_announce" = 2;
  };

  # Zero-config local network discovery (e.g., ssh pi@pi-primary.local)
  services.avahi = {
    enable = true;
    nssmdns4 = true;
    settings = {
      server.allow-interfaces = [ "eth0" ]; # Only publish real physical ethernet IP, never virtual/vrrp interfaces
      publish = {
        "disable-publishing" = false;
        publish-addresses = true;
        publish-workstation = true;
      };
    };
  };

  # SSH configuration
  services.openssh = {
    enable = true;
    authorizedKeysFiles = lib.mkForce [
      "%h/.ssh/authorized_keys"
      "/etc/ssh/authorized_keys.d/%u"
      "/persist/etc/ssh/authorized_keys.d/%u"
      "/persist/secrets/authorized_keys"
    ];
    settings = {
      PermitRootLogin = "prohibit-password";
      PasswordAuthentication = true;
      UseDns = false;
    };
  };

  # Allow user passwords to be modified via passwd (survives reboots on ext4 root)
  users.mutableUsers = true;

  # Default user 'pi'
  users.users.pi = {
    isNormalUser = true;
    home = "/home/pi";
    extraGroups = [ "wheel" "docker" ];
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFz7zweHTuKuHEQv7xtzH8I3T1Ch+Mafg+S4a00hcniR willyzha@willy-dev"
      "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBIB5HGdWqajlfjbl3li977VIGOBd3ypnRmhjeLWNPa/5x1rd6VYQ+VNZjD5ysJlrHTr855DYviz8lr+X02c2DVtPpz8N9Z3DRM6KTMi8CqLF/WaEaFGgNJ6yyNv+tTlzCg== willyzha@mint-vm"
      "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQDL9q/0y4jysUhXe4FPcxT+R35yUP7U9/IBfIaqeCMQT2s5CmuEn7UviLKLwF+CjBektSuCNDkdCqOPs34GmC7VJ/TaIZKIJS3px0LlqAbEOqLN/Bz2Yjlk/Fsyyog9FT8mjWYMVFhiHagOSwkSphuYPlD18y58XAd6C87eKKJon+ttywpb6rymMrx6rwqWkHvNghGnF/HFnFBdfpt2bf17/aoOafMtfjSyMUroKyf41P9uRxs/pBmdD4deKXI9DuZYNjfoB/6VB27MfQRfon7EBwePdj6hMaBqIt4fGcSjQjSK3oIyyhpkH0HYib/xD5MTtBWCI5Lmq6zEZQbib2pZ2rToPyyO42dWCjBrhkKJ9eUr3LBsV2U35Po8HQvyZ/jiHBOgFazWm0Bl7I8M6kQRiIAoTaNdvoM+aaPqMSZ52uzf6UyVnt+uwpykjaY0aYFE/h7qRIkkvY7QoW3GZHrfdutjQsqP7idLtbCb0InTk+jThIT4MJu9IvtrrhQFthc= homeassistant-ottawa"
    ];
  };

  # Root SSH key (for remote nixos-rebuild deployments)
  users.users.root.openssh.authorizedKeys.keys = config.users.users.pi.openssh.authorizedKeys.keys;

  # Passwordless sudo for wheel group
  security.sudo = {
    wheelNeedsPassword = false;
  };

  # Common utility packages
  environment.systemPackages = with pkgs; [
    vim
    nano
    git
    curl
    wget
    htop
    iotop
    tmux
    rsync
    ncdu
    pciutils
    usbutils
    jq
    restic
    rclone
    wireguard-tools
    qrencode
    psmisc
    lsof
  ];

  # Allow unfree packages if needed
  nixpkgs.config.allowUnfree = true;
}
