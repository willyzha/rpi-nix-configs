{ uci }:

[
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
      key = "@WIFI_KEY_MAIN@";
      bss_transition = 1;
      ieee80211k = 1;
    };
  }
  {
    type = "wifi-iface";
    name = "private_radio0";
    options = {
      device = "radio0";
      network = "lan";
      mode = "ap";
      ssid = "Raichu-Private";
      encryption = "sae-mixed";
      ieee80211w = 1;
      key = "@WIFI_KEY_PRIVATE@";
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
      multicast_to_unicast = 1;
      dtim_period = 3;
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
      key = "@WIFI_KEY_MAIN@";
      bss_transition = 1;
      ieee80211k = 1;
    };
  }
  {
    type = "wifi-iface";
    name = "private_radio1";
    options = {
      device = "radio1";
      network = "lan";
      mode = "ap";
      ssid = "Raichu-Private";
      encryption = "sae-mixed";
      ieee80211w = 1;
      key = "@WIFI_KEY_PRIVATE@";
      bss_transition = 1;
      ieee80211k = 1;
    };
  }
]
