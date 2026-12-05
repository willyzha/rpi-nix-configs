{ pkgs }:

let
  uci = import ../lib/uci.nix { inherit (pkgs) lib; };
in
uci.mkOpenwrtConfig {
  pkgs = pkgs;
  hostName = "kir-router";
  targetIp = "192.168.1.1";

  # Declarative packages for Netgear WAX202 (OpenWrt 24.10.5)
  packages = [
    "sqm-scripts"
    "luci-app-sqm"
    "irqbalance"
    "owut"
    "luci-app-attendedsysupgrade"
  ];

  configs = {
    system = [
      {
        type = "system";
        options = {
          hostname = "kir-router";
          timezone = "PST8PDT,M3.2.0,M11.1.0";
          ttylogin = 0;
          log_size = 64;
          urandom_seed = 0;
          compat_version = "1.1";
          zonename = "America/Los_Angeles";
          log_proto = "udp";
          conloglevel = 8;
          cronloglevel = 5;
        };
      }
      {
        type = "timeserver";
        name = "ntp";
        lists = {
          server = [
            "0.openwrt.pool.ntp.org"
            "1.openwrt.pool.ntp.org"
            "2.openwrt.pool.ntp.org"
            "3.openwrt.pool.ntp.org"
          ];
        };
      }
      {
        type = "led";
        name = "led_internet";
        options = {
          name = "Internet";
          sysfs = "green:net";
          trigger = "netdev";
          mode = "link tx rx";
          dev = "wan";
        };
      }
      {
        type = "led";
        name = "led_lan1";
        options = {
          name = "LAN1";
          sysfs = "green:lan1";
          trigger = "netdev";
          mode = "link tx rx";
          dev = "lan1";
        };
      }
      {
        type = "led";
        name = "led_lan2";
        options = {
          name = "LAN2";
          sysfs = "green:lan2";
          trigger = "netdev";
          mode = "link tx rx";
          dev = "lan2";
        };
      }
      {
        type = "led";
        name = "led_lan3";
        options = {
          name = "LAN3";
          sysfs = "green:lan3";
          trigger = "netdev";
          mode = "link tx rx";
          dev = "lan3";
        };
      }
    ];

    network = [
      {
        type = "interface";
        name = "loopback";
        options = {
          device = "lo";
          proto = "static";
          ipaddr = "127.0.0.1";
          netmask = "255.0.0.0";
        };
      }
      {
        type = "globals";
        name = "globals";
        options = {
          packet_steering = 1;
          ula_prefix = "fda3:a6d1:35d6::/48";
        };
      }
      {
        type = "device";
        options = {
          name = "br-lan";
          type = "bridge";
          ipv6 = 0;
        };
        lists = {
          ports = [
            "lan1"
            "lan2"
            "lan3"
          ];
        };
      }
      {
        type = "device";
        options = {
          name = "lan1";
          macaddr = "@MAC_LAN@";
        };
      }
      {
        type = "device";
        options = {
          name = "lan2";
          macaddr = "@MAC_LAN@";
        };
      }
      {
        type = "device";
        options = {
          name = "lan3";
          macaddr = "@MAC_LAN@";
        };
      }
      {
        type = "interface";
        name = "lan";
        options = {
          device = "br-lan";
          proto = "static";
          ipaddr = "192.168.1.1";
          netmask = "255.255.255.0";
          ip6assign = 60;
          delegate = 0;
        };
      }
      {
        type = "device";
        options = {
          name = "wan";
          macaddr = "@MAC_WAN@";
        };
      }
      {
        type = "interface";
        name = "wan";
        options = {
          device = "wan";
          proto = "dhcp";
          peerdns = 0;
        };
        lists = {
          dns = [
            "192.168.1.9"
            "1.1.1.1"
          ];
        };
      }
      {
        type = "interface";
        name = "wan6";
        options = {
          device = "wan";
          proto = "dhcpv6";
          disabled = 1;
        };
      }
      {
        type = "device";
        options = {
          name = "br-iot";
          type = "bridge";
          bridge_empty = 1;
          ipv6 = 0;
        };
      }
      {
        type = "interface";
        name = "iot";
        options = {
          device = "br-iot";
          proto = "static";
          ipaddr = "192.168.20.1";
          netmask = "255.255.255.0";
          delegate = 0;
        };
      }
    ];

    wireless = [
      {
        type = "wifi-device";
        name = "radio0";
        options = {
          type = "mac80211";
          path = "1e140000.pcie/pci0000:00/0000:00:01.0/0000:02:00.0";
          country = "US";
          channel = 6;
          band = "2g";
          htmode = "HE20";
          cell_density = 0;
          legacy_rates = 0;
        };
      }
      {
        type = "wifi-iface";
        name = "default_radio0";
        options = {
          device = "radio0";
          network = "lan";
          mode = "ap";
          ssid = "Pikachu";
          encryption = "psk2";
          key = "@WIFI_KEY_RADIO0@";
          bss_transition = 1;
          ieee80211k = 1;
        };
      }
      {
        type = "wifi-iface";
        name = "iot_radio0";
        options = {
          device = "radio0";
          network = "iot";
          mode = "ap";
          ssid = "Pikachu-IoT";
          encryption = "psk2";
          key = "@WIFI_KEY_IOT@";
          isolate = 1;
        };
      }
      {
        type = "wifi-device";
        name = "radio1";
        options = {
          type = "mac80211";
          path = "1e140000.pcie/pci0000:00/0000:00:01.0/0000:02:00.0+1";
          country = "US";
          channel = 36;
          band = "5g";
          htmode = "HE80";
          cell_density = 0;
        };
      }
      {
        type = "wifi-iface";
        name = "default_radio1";
        options = {
          device = "radio1";
          network = "lan";
          mode = "ap";
          ssid = "Pikachu";
          encryption = "psk2";
          key = "@WIFI_KEY_RADIO1@";
          bss_transition = 1;
          ieee80211k = 1;
        };
      }
    ];

    dhcp = [
      {
        type = "dnsmasq";
        options = {
          domainneeded = 1;
          localise_queries = 1;
          rebind_protection = 1;
          rebind_localhost = 1;
          local = "/lan/";
          domain = "lan";
          expandhosts = 1;
          authoritative = 1;
          readethers = 1;
          leasefile = "/tmp/dhcp.leases";
          resolvfile = "/tmp/resolv.conf.d/resolv.conf.auto";
          localservice = 1;
          ednspacket_max = 1232;
        };
      }
      {
        type = "dhcp";
        name = "lan";
        options = {
          interface = "lan";
          start = 100;
          limit = 150;
          leasetime = "12h";
          dhcpv4 = "server";
          dhcpv6 = "disabled";
          ra = "disabled";
        };
        lists = {
          dhcp_option = [ "6,192.168.1.11,192.168.1.12" ];
        };
      }
      {
        type = "dhcp";
        name = "iot";
        options = {
          interface = "iot";
          start = 100;
          limit = 150;
          leasetime = "12h";
          dhcpv4 = "server";
          dhcpv6 = "disabled";
          ra = "disabled";
        };
        lists = {
          dhcp_option = [ "6,192.168.1.11,192.168.1.12" ];
        };
      }
      {
        type = "dhcp";
        name = "wan";
        options = {
          interface = "wan";
          ignore = 1;
        };
      }
      {
        type = "odhcpd";
        name = "odhcpd";
        options = {
          maindhcp = 0;
          leasefile = "/tmp/hosts/odhcpd";
          leasetrigger = "/usr/sbin/odhcpd-update";
          loglevel = 4;
          piofolder = "/tmp/odhcpd-piofolder";
        };
      }
      {
        type = "host";
        options = {
          name = "WILLY-PC";
          dns = 1;
          mac = "@MAC_WILLY_PC@";
          ip = "192.168.1.85";
        };
      }
      {
        type = "host";
        options = {
          name = "rpi";
          ip = "192.168.1.11";
          mac = "@MAC_RPI@";
        };
      }
      {
        type = "host";
        options = {
          name = "rpi2";
          mac = "@MAC_RPI2@";
          ip = "192.168.1.12";
        };
      }
      {
        type = "host";
        options = {
          name = "ditto";
          dns = 1;
          mac = "@MAC_DITTO@";
          ip = "192.168.1.10";
        };
      }
      {
        type = "domain";
        options = {
          name = "rpi.lan";
          ip = "192.168.1.11";
        };
      }
      {
        type = "domain";
        options = {
          name = "rpi2.lan";
          ip = "192.168.1.12";
        };
      }
      {
        type = "domain";
        options = {
          name = "ditto.lan";
          ip = "192.168.1.10";
        };
      }
      {
        type = "host";
        options = {
          name = "dlight";
          dns = 1;
          mac = "@MAC_DLIGHT@";
          ip = "192.168.20.215";
        };
      }
      {
        type = "host";
        options = {
          name = "nintendo-switch";
          dns = 1;
          mac = "@MAC_NINTENDO_SWITCH@";
          ip = "192.168.1.142";
        };
      }
      {
        type = "host";
        options = {
          name = "espresense-bedroom";
          ip = "192.168.20.178";
          mac = "@MAC_ESPRESENSE_BEDROOM@";
        };
      }
      {
        type = "host";
        options = {
          name = "kazar-tv";
          ip = "192.168.1.117";
          mac = "@MAC_KAZAR_TV@";
        };
      }
      {
        type = "host";
        options = {
          name = "meta-quest";
          mac = "@MAC_META_QUEST@";
          ip = "192.168.1.164";
        };
      }
      {
        type = "host";
        options = {
          mac = "@MAC_ESPRESENSE_ENTRYWAY@";
          ip = "192.168.20.210";
          name = "espresense-entryway";
        };
      }
      {
        type = "host";
        options = {
          name = "espresense-living-room";
          mac = "@MAC_ESPRESENSE_LIVING_ROOM@";
          ip = "192.168.20.135";
        };
      }
      {
        type = "host";
        options = {
          name = "deebot";
          mac = "@MAC_DEEBOT@";
          ip = "192.168.20.220";
          leasetime = "12h";
        };
      }
      {
        type = "host";
        options = {
          name = "wyze-cam";
          ip = "192.168.20.248";
        };
        lists = {
          mac = [ "@MAC_WYZE_CAM@" ];
        };
      }
      {
        type = "host";
        options = {
          name = "kasa-ep10";
          mac = "@MAC_KASA_EP10@";
          ip = "192.168.20.105";
        };
      }
      {
        type = "host";
        options = {
          name = "kasa-hs105";
          mac = "@MAC_KASA_HS105@";
          ip = "192.168.20.175";
        };
      }
      {
        type = "host";
        options = {
          name = "kasa-kp115";
          mac = "@MAC_KASA_KP115@";
          ip = "192.168.20.212";
        };
      }
      {
        type = "host";
        options = {
          name = "kasa-hs100";
          mac = "@MAC_KASA_HS100@";
          ip = "192.168.20.218";
        };
      }
      {
        type = "host";
        options = {
          name = "broadlink-rm4";
          mac = "@MAC_BROADLINK_RM4@";
          ip = "192.168.20.211";
        };
      }
      {
        type = "host";
        options = {
          name = "desk-leds";
          mac = "@MAC_DESK_LEDS@";
          ip = "192.168.20.235";
        };
      }
      {
        type = "host";
        options = {
          ip = "192.168.1.14";
          name = "s26-ultra";
        };
        lists = {
          mac = [ "@MAC_S26_ULTRA@" ];
        };
      }
      {
        type = "host";
        options = {
          name = "pixel-9-pro";
          ip = "192.168.1.15";
        };
        lists = {
          mac = [ "@MAC_PIXEL_9_PRO@" ];
        };
      }
    ];

    firewall = [
      {
        type = "defaults";
        options = {
          input = "ACCEPT";
          output = "ACCEPT";
          forward = "REJECT";
          synflood_protect = 1;
        };
      }
      {
        type = "zone";
        options = {
          name = "lan";
          input = "ACCEPT";
          output = "ACCEPT";
          forward = "ACCEPT";
        };
        lists = {
          network = [ "lan" ];
        };
      }
      {
        type = "zone";
        options = {
          name = "wan";
          input = "REJECT";
          output = "ACCEPT";
          forward = "REJECT";
          masq = 1;
          mtu_fix = 1;
        };
        lists = {
          network = [
            "wan"
            "wan6"
          ];
        };
      }
      {
        type = "zone";
        options = {
          name = "iot";
          input = "REJECT";
          output = "ACCEPT";
          forward = "REJECT";
        };
        lists = {
          network = [ "iot" ];
        };
      }
      {
        type = "forwarding";
        options = {
          src = "lan";
          dest = "wan";
        };
      }
      {
        type = "forwarding";
        options = {
          src = "lan";
          dest = "iot";
        };
      }
      {
        type = "forwarding";
        options = {
          src = "iot";
          dest = "wan";
        };
      }
      {
        type = "rule";
        options = {
          name = "Allow-DHCP-Renew";
          src = "wan";
          proto = "udp";
          dest_port = 68;
          target = "ACCEPT";
          family = "ipv4";
        };
      }
      {
        type = "rule";
        options = {
          name = "Allow-Ping";
          src = "wan";
          proto = "icmp";
          icmp_type = "echo-request";
          family = "ipv4";
          target = "ACCEPT";
        };
      }
      {
        type = "rule";
        options = {
          name = "Allow-IGMP";
          src = "wan";
          proto = "igmp";
          family = "ipv4";
          target = "ACCEPT";
        };
      }
      {
        type = "rule";
        options = {
          name = "Allow-DHCPv6";
          src = "wan";
          proto = "udp";
          dest_port = 546;
          family = "ipv6";
          target = "ACCEPT";
        };
      }
      {
        type = "rule";
        options = {
          name = "Allow-MLD";
          src = "wan";
          proto = "icmp";
          src_ip = "fe80::/10";
          family = "ipv6";
          target = "ACCEPT";
        };
        lists = {
          icmp_type = [
            "130/0"
            "131/0"
            "132/0"
            "143/0"
          ];
        };
      }
      {
        type = "rule";
        options = {
          name = "Allow-ICMPv6-Input";
          src = "wan";
          proto = "icmp";
          limit = "1000/sec";
          family = "ipv6";
          target = "ACCEPT";
        };
        lists = {
          icmp_type = [
            "echo-request"
            "echo-reply"
            "destination-unreachable"
            "packet-too-big"
            "time-exceeded"
            "bad-header"
            "unknown-header-type"
            "router-solicitation"
            "neighbour-solicitation"
            "router-advertisement"
            "neighbour-advertisement"
          ];
        };
      }
      {
        type = "rule";
        options = {
          name = "Allow-ICMPv6-Forward";
          src = "wan";
          dest = "*";
          proto = "icmp";
          limit = "1000/sec";
          family = "ipv6";
          target = "ACCEPT";
        };
        lists = {
          icmp_type = [
            "echo-request"
            "echo-reply"
            "destination-unreachable"
            "packet-too-big"
            "time-exceeded"
            "bad-header"
            "unknown-header-type"
          ];
        };
      }
      {
        type = "rule";
        options = {
          name = "Allow-IPSec-ESP";
          src = "wan";
          dest = "lan";
          proto = "esp";
          target = "ACCEPT";
          enabled = 0;
        };
      }
      {
        type = "rule";
        options = {
          name = "Allow-ISAKMP";
          src = "wan";
          dest = "lan";
          dest_port = 500;
          proto = "udp";
          target = "ACCEPT";
          enabled = 0;
        };
      }
      {
        type = "redirect";
        options = {
          dest = "lan";
          target = "DNAT";
          name = "nginx";
          src = "wan";
          proto = "tcp";
          src_dport = 443;
          dest_port = 443;
          dest_ip = "192.168.1.9";
        };
      }
      {
        type = "redirect";
        options = {
          dest = "lan";
          target = "DNAT";
          name = "nginx http";
          src = "wan";
          proto = "tcp";
          src_dport = 80;
          dest_port = 81;
          dest_ip = "192.168.1.9";
        };
      }
      {
        type = "redirect";
        options = {
          dest = "lan";
          target = "DNAT";
          name = "qBittorrent";
          src = "wan";
          src_dport = 51413;
          dest_ip = "192.168.1.10";
          dest_port = 51413;
          family = "ipv4";
        };
      }
      {
        type = "redirect";
        options = {
          dest = "lan";
          target = "DNAT";
          name = "xray";
          src = "wan";
          proto = "tcp";
          src_dport = 8443;
          dest_ip = "192.168.1.10";
          dest_port = 8443;
        };
      }
      {
        type = "redirect";
        options = {
          dest = "lan";
          target = "DNAT";
          name = "wireguard rpi2";
          src = "wan";
          proto = "udp";
          src_dport = 51821;
          dest_ip = "192.168.1.12";
          dest_port = 51821;
        };
      }
      {
        type = "redirect";
        options = {
          dest = "lan";
          target = "DNAT";
          name = "wireguard unraid";
          src = "wan";
          proto = "udp";
          src_dport = 51820;
          dest_ip = "192.168.1.10";
          dest_port = 51820;
        };
      }
      {
        type = "rule";
        options = {
          name = "Allow-IoT-DHCP";
          src = "iot";
          proto = "udp";
          dest_port = "67-68";
          target = "ACCEPT";
          family = "ipv4";
        };
      }
      {
        type = "rule";
        options = {
          name = "Allow-IoT-DNS-AdGuard";
          src = "iot";
          dest = "lan";
          proto = "tcp udp";
          dest_port = 53;
          target = "ACCEPT";
          family = "ipv4";
        };
        lists = {
          dest_ip = [
            "192.168.1.9"
            "192.168.1.11"
            "192.168.1.12"
          ];
        };
      }
      {
        type = "rule";
        options = {
          name = "Allow-IoT-MQTT";
          src = "iot";
          dest = "lan";
          proto = "tcp";
          dest_port = 1883;
          dest_ip = "192.168.1.9";
          target = "ACCEPT";
          family = "ipv4";
        };
      }
      {
        type = "redirect";
        options = {
          name = "Redirect-IoT-DNS";
          src = "iot";
          dest = "lan";
          proto = "tcp udp";
          src_dport = 53;
          src_dip = "!192.168.1.0/24";
          dest_ip = "192.168.1.9";
          dest_port = 53;
          target = "DNAT";
          family = "ipv4";
        };
      }
    ];

    sqm = [
      {
        type = "queue";
        name = "eth1";
        options = {
          enabled = 1;
          interface = "wan";
          download = 95000;
          upload = 95000;
          qdisc = "cake";
          script = "piece_of_cake.qos";
          linklayer = "ethernet";
          overhead = 22;
          qdisc_advanced = 1;
          squash_dscp = 1;
          squash_ingress = 1;
          ingress_ecn = "ECN";
          egress_ecn = "NOECN";
          iqdisc_opts = "nat dual-dsthost ingress";
          eqdisc_opts = "nat dual-srchost ack-filter";
          debug_logging = 0;
          verbosity = 5;
        };
      }
    ];

    irqbalance = [
      {
        type = "irqbalance";
        name = "irqbalance";
        options = {
          enabled = 1;
        };
      }
    ];

    dropbear = [
      {
        type = "dropbear";
        options = {
          Port = 22;
          PasswordAuth = "off";
          RootPasswordAuth = "off";
        };
      }
    ];

    uhttpd = [
      {
        type = "uhttpd";
        name = "main";
        options = {
          redirect_https = 1;
          home = "/www";
          rfc1918_filter = 1;
          max_requests = 3;
          max_connections = 100;
          cert = "/etc/uhttpd.crt";
          key = "/etc/uhttpd.key";
          cgi_prefix = "/cgi-bin";
          script_timeout = 60;
          network_timeout = 30;
          http_keepalive = 20;
          tcp_keepalive = 1;
          ubus_prefix = "/ubus";
        };
        lists = {
          listen_http = [
            "0.0.0.0:80"
            "[::]:80"
          ];
          listen_https = [
            "0.0.0.0:443"
            "[::]:443"
          ];
          lua_prefix = [ "/cgi-bin/luci=/usr/lib/lua/luci/sgi/uhttpd.lua" ];
        };
      }
      {
        type = "cert";
        name = "defaults";
        options = {
          days = 730;
          key_type = "ec";
          bits = 2048;
          ec_curve = "P-256";
          country = "ZZ";
          state = "Somewhere";
          location = "Unknown";
          commonname = "OpenWrt";
        };
      }
    ];
  };
}
