{ uci }:

{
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
        Interface = "lan";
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
        listen_http = [ "192.168.1.1:80" ];
        listen_https = [ "192.168.1.1:443" ];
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
}
