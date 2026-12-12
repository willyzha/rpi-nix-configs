{ uci }:

[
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
      ra = "server";
      ra_default = 0;
      ra_slaac = 1;
      dns_service = 0;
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
  (uci.mkHost {
    name = "WILLY-PC";
    dns = 1;
    mac = "@MAC_WILLY_PC@";
    ip = "192.168.1.85";
  })
  (uci.mkHost {
    name = "rpi";
    ip = "192.168.1.11";
    mac = "@MAC_RPI@";
  })
  (uci.mkHost {
    name = "rpi2";
    mac = "@MAC_RPI2@";
    ip = "192.168.1.12";
  })
  (uci.mkHost {
    name = "ditto";
    dns = 1;
    mac = "@MAC_DITTO@";
    ip = "192.168.1.10";
  })
  (uci.mkHost {
    name = "mint-vm";
    dns = 1;
    mac = "@MAC_MINT_VM@";
    ip = "192.168.1.237";
  })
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
    type = "domain";
    options = {
      name = "unraid.lan";
      ip = "192.168.1.10";
    };
  }
  (uci.mkHost {
    name = "dlight";
    dns = 1;
    mac = "@MAC_DLIGHT@";
    ip = "192.168.20.215";
  })
  (uci.mkHost {
    name = "nintendo-switch";
    dns = 1;
    mac = "@MAC_NINTENDO_SWITCH@";
    ip = "192.168.1.142";
  })
  (uci.mkHost {
    name = "espresense-bedroom";
    ip = "192.168.20.178";
    mac = "@MAC_ESPRESENSE_BEDROOM@";
  })
  (uci.mkHost {
    name = "kazar-tv";
    ip = "192.168.1.117";
    mac = "@MAC_KAZAR_TV@";
  })
  (uci.mkHost {
    name = "meta-quest";
    mac = "@MAC_META_QUEST@";
    ip = "192.168.1.164";
  })
  (uci.mkHost {
    mac = "@MAC_ESPRESENSE_ENTRYWAY@";
    ip = "192.168.20.210";
    name = "espresense-entryway";
  })
  (uci.mkHost {
    name = "espresense-living-room";
    mac = "@MAC_ESPRESENSE_LIVING_ROOM@";
    ip = "192.168.20.135";
  })
  (uci.mkHost {
    name = "deebot";
    mac = "@MAC_DEEBOT@";
    ip = "192.168.20.220";
    leasetime = "12h";
  })
  (uci.mkHost {
    name = "wyze-cam";
    ip = "192.168.20.248";
    mac = [ "@MAC_WYZE_CAM@" ];
  })
  (uci.mkHost {
    name = "kasa-ep10";
    mac = "@MAC_KASA_EP10@";
    ip = "192.168.20.105";
  })
  (uci.mkHost {
    name = "kasa-hs105";
    mac = "@MAC_KASA_HS105@";
    ip = "192.168.20.175";
  })
  (uci.mkHost {
    name = "kasa-kp115";
    mac = "@MAC_KASA_KP115@";
    ip = "192.168.20.212";
  })
  (uci.mkHost {
    name = "kasa-hs100";
    mac = "@MAC_KASA_HS100@";
    ip = "192.168.20.218";
  })
  (uci.mkHost {
    name = "broadlink-rm4";
    mac = "@MAC_BROADLINK_RM4@";
    ip = "192.168.20.211";
  })
  (uci.mkHost {
    name = "desk-leds";
    mac = "@MAC_DESK_LEDS@";
    ip = "192.168.20.235";
  })
  (uci.mkHost {
    ip = "192.168.1.14";
    name = "s26-ultra";
    mac = [ "@MAC_S26_ULTRA@" ];
  })
  (uci.mkHost {
    name = "pixel-9-pro";
    ip = "192.168.1.15";
    mac = [ "@MAC_PIXEL_9_PRO@" ];
  })
]
