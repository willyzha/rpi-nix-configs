{ config, lib, pkgs, ... }:

let
  cfg = config.services.mdns-relay;

  mdnsRelay = pkgs.writers.writePython3 "mdns-relay" {
    flakeIgnore = [ "E501" ];
  } ''
    import hashlib
    import select
    import socket
    import struct
    import time

    ROLE = "${cfg.role}"
    PEER_HOST = "${cfg.peerHost}"
    RELAY_PORT = ${toString cfg.relayPort}
    MCAST_GROUP = "224.0.0.251"
    MCAST_PORT = 5353
    PING_PAYLOAD = b"MDNS_PING"
    CACHE_TTL = 2.0
    PEER_TTL = 60.0


    def open_mcast_socket() -> socket.socket:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        if hasattr(socket, "SO_REUSEPORT"):
            try:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
            except OSError:
                pass
        sock.bind(("0.0.0.0", MCAST_PORT))
        mreq = struct.pack("4s4s", socket.inet_aton(MCAST_GROUP), socket.inet_aton("0.0.0.0"))
        sock.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, mreq)
        sock.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_LOOP, 0)
        sock.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 255)
        sock.setblocking(False)
        return sock


    def open_ucast_socket() -> socket.socket:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
        bind_port = RELAY_PORT if ROLE == "lan" else 0
        sock.bind(("0.0.0.0", bind_port))
        sock.setblocking(False)
        return sock


    def main() -> None:
        mcast_sock = open_mcast_socket()
        ucast_sock = open_ucast_socket()
        peer_ip = socket.gethostbyname(PEER_HOST)
        active_peer: tuple[str, int] | None = (peer_ip, RELAY_PORT) if ROLE == "remote" else None
        peer_expiry = 0.0
        last_ping = 0.0
        seen: dict[bytes, float] = {}

        while True:
            now = time.monotonic()
            if ROLE == "remote" and now - last_ping >= 15.0:
                try:
                    ucast_sock.sendto(PING_PAYLOAD, (peer_ip, RELAY_PORT))
                except OSError:
                    pass
                last_ping = now

            readable, _, _ = select.select([mcast_sock, ucast_sock], [], [], 1.0)
            now = time.monotonic()
            expired = [k for k, exp in seen.items() if exp <= now]
            for k in expired:
                del seen[k]
            if len(seen) > 512:
                seen.clear()

            for sock in readable:
                try:
                    data, addr = sock.recvfrom(9000)
                except OSError:
                    continue
                if not data:
                    continue

                if sock is ucast_sock:
                    if addr[0] != peer_ip:
                        continue
                    if ROLE == "lan":
                        active_peer = addr
                        peer_expiry = now + PEER_TTL
                    if data == PING_PAYLOAD:
                        continue
                    digest = hashlib.sha256(data).digest()
                    seen[digest] = now + CACHE_TTL
                    try:
                        mcast_sock.sendto(data, (MCAST_GROUP, MCAST_PORT))
                    except OSError:
                        pass
                else:
                    digest = hashlib.sha256(data).digest()
                    if digest in seen:
                        continue
                    if ROLE == "remote":
                        try:
                            ucast_sock.sendto(data, (peer_ip, RELAY_PORT))
                        except OSError:
                            pass
                    elif active_peer is not None and now < peer_expiry:
                        try:
                            ucast_sock.sendto(data, active_peer)
                        except OSError:
                            pass


    if __name__ == "__main__":
        main()
  '';
in
{
  options.services.mdns-relay = {
    enable = lib.mkEnableOption "Bidirectional UDP mDNS relay for Podroid NAT";

    role = lib.mkOption {
      type = lib.types.enum [ "lan" "remote" ];
      default = "remote";
      description = "Role: 'lan' on the L2 Pi gateway, 'remote' inside the Podroid NAT VM.";
    };

    peerHost = lib.mkOption {
      type = lib.types.str;
      default = "192.168.1.11";
      description = "Peer IP address for unicast mDNS relay traffic.";
    };

    relayPort = lib.mkOption {
      type = lib.types.port;
      default = 5354;
      description = "UDP relay port on the LAN peer.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.mdns-relay = {
      description = "Bidirectional mDNS UDP relay (${cfg.role})";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = "${mdnsRelay}";
        User = "nobody";
        Restart = "always";
        RestartSec = "3s";
        MemoryMax = "32M";
        NoNewPrivileges = true;
      };
    };
  };
}
