{ config, lib, pkgs, ... }:

{
  # ---------------------------------------------------------------------------
  # SD Card Wear Prevention: Read-Only Partitions & Volatile RAM
  # ---------------------------------------------------------------------------

  # 1. Mount root (/) as Read-Only from the SD card.
  #    All system execution is read-only. Zero SD card wear during operation.
  fileSystems."/" = {
    device = "/dev/disk/by-label/NIXOS_SD";
    fsType = "ext4";
    options = lib.mkForce [ "ro" "noatime" "x-initrd.mount" ];
  };

  # NixOS 26.11 systemd-initrd mounts /sysroot read-only from fstab before running prepare-root/activate.
  # Temporarily remount /sysroot rw during initrd-nixos-activation, then restore ro before switch-root.
  boot.initrd.systemd.services.initrd-nixos-activation = {
    preStart = "${config.boot.initrd.systemd.package.util-linux}/bin/mount -o remount,rw /sysroot";
    postStart = "${config.boot.initrd.systemd.package.util-linux}/bin/mount -o remount,ro /sysroot";
  };

  # 2. Mount /boot/firmware (RPi boot files) as read-only.
  fileSystems."/boot/firmware" = {
    device = "/dev/disk/by-label/FIRMWARE";
    fsType = "vfat";
    options = lib.mkForce [ "ro" "noatime" "nofail" "fmask=0137" "dmask=0027" ];
  };

  # 3a. Mount physical persistent SD card partition at /persist-raw (ext4).
  fileSystems."/persist-raw" = {
    device = "/dev/disk/by-label/PERSIST";
    fsType = "ext4";
    options = [ "noatime" "nofail" "x-systemd.device-timeout=30s" ];
    neededForBoot = false;
  };

  # 3b. Volatile overlay backing memory in RAM (tmpfs).
  #     Holds all modified/new files written to /persist in RAM to prevent SD card wear.
  fileSystems."/run/persist-overlay" = {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [ "nosuid" "nodev" "noatime" "mode=0755" "size=256M" ];
  };

  # 3c. Mount /persist as an OverlayFS combining physical /persist-raw (lower)
  #     with volatile tmpfs (upper/work).
  #     All runtime writes, container data writes, and accidental writes are absorbed into RAM.
  #     Use 'rpi-persist-save' to explicitly commit configuration and secret updates to SD card.
  fileSystems."/persist" = {
    device = "overlay";
    fsType = "overlay";
    options = [
      "lowerdir=/persist-raw"
      "upperdir=/run/persist-overlay/upper"
      "workdir=/run/persist-overlay/work"
      "nofail"
      "x-systemd.requires=init-persist-overlay.service"
      "x-systemd.after=init-persist-overlay.service"
    ];
    depends = [
      "/persist-raw"
      "/run/persist-overlay"
    ];
  };

  # Service to prepare overlay upper and work directories before /persist is mounted
  systemd.services.init-persist-overlay = {
    description = "Prepare upper and work directories for /persist overlay";
    wantedBy = [ "local-fs.target" ];
    before = [ "persist.mount" "local-fs.target" ];
    after = [ "run-persist\\x2doverlay.mount" "persist\\x2draw.mount" ];
    requires = [ "run-persist\\x2doverlay.mount" "persist\\x2draw.mount" ];
    unitConfig = {
      DefaultDependencies = false;
    };
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.coreutils}/bin/mkdir -p /run/persist-overlay/upper /run/persist-overlay/work";
    };
  };

  # Watch for SWAG Let's Encrypt certificate renewals and auto-persist to SD card
  systemd.paths.rpi-persist-save-certs = {
    description = "Watch for SWAG Let's Encrypt certificate renewals";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathModified = "/persist/docker/swag/config/etc/letsencrypt";
      Unit = "rpi-persist-save-certs.service";
    };
  };

  systemd.timers.rpi-persist-save-certs = {
    description = "Periodic persistence check for Let's Encrypt certificates";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
    };
  };

  systemd.services.rpi-persist-save-certs = {
    description = "Auto-persist renewed SWAG SSL certificates to SD card";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.writeShellScript "save-certs" ''
        if [ -d /persist/docker/swag/config/etc/letsencrypt ] && command -v rpi-persist-save >/dev/null 2>&1; then
          rpi-persist-save certs || true
        fi
      ''}";
    };
  };

  # Ensure mount points exist and root is writable during activation
  system.activationScripts.ensurePersistMountPoints = lib.stringAfter [ ] ''
    ${pkgs.util-linux}/bin/mount -o remount,rw / || true
    mkdir -p /persist /persist-raw /run/persist-overlay /var/lib/AdGuardHome /var/lib/tailscale /root/.cache /var/db/dhcpcd /var/lib/dhcpcd /var/lib/lastlog /var/lib/mosquitto /var/lib/cloudflare-dyndns
    if [ ! -L /etc/resolv.conf ] && [ -z "$container" ]; then
      rm -f /etc/resolv.conf 2>/dev/null || true
      ln -sf /run/resolvconf/resolv.conf /etc/resolv.conf 2>/dev/null || true
    fi
  '';

  # 4. Volatile system logging: logs are kept in RAM only (max 32MB)
  #    Preventing constant background writes from journald.
  services.journald.settings.Journal = {
    Storage = "volatile";
    RuntimeMaxUse = "32M";
  };

  # 5. Put /tmp and /var/cache on tmpfs in RAM
  boot.tmp.useTmpfs = true;
  boot.tmp.tmpfsSize = "256M";

  # Volatile cache in RAM: prevents wear and allows services with CacheDirectory= to start on read-only root
  fileSystems."/var/cache" = {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [ "nosuid" "nodev" "noatime" "mode=0755" "size=64M" ];
  };

  # Volatile /var/tmp in RAM: allows PrivateTmp= services and systemd-tmpfiles-clean on read-only root
  fileSystems."/var/tmp" = {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [ "nosuid" "nodev" "noatime" "mode=1777" "size=64M" ];
  };

  # Volatile root user cache in RAM: allows root tools (restic, curl, git) to write cache on read-only root
  fileSystems."/root/.cache" = {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [ "nosuid" "nodev" "noatime" "mode=0700" "size=64M" ];
  };

  # Volatile daemon socket in RAM: allows nix-daemon.socket to listen even when root is read-only
  fileSystems."/nix/var/nix/daemon-socket" = {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [ "nosuid" "nodev" "noatime" "mode=0755" "size=1M" ];
  };

  # Volatile NUT state in RAM: allows upsd and upsdrv to write sockets and PID files on read-only root
  fileSystems."/var/lib/nut" = {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [ "nosuid" "nodev" "noatime" "mode=0700" "size=2M" ];
  };

  # Volatile dhcpcd leases in RAM: prevents constant lease writes to SD card and eliminates read-only errors
  fileSystems."/var/db/dhcpcd" = {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [ "nosuid" "nodev" "noatime" "mode=0750" "size=4M" ];
  };

  # Volatile dhcpcd leases in RAM (NixOS 26.11+ StateDirectory=/var/lib/dhcpcd)
  fileSystems."/var/lib/dhcpcd" = {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [ "nosuid" "nodev" "noatime" "mode=0755" "size=4M" ];
  };

  # Volatile lastlog2 state in RAM (prevents lastlog2-import / pam_lastlog2 RO root failures)
  fileSystems."/var/lib/lastlog" = {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [ "nosuid" "nodev" "noatime" "mode=0755" "size=1M" ];
  };

  # Disable legacy /var/log/lastlog -> lastlog2 migration on read-only root
  # (ExecStartPost `mv /var/log/lastlog /var/log/lastlog.migrated` fails on RO /)
  systemd.services.lastlog2-import.enable = lib.mkForce false;

  # Volatile AdGuard Home state in RAM: completely ephemeral, zero SD wear, 100% declarative
  fileSystems."/var/lib/AdGuardHome" = lib.mkIf (config.services ? adguardhome && config.services.adguardhome.enable) {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [ "nosuid" "nodev" "noatime" "mode=0755" "size=64M" ];
  };

  # Persistent Tailscale state: bind-mounted from /persist so auth and IP keys survive reboots
  fileSystems."/var/lib/tailscale" = lib.mkIf (config.services ? tailscale && config.services.tailscale.enable) {
    device = "/persist/var/lib/tailscale";
    fsType = "none";
    options = [ "bind" "nofail" "x-systemd.device-timeout=30s" "x-systemd.requires=persist.mount" "x-systemd.after=persist.mount" ];
    noCheck = true;
    depends = [ "/persist" ];
  };

  # 6. Persist SSH host keys so SSH client fingerprints don't change on reboot
  services.openssh.hostKeys = [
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

  # 8. Ensure critical persistence directories exist on boot
  systemd.tmpfiles.rules = [
    "d /persist/etc/ssh 0755 root root -"
    "d /persist/etc/ssh/authorized_keys.d 0755 root root -"
    "d /persist/secrets 0700 root root -"
    "d /persist/secrets/wireguard 0700 root root -"
    "d /persist/var/lib/docker 0710 root root -"
    "d /persist-raw/var/lib/docker 0710 root root -"
    "d /persist/var/lib/tailscale 0700 root root -"
    "d /persist/docker 0755 root root -"
    "d /run/resolvconf 0755 root root -"
    "f /run/resolvconf/resolv.conf 0644 root root -"
  ];

  # 9. Automatic first-boot initialization for /persist
  #    Detects unallocated space on the SD card, creates partition 3, formats it,
  #    and initializes directories and SSH host keys BEFORE local-fs.target.
  systemd.services.init-persist = {
    description = "Auto-initialize PERSIST partition on first boot";
    unitConfig = {
      DefaultDependencies = false;
      ConditionPathExists = "!/dev/disk/by-label/PERSIST";
    };
    after = [ "systemd-udev-settle.service" ];
    before = [ "local-fs.target" ];
    wantedBy = [ "local-fs.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "init-persist" ''
        set -euo pipefail

        # Determine root partition and parent disk
        ROOT_PART=$(${pkgs.util-linux}/bin/findmnt -n -o SOURCE / 2>/dev/null || true)
        if [ -z "$ROOT_PART" ]; then
          ROOT_PART="/dev/mmcblk0p2"
        fi
        DEV=$(${pkgs.util-linux}/bin/lsblk -npo PKNAME "$ROOT_PART" 2>/dev/null || true)
        if [ -z "$DEV" ]; then
          DEV="/dev/mmcblk0"
        fi

        echo "==> Root partition is $ROOT_PART on device $DEV"

        if [ -b "$DEV" ] && ! ${pkgs.util-linux}/bin/blkid -L PERSIST >/dev/null 2>&1; then
          echo "==> Auto-initializing SD card layout (12GB system, remaining PERSIST)..."

          # 1. Expand Partition 2 (root system) to 12GB
          printf "Yes\n" | ${pkgs.parted}/bin/parted ---pretend-input-tty "$DEV" resizepart 2 12GB || true
          ${pkgs.parted}/bin/partprobe "$DEV" || ${pkgs.util-linux}/bin/partx -u "$DEV" || true
          ${pkgs.util-linux}/bin/mount -o remount,rw / || true
          ${pkgs.e2fsprogs}/bin/resize2fs "$ROOT_PART" || true

          # 2. Create Partition 3 (PERSIST) with remaining SD card space
          ${pkgs.parted}/bin/parted -s "$DEV" mkpart primary ext4 12GB 100% || true
          ${pkgs.parted}/bin/partprobe "$DEV" || ${pkgs.util-linux}/bin/partx -a "$DEV" || true
          sleep 2

          PART="''${DEV}p3"
          if [ ! -b "$PART" ]; then
            PART="''${DEV}3"
          fi

          if [ -b "$PART" ]; then
            echo "==> Formatting $PART as ext4 with label PERSIST..."
            ${pkgs.e2fsprogs}/bin/mkfs.ext4 -F -L PERSIST "$PART"
            ${pkgs.systemd}/bin/udevadm trigger --subsystem-match=block || true
            ${pkgs.systemd}/bin/udevadm settle || true
            sleep 1

            TMP_PERSIST="/mnt/init_persist"
            mkdir -p "$TMP_PERSIST"
            mount "$PART" "$TMP_PERSIST"

            mkdir -p \
              "$TMP_PERSIST/secrets" \
              "$TMP_PERSIST/secrets/wireguard" \
              "$TMP_PERSIST/etc/ssh" \
              "$TMP_PERSIST/var/lib/docker" \
              "$TMP_PERSIST/var/lib/tailscale" \
              "$TMP_PERSIST/docker"

            chmod 700 "$TMP_PERSIST/secrets" "$TMP_PERSIST/secrets/wireguard"

            # Pre-generate SSH host keys if missing
            if [ ! -f "$TMP_PERSIST/etc/ssh/ssh_host_ed25519_key" ]; then
              ${pkgs.openssh}/bin/ssh-keygen -t ed25519 -f "$TMP_PERSIST/etc/ssh/ssh_host_ed25519_key" -N "" -q
              ${pkgs.openssh}/bin/ssh-keygen -t rsa -b 4096 -f "$TMP_PERSIST/etc/ssh/ssh_host_rsa_key" -N "" -q
            fi

            # Pre-generate WireGuard keys if missing
            if [ ! -f "$TMP_PERSIST/secrets/wireguard/private.key" ]; then
              ${pkgs.wireguard-tools}/bin/wg genkey > "$TMP_PERSIST/secrets/wireguard/private.key"
              chmod 600 "$TMP_PERSIST/secrets/wireguard/private.key"
              ${pkgs.wireguard-tools}/bin/wg pubkey < "$TMP_PERSIST/secrets/wireguard/private.key" > "$TMP_PERSIST/secrets/wireguard/public.key"
            fi

            # Starter config stubs to avoid startup failures on optional secrets
            if [ ! -f "$TMP_PERSIST/secrets/keepalived-auth.conf" ]; then
              cat <<'EOF' > "$TMP_PERSIST/secrets/keepalived-auth.conf"
authentication {
  auth_type PASS
  auth_pass changeme
}
EOF
              chmod 600 "$TMP_PERSIST/secrets/keepalived-auth.conf"
            fi

            if [ ! -f "$TMP_PERSIST/secrets/nut-monuser-password" ]; then
              echo "changeme" > "$TMP_PERSIST/secrets/nut-monuser-password"
              chmod 600 "$TMP_PERSIST/secrets/nut-monuser-password"
            fi

            if [ ! -f "$TMP_PERSIST/secrets/restic-password" ]; then
              echo "changeme" > "$TMP_PERSIST/secrets/restic-password"
              chmod 600 "$TMP_PERSIST/secrets/restic-password"
            fi

            if [ ! -f "$TMP_PERSIST/secrets/mqtt.env" ]; then
              cat <<'EOF' > "$TMP_PERSIST/secrets/mqtt.env"
MQTT_HOST=192.168.1.X
MQTT_PORT=1883
MQTT_USER=
MQTT_PASS=
EOF
              chmod 600 "$TMP_PERSIST/secrets/mqtt.env"
            fi

            if [ ! -f "$TMP_PERSIST/secrets/espresense-tracker.env" ]; then
              cat <<'EOF' > "$TMP_PERSIST/secrets/espresense-tracker.env"
MQTT_HOST=192.168.1.9
MQTT_PORT=1883
MQTT_USER=
MQTT_PASSWORD=
DEVICES=
EOF
              chmod 600 "$TMP_PERSIST/secrets/espresense-tracker.env"
            fi

            if [ ! -f "$TMP_PERSIST/secrets/swag.env" ]; then
              cat <<'EOF' > "$TMP_PERSIST/secrets/swag.env"
URL=example.com
EMAIL=admin@example.com
EOF
              chmod 600 "$TMP_PERSIST/secrets/swag.env"
            fi

            if [ ! -f "$TMP_PERSIST/secrets/cloudflare.env" ]; then
              cat <<'EOF' > "$TMP_PERSIST/secrets/cloudflare.env"
CLOUDFLARE_API_TOKEN=changeme
EOF
              chmod 600 "$TMP_PERSIST/secrets/cloudflare.env"
            fi

            if [ ! -f "$TMP_PERSIST/secrets/cloudflare-api-token" ]; then
              echo "changeme" > "$TMP_PERSIST/secrets/cloudflare-api-token"
              chmod 600 "$TMP_PERSIST/secrets/cloudflare-api-token"
            fi

            if [ ! -f "$TMP_PERSIST/secrets/matter-hub.env" ]; then
              cat <<'EOF' > "$TMP_PERSIST/secrets/matter-hub.env"
HAMH_HOME_ASSISTANT_URL=http://homeassistant.local:8123
HAMH_HOME_ASSISTANT_ACCESS_TOKEN=
EOF
              chmod 600 "$TMP_PERSIST/secrets/matter-hub.env"
            fi

            if [ ! -f "$TMP_PERSIST/secrets/wyze-bridge.env" ]; then
              cat <<'EOF' > "$TMP_PERSIST/secrets/wyze-bridge.env"
WYZE_EMAIL=
WYZE_PASSWORD=
API_ID=
API_KEY=
EOF
              chmod 600 "$TMP_PERSIST/secrets/wyze-bridge.env"
            fi

            if [ ! -f "$TMP_PERSIST/secrets/wg0.conf" ]; then
              DUMMY_KEY=$(${pkgs.wireguard-tools}/bin/wg genkey)
              DUMMY_PUB=$(${pkgs.wireguard-tools}/bin/wg pubkey <<< "$DUMMY_KEY")
              cat <<EOF > "$TMP_PERSIST/secrets/wg0.conf"
[Interface]
PrivateKey = $DUMMY_KEY
Address = 10.13.13.2/24

[Peer]
PublicKey = $DUMMY_PUB
Endpoint = 127.0.0.1:51820
AllowedIPs = 10.13.13.1/32
EOF
              chmod 600 "$TMP_PERSIST/secrets/wg0.conf"
            fi

            # Container persistence directories and volume stubs
            mkdir -p \
              "$TMP_PERSIST/docker/swag/config" \
              "$TMP_PERSIST/docker/swag/logrotate/logrotate.d" \
              "$TMP_PERSIST/docker/nut_server/upswake/upswake-rules" \
              "$TMP_PERSIST/docker/ha-matter-hub" \
              "$TMP_PERSIST/docker/roomassistant/config" \
              "$TMP_PERSIST/home/pi"

            if [ ! -s "$TMP_PERSIST/docker/swag/logrotate/logrotate.conf" ]; then
              cat <<'EOF' > "$TMP_PERSIST/docker/swag/logrotate/logrotate.conf"
daily
rotate 3
maxsize 2M
compress
missingok
notifempty

include /etc/logrotate.d
EOF
              chmod 644 "$TMP_PERSIST/docker/swag/logrotate/logrotate.conf"
            fi
            if [ ! -s "$TMP_PERSIST/docker/swag/logrotate/logrotate.d/nginx" ]; then
              cat <<'EOF' > "$TMP_PERSIST/docker/swag/logrotate/logrotate.d/nginx"
/config/log/nginx/*.log {
    su abc abc
    daily
    rotate 3
    maxsize 2M
    missingok
    notifempty
    compress
    create 0644 abc abc
    sharedscripts
    postrotate
        [ -s /run/nginx.pid ] && kill -USR1 "$(cat /run/nginx.pid)" || true
    endscript
}
EOF
              chmod 644 "$TMP_PERSIST/docker/swag/logrotate/logrotate.d/nginx"
            fi
            if [ ! -s "$TMP_PERSIST/docker/swag/logrotate/logrotate.d/php-fpm" ]; then
              cat <<'EOF' > "$TMP_PERSIST/docker/swag/logrotate/logrotate.d/php-fpm"
/config/log/php/*.log {
    su abc abc
    daily
    rotate 2
    maxsize 1M
    missingok
    notifempty
    compress
    copytruncate
}
EOF
              chmod 644 "$TMP_PERSIST/docker/swag/logrotate/logrotate.d/php-fpm"
            fi
            if [ ! -s "$TMP_PERSIST/docker/swag/logrotate/logrotate.d/lerotate" ]; then
              cat <<'EOF' > "$TMP_PERSIST/docker/swag/logrotate/logrotate.d/lerotate"
/config/log/letsencrypt/*.log {
    su abc abc
    daily
    rotate 2
    maxsize 1M
    missingok
    notifempty
    compress
    copytruncate
}
EOF
              chmod 644 "$TMP_PERSIST/docker/swag/logrotate/logrotate.d/lerotate"
            fi
            if [ ! -s "$TMP_PERSIST/docker/swag/logrotate/logrotate.d/fail2ban" ]; then
              cat <<'EOF' > "$TMP_PERSIST/docker/swag/logrotate/logrotate.d/fail2ban"
# fail2ban disabled (DISABLE_F2B=true)
EOF
              chmod 644 "$TMP_PERSIST/docker/swag/logrotate/logrotate.d/fail2ban"
            fi

            if [ -d "$TMP_PERSIST/docker/nut_server/upswake/upswake-config.yaml" ]; then
              rm -rf "$TMP_PERSIST/docker/nut_server/upswake/upswake-config.yaml"
            fi
            if [ ! -f "$TMP_PERSIST/docker/nut_server/upswake/upswake-config.yaml" ]; then
              cat <<'EOF' > "$TMP_PERSIST/docker/nut_server/upswake/upswake-config.yaml"
# UPSWake starter config
server:
  host: "127.0.0.1"
  port: 3493
EOF
            fi

            if [ ! -f "$TMP_PERSIST/docker/roomassistant/config/local.yaml" ]; then
              cat <<'EOF' > "$TMP_PERSIST/docker/roomassistant/config/local.yaml"
# Room Assistant starter config
global:
  integrations:
    - homeAssistant
    - bluetoothLowEnergy

homeAssistant:
  mqttUrl: 'mqtt://127.0.0.1:1883'

bluetoothLowEnergy:
  hciDeviceId: 0
EOF
            fi

            umount "$TMP_PERSIST"
            rmdir "$TMP_PERSIST" || true
          fi
        fi

        # Pre-create mount point directories on root filesystem for bind mounts
        ${pkgs.util-linux}/bin/mount -o remount,rw / || true
        mkdir -p /persist /persist-raw /run/persist-overlay /var/lib/tailscale /var/lib/AdGuardHome /var/lib/docker /nix/var/nix/daemon-socket /var/lib/nut /root/.cache /var/db/dhcpcd /var/lib/dhcpcd /var/lib/lastlog /var/lib/mosquitto /var/lib/bluetooth /var/lib/cloudflare-dyndns
        if [ ! -L /etc/resolv.conf ] && [ -z "$container" ]; then
          rm -f /etc/resolv.conf 2>/dev/null || true
          ln -sf /run/resolvconf/resolv.conf /etc/resolv.conf 2>/dev/null || true
        fi
        ${pkgs.util-linux}/bin/mount -o remount,ro / || true

        ${pkgs.systemd}/bin/udevadm settle || true
      '';
    };
  };

}
