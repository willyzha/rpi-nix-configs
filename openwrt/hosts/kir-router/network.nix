{ uci }:

{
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
        packet_steering = 2;
        steering_flows = 128;
        ula_prefix = "fda3:a6d1:35d6::/48";
      };
    }
    {
      type = "device";
      options = {
        name = "br-lan";
        type = "bridge";
        ipv6 = 1;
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
        qdisc_really_really_advanced = 1;
        squash_dscp = 1;
        squash_ingress = 1;
        ingress_ecn = "ECN";
        egress_ecn = "ECN";
        iqdisc_opts = "nat dual-dsthost ingress mpu 64";
        eqdisc_opts = "nat dual-srchost mpu 64";
        debug_logging = 0;
        verbosity = 5;
      };
    }
  ];
}
