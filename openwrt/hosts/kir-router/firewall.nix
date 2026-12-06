{ uci }:

[
  {
    type = "defaults";
    options = {
      input = "ACCEPT";
      output = "ACCEPT";
      forward = "REJECT";
      synflood_protect = 1;
      flow_offloading = 0;
      flow_offloading_hw = 0;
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
  (uci.mkRule {
    name = "Allow-DHCP-Renew";
    src = "wan";
    proto = "udp";
    dest_port = 68;
    target = "ACCEPT";
    family = "ipv4";
  })
  (uci.mkRule {
    name = "Allow-Ping";
    src = "wan";
    proto = "icmp";
    icmp_type = "echo-request";
    family = "ipv4";
    target = "ACCEPT";
  })
  (uci.mkRule {
    name = "Allow-IGMP";
    src = "wan";
    proto = "igmp";
    family = "ipv4";
    target = "ACCEPT";
  })
  (uci.mkRule {
    name = "Allow-DHCPv6";
    src = "wan";
    proto = "udp";
    dest_port = 546;
    family = "ipv6";
    target = "ACCEPT";
  })
  (uci.mkRule {
    name = "Allow-MLD";
    src = "wan";
    proto = "icmp";
    src_ip = "fe80::/10";
    family = "ipv6";
    target = "ACCEPT";
    lists = {
      icmp_type = [
        "130/0"
        "131/0"
        "132/0"
        "143/0"
      ];
    };
  })
  (uci.mkRule {
    name = "Allow-ICMPv6-Input";
    src = "wan";
    proto = "icmp";
    limit = "1000/sec";
    family = "ipv6";
    target = "ACCEPT";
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
  })
  (uci.mkRule {
    name = "Allow-ICMPv6-Forward";
    src = "wan";
    dest = "*";
    proto = "icmp";
    limit = "1000/sec";
    family = "ipv6";
    target = "ACCEPT";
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
  })
  (uci.mkRule {
    name = "Allow-IPSec-ESP";
    src = "wan";
    dest = "lan";
    proto = "esp";
    target = "ACCEPT";
    enabled = 0;
  })
  (uci.mkRule {
    name = "Allow-ISAKMP";
    src = "wan";
    dest = "lan";
    dest_port = 500;
    proto = "udp";
    target = "ACCEPT";
    enabled = 0;
  })
  (uci.mkRedirect {
    dest = "lan";
    target = "DNAT";
    name = "nginx";
    src = "wan";
    proto = "tcp";
    src_dport = 443;
    dest_port = 443;
    dest_ip = "192.168.1.9";
  })
  (uci.mkRedirect {
    dest = "lan";
    target = "DNAT";
    name = "qBittorrent";
    src = "wan";
    src_dport = 51413;
    dest_ip = "192.168.1.10";
    dest_port = 51413;
    family = "ipv4";
  })
  (uci.mkRedirect {
    dest = "lan";
    target = "DNAT";
    name = "wireguard rpi2";
    src = "wan";
    proto = "udp";
    src_dport = 51821;
    dest_ip = "192.168.1.12";
    dest_port = 51821;
  })
  (uci.mkRule {
    name = "Allow-IoT-DHCP";
    src = "iot";
    proto = "udp";
    dest_port = 67;
    target = "ACCEPT";
    family = "ipv4";
  })
  (uci.mkRule {
    name = "Allow-IoT-DNS-AdGuard";
    src = "iot";
    dest = "lan";
    proto = "tcp udp";
    dest_port = 53;
    target = "ACCEPT";
    family = "ipv4";
    lists = {
      dest_ip = [
        "192.168.1.9"
        "192.168.1.11"
        "192.168.1.12"
      ];
    };
  })
  (uci.mkRule {
    name = "Allow-IoT-MQTT";
    src = "iot";
    dest = "lan";
    proto = "tcp";
    dest_port = 1883;
    dest_ip = "192.168.1.9";
    target = "ACCEPT";
    family = "ipv4";
    lists = {
      # Only ESPresense nodes (bedroom, living-room, entryway) need LAN MQTT access.
      src_ip = [
        "192.168.20.135"
        "192.168.20.178"
        "192.168.20.210"
      ];
    };
  })
  (uci.mkRule {
    name = "Block-IoT-DoT";
    src = "iot";
    dest = "wan";
    dest_port = 853;
    target = "REJECT";
    lists = {
      proto = [
        "tcp"
        "udp"
      ];
    };
  })
  (uci.mkRedirect {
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
  })
]
