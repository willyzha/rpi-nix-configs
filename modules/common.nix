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

  # Hardware Watchdog, Delayed Runtime Arming, Level 1 Auto-Rollback & Network Self-Heal
  # (bare-metal Raspberry Pi hosts only).
  # - Static RuntimeWatchdogSec="0" keeps the hardware watchdog disarmed during cold boot
  #   and Docker startup (avoids BCM2837 soft-reset hangs under heavy boot I/O).
  # - RebootWatchdogSec="3min" gives Docker services ample time to stop cleanly on reboot.
  # - rpi-watchdog-arm.timer arms RuntimeWatchdogSec=90s 5min after boot (only when no
  #   deploy or unconfirmed boot rollback is pending). Because bcm2835_wdt has max_timeout=0,
  #   Linux watchdog_core pets the 15s hardware timer in kernel space: true kernel freezes
  #   still reset in ~15s while userspace/SD I/O bursts get a 90s grace window.
  systemd.settings.Manager = lib.mkIf (!config.boot.isContainer) {
    RuntimeWatchdogSec = "0";
    RebootWatchdogSec = "3min";
    KExecWatchdogSec = "3min";
  };

  # Level 1 Rollback (Step 1): Early-boot flip-back.
  # Runs right after local-fs.target (before Docker/network/services).
  # If /boot/extlinux/.rollback-target exists and we are booting the unconfirmed
  # target system, immediately flip DEFAULT in extlinux.conf back to FALLBACK_LABEL
  # so any crash, kernel panic, or power-cycle automatically lands on the previous
  # generation. If we already booted into a different generation (rolled back),
  # clear the stale marker.
  systemd.services.rpi-boot-rollback-arm = lib.mkIf (!config.boot.isContainer) {
    description = "Arm Level 1 extlinux rollback fallback on unconfirmed boot";
    wantedBy = [ "basic.target" ];
    after = [ "local-fs.target" ];
    before = [ "basic.target" "network.target" ];
    unitConfig.DefaultDependencies = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "rpi-boot-rollback-arm" ''
        set -euo pipefail

        MARKER="/boot/extlinux/.rollback-target"
        EXTLINUX="/boot/extlinux/extlinux.conf"
        MOUNT="${pkgs.util-linux}/bin/mount"
        SYNC="${pkgs.coreutils}/bin/sync"
        GREP="${pkgs.gnugrep}/bin/grep"
        SED="${pkgs.gnused}/bin/sed"
        CUT="${pkgs.coreutils}/bin/cut"
        MV="${pkgs.coreutils}/bin/mv"
        RM="${pkgs.coreutils}/bin/rm"
        TOUCH="${pkgs.coreutils}/bin/touch"
        HEAD="${pkgs.coreutils}/bin/head"
        READLINK="${pkgs.coreutils}/bin/readlink"
        MKTEMP="${pkgs.coreutils}/bin/mktemp"
        CHMOD="${pkgs.coreutils}/bin/chmod"

        [ -f "$MARKER" ] || exit 0
        [ -f "$EXTLINUX" ] || exit 0

        FALLBACK_LABEL=$("$GREP" -E '^FALLBACK_LABEL=' "$MARKER" | "$HEAD" -n 1 | "$CUT" -d= -f2- || true)
        TARGET_SYSTEM=$("$GREP" -E '^TARGET_SYSTEM=' "$MARKER" | "$HEAD" -n 1 | "$CUT" -d= -f2- || true)
        CURRENT_SYSTEM=$("$READLINK" -f /run/current-system || true)

        restore_ro() {
          "$SYNC" || true
          "$MOUNT" -o remount,ro / 2>/dev/null || true
        }

        if [ -n "$TARGET_SYSTEM" ] && [ "$CURRENT_SYSTEM" = "$TARGET_SYSTEM" ]; then
          if [ -n "$FALLBACK_LABEL" ] && "$GREP" -q "^LABEL ''${FALLBACK_LABEL}$" "$EXTLINUX"; then
            trap restore_ro EXIT
            "$MOUNT" -o remount,rw /
            tmp=$("$MKTEMP" /boot/extlinux/.extlinux.conf.XXXXXX)
            "$SED" "s|^DEFAULT .*|DEFAULT ''${FALLBACK_LABEL}|" "$EXTLINUX" > "$tmp"
            "$CHMOD" 644 "$tmp"
            "$MV" "$tmp" "$EXTLINUX"
            "$SYNC"
            "$TOUCH" /run/boot-rollback-pending
            echo "rpi-boot-rollback-arm: unconfirmed boot ($CURRENT_SYSTEM); flipped DEFAULT to ''${FALLBACK_LABEL} awaiting rpi-boot-confirm"
          else
            echo "rpi-boot-rollback-arm: WARNING fallback label '$FALLBACK_LABEL' not found in $EXTLINUX; skipping flip" >&2
          fi
        else
          trap restore_ro EXIT
          "$MOUNT" -o remount,rw /
          "$RM" -f "$MARKER"
          "$SYNC"
          echo "rpi-boot-rollback-arm: booted non-target system ($CURRENT_SYSTEM != $TARGET_SYSTEM); rollback completed, cleared $MARKER"
        fi
      '';
    };
  };

  # Level 1 Rollback (Step 2): Delayed anti-lockout boot confirmation.
  # Fires 4min after boot. Verifies sshd, tailscaled, and eth0 gateway reachability
  # (3 attempts, 15s apart). On success commits DEFAULT back to TARGET_LABEL and clears
  # the marker; on failure triggers a clean reboot which lands on FALLBACK_LABEL.
  systemd.services.rpi-boot-confirm = lib.mkIf (!config.boot.isContainer) {
    description = "Verify boot reachability and commit or roll back extlinux DEFAULT";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "rpi-boot-confirm" ''
        set -euo pipefail

        MARKER="/boot/extlinux/.rollback-target"
        PENDING="/run/boot-rollback-pending"
        EXTLINUX="/boot/extlinux/extlinux.conf"
        MOUNT="${pkgs.util-linux}/bin/mount"
        SYNC="${pkgs.coreutils}/bin/sync"
        GREP="${pkgs.gnugrep}/bin/grep"
        SED="${pkgs.gnused}/bin/sed"
        CUT="${pkgs.coreutils}/bin/cut"
        MV="${pkgs.coreutils}/bin/mv"
        RM="${pkgs.coreutils}/bin/rm"
        HEAD="${pkgs.coreutils}/bin/head"
        SLEEP="${pkgs.coreutils}/bin/sleep"
        MKTEMP="${pkgs.coreutils}/bin/mktemp"
        CHMOD="${pkgs.coreutils}/bin/chmod"
        SYSTEMCTL="${pkgs.systemd}/bin/systemctl"
        IP="${pkgs.iproute2}/bin/ip"
        AWK="${pkgs.gawk}/bin/awk"
        PING="${pkgs.iputils}/bin/ping"

        [ -f "$PENDING" ] || exit 0
        [ -f "$MARKER" ] || exit 0
        [ -f "$EXTLINUX" ] || exit 0

        TARGET_LABEL=$("$GREP" -E '^TARGET_LABEL=' "$MARKER" | "$HEAD" -n 1 | "$CUT" -d= -f2- || true)
        [ -n "$TARGET_LABEL" ] || TARGET_LABEL="nixos-default"

        check_health() {
          local errs=()
          if ! "$SYSTEMCTL" is-active --quiet sshd.service; then
            errs+=("sshd.service inactive")
          fi
          if ! "$SYSTEMCTL" is-active --quiet tailscaled.service; then
            errs+=("tailscaled.service inactive")
          fi
          local gw
          gw=$("$IP" -4 route show default dev eth0 2>/dev/null | "$AWK" '{print $3; exit}' || true)
          if [ -z "$gw" ]; then
            errs+=("no default IPv4 route on eth0")
          elif ! "$PING" -c 2 -W 2 -I eth0 "$gw" >/dev/null 2>&1; then
            errs+=("gateway $gw unreachable on eth0")
          fi
          if [ ''${#errs[@]} -eq 0 ]; then
            return 0
          fi
          LAST_ERRORS="''${errs[*]}"
          return 1
        }

        LAST_ERRORS=""
        for attempt in 1 2 3; do
          if check_health; then
            restore_ro() {
              "$SYNC" || true
              "$MOUNT" -o remount,ro / 2>/dev/null || true
            }
            trap restore_ro EXIT
            "$MOUNT" -o remount,rw /
            tmp=$("$MKTEMP" /boot/extlinux/.extlinux.conf.XXXXXX)
            "$SED" "s|^DEFAULT .*|DEFAULT ''${TARGET_LABEL}|" "$EXTLINUX" > "$tmp"
            "$CHMOD" 644 "$tmp"
            "$MV" "$tmp" "$EXTLINUX"
            "$RM" -f "$MARKER"
            "$SYNC"
            "$RM" -f "$PENDING"
            echo "rpi-boot-confirm: health checks passed on attempt $attempt; committed DEFAULT ''${TARGET_LABEL}"
            exit 0
          fi
          echo "rpi-boot-confirm: attempt $attempt/3 failed: $LAST_ERRORS" >&2
          [ "$attempt" -lt 3 ] && "$SLEEP" 15
        done

        echo "rpi-boot-confirm: boot verification FAILED ($LAST_ERRORS); rebooting to previous generation" >&2
        exec "$SYSTEMCTL" reboot --no-block
      '';
    };
  };

  systemd.timers.rpi-boot-confirm = lib.mkIf (!config.boot.isContainer) {
    description = "Timer for delayed Level 1 boot confirmation";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "4min";
      AccuracySec = "5s";
      Persistent = false;
    };
  };

  # Delayed post-boot arming of the 90s runtime hardware watchdog via RAM-only /run drop-in.
  # Guarantees zero watchdog resets during cold boot, Docker startup, active deploys, or
  # unconfirmed boot rollbacks.
  systemd.services.rpi-watchdog-arm = lib.mkIf (!config.boot.isContainer) {
    description = "Arm 90s runtime hardware watchdog after boot settles";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "rpi-watchdog-arm" ''
        set -euo pipefail

        if [ -f /run/deploy-in-progress ]; then
          echo "rpi-watchdog-arm: /run/deploy-in-progress present; skipping arm"
          exit 0
        fi
        if [ -f /run/boot-rollback-pending ]; then
          echo "rpi-watchdog-arm: /run/boot-rollback-pending present; skipping arm"
          exit 0
        fi

        ${pkgs.coreutils}/bin/mkdir -p /run/systemd/system.conf.d
        printf '[Manager]\nRuntimeWatchdogSec=90s\n' > /run/systemd/system.conf.d/50-runtime-watchdog.conf
        ${pkgs.systemd}/bin/systemctl daemon-reload
        echo "rpi-watchdog-arm: armed RuntimeWatchdogSec=90s"
      '';
    };
  };

  systemd.timers.rpi-watchdog-arm = lib.mkIf (!config.boot.isContainer) {
    description = "Timer to arm runtime hardware watchdog 5min after boot";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      AccuracySec = "5s";
      Persistent = false;
    };
  };

  # Recover from Pi 3B LAN9514/smsc95xx Ethernet-only lockups where the kernel stays alive
  # (and keeps pinging /dev/watchdog0) while eth0 stops passing traffic.
  # Escalation: 90s (3 fails) -> bounce eth0 + restart dhcpcd; 180s (6 fails) -> reboot.
  systemd.services.network-watchdog = lib.mkIf (!config.boot.isContainer) {
    description = "Gateway Reachability & Ethernet Self-Heal Watchdog";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "network-watchdog" ''
        set -euo pipefail

        FAIL_FILE="/run/network-watchdog-fails"
        GW_FILE="/run/network-watchdog-gw"
        SOFT_RECOVER_AT=3
        REBOOT_AT=6

        gw=$(${pkgs.iproute2}/bin/ip -4 route show default dev eth0 2>/dev/null | ${pkgs.gawk}/bin/awk '{print $3; exit}' || true)
        if [[ -n "$gw" ]]; then
          echo "$gw" > "$GW_FILE"
        elif [[ -f "$GW_FILE" ]]; then
          gw=$(cat "$GW_FILE" 2>/dev/null || true)
        fi

        if [[ -n "$gw" ]] && ${pkgs.iputils}/bin/ping -c 2 -W 2 -I eth0 "$gw" >/dev/null 2>&1; then
          prev=$(cat "$FAIL_FILE" 2>/dev/null || echo 0)
          if [[ "$prev" =~ ^[0-9]+$ ]] && (( prev > 0 )); then
            echo "network-watchdog: gateway $gw reachable again after $prev failed check(s); counter reset"
          fi
          echo 0 > "$FAIL_FILE"
          exit 0
        fi

        fails=$(cat "$FAIL_FILE" 2>/dev/null || echo 0)
        [[ "$fails" =~ ^[0-9]+$ ]] || fails=0
        fails=$((fails + 1))
        echo "$fails" > "$FAIL_FILE"

        echo "network-watchdog: gateway ''${gw:-none} unreachable on eth0 (failure $fails/$REBOOT_AT)"

        if (( fails == SOFT_RECOVER_AT )); then
          echo "network-watchdog: attempting soft recovery (bounce eth0 + restart dhcpcd)"
          ${pkgs.iproute2}/bin/ip link set eth0 down 2>/dev/null || true
          sleep 2
          ${pkgs.iproute2}/bin/ip link set eth0 up 2>/dev/null || true
          ${pkgs.systemd}/bin/systemctl restart dhcpcd.service 2>/dev/null || true
        elif (( fails >= REBOOT_AT )); then
          echo "network-watchdog: eth0 unreachable for $fails consecutive checks; rebooting to recover"
          rm -f "$FAIL_FILE"
          exec ${pkgs.systemd}/bin/systemctl reboot --no-block
        fi
      '';
    };
  };

  systemd.timers.network-watchdog = lib.mkIf (!config.boot.isContainer) {
    description = "Periodic Gateway Reachability Watchdog Timer";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "30s";
      AccuracySec = "5s";
      Persistent = false;
    };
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
