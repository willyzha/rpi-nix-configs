{ pkgs }:

let
  uci = import ../../lib/uci.nix { inherit (pkgs) lib; };
  system = import ./system.nix { inherit uci; };
  network = import ./network.nix { inherit uci; };
  wireless = import ./wireless.nix { inherit uci; };
  dhcp = import ./dhcp.nix { inherit uci; };
  firewall = import ./firewall.nix { inherit uci; };
in
uci.mkOpenwrtConfig {
  inherit pkgs;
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

  configs =
    system
    // network
    // {
      inherit wireless dhcp firewall;
    };
}
