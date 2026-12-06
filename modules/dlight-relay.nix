{ config, lib, pkgs, ... }:

let
  cfg = config.services.dlight-relay;

  dlightRelay = pkgs.writers.writePython3 "dlight-relay" {
    flakeIgnore = [ "E501" ];
  } ''
    import asyncio
    import contextlib
    import json
    import logging
    import struct
    import time

    LISTEN_HOST = "${cfg.listenHost}"
    LISTEN_PORT = ${toString cfg.listenPort}
    TARGET_HOST = "${cfg.targetHost}"
    TARGET_PORT = ${toString cfg.targetPort}
    UPSTREAM_TIMEOUT = ${builtins.toJSON cfg.upstreamTimeout}
    IDLE_TIMEOUT = ${builtins.toJSON cfg.idleTimeout}
    MAX_CLIENT_BUFFER = 65536
    MAX_PAYLOAD_SIZE = 1048576

    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s [%(levelname)s] %(message)s",
    )
    LOG = logging.getLogger("dlight-relay")


    def extract_command(buf: bytearray) -> bytes | None:
        while buf and buf[0] in (9, 10, 13, 32):
            del buf[0]
        if not buf:
            return None
        try:
            text = bytes(buf).decode("utf-8")
        except UnicodeDecodeError as exc:
            # Wait only if an incomplete multi-byte UTF-8 sequence is at the tail.
            if exc.end == len(buf) and len(buf) - exc.start < 4:
                return None
            raise ValueError("Invalid UTF-8 from client") from exc

        try:
            _, end = json.JSONDecoder().raw_decode(text)
        except json.JSONDecodeError:
            return None

        raw = text[:end].encode("utf-8")
        del buf[: len(raw)]
        return raw


    class UpstreamRelay:
        def __init__(self) -> None:
            self._lock = asyncio.Lock()
            self._reader: asyncio.StreamReader | None = None
            self._writer: asyncio.StreamWriter | None = None
            self._last_used = 0.0

        async def close_locked(self) -> None:
            writer = self._writer
            self._reader = None
            self._writer = None
            if writer is not None:
                writer.close()
                with contextlib.suppress(Exception):
                    await writer.wait_closed()

        async def _ensure_connected_locked(self) -> tuple[asyncio.StreamReader, asyncio.StreamWriter, bool]:
            if self._writer is not None and not self._writer.is_closing() and self._reader is not None:
                return self._reader, self._writer, False
            await self.close_locked()
            reader, writer = await asyncio.wait_for(
                asyncio.open_connection(TARGET_HOST, TARGET_PORT),
                timeout=UPSTREAM_TIMEOUT,
            )
            self._reader = reader
            self._writer = writer
            LOG.info("Connected upstream to %s:%d", TARGET_HOST, TARGET_PORT)
            return reader, writer, True

        async def _exchange_once(self, cmd_bytes: bytes, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> bytes:
            writer.write(cmd_bytes)
            await asyncio.wait_for(writer.drain(), timeout=UPSTREAM_TIMEOUT)
            header = await asyncio.wait_for(reader.readexactly(4), timeout=UPSTREAM_TIMEOUT)
            (payload_len,) = struct.unpack(">I", header)
            if payload_len > MAX_PAYLOAD_SIZE:
                raise ValueError(f"Upstream payload too large: {payload_len}")
            if payload_len == 0:
                return header
            payload = await asyncio.wait_for(reader.readexactly(payload_len), timeout=UPSTREAM_TIMEOUT)
            return header + payload

        async def forward(self, cmd_bytes: bytes) -> bytes:
            async with self._lock:
                for attempt in range(2):
                    reader, writer, is_fresh = await self._ensure_connected_locked()
                    try:
                        frame = await self._exchange_once(cmd_bytes, reader, writer)
                        self._last_used = time.monotonic()
                        return frame
                    except (OSError, asyncio.IncompleteReadError, asyncio.TimeoutError) as exc:
                        await self.close_locked()
                        if attempt == 0 and not is_fresh:
                            continue
                        raise exc
                raise RuntimeError("Unreachable retry loop")

        async def idle_reaper(self) -> None:
            while True:
                await asyncio.sleep(5.0)
                if self._writer is None or IDLE_TIMEOUT <= 0:
                    continue
                if time.monotonic() - self._last_used < IDLE_TIMEOUT:
                    continue
                async with self._lock:
                    if self._writer is not None and time.monotonic() - self._last_used >= IDLE_TIMEOUT:
                        LOG.info("Closing idle upstream connection to %s:%d", TARGET_HOST, TARGET_PORT)
                        await self.close_locked()


    async def handle_client(
        relay: UpstreamRelay,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
    ) -> None:
        peer = writer.get_extra_info("peername")
        buf = bytearray()
        try:
            while True:
                chunk = await reader.read(4096)
                if not chunk:
                    break
                buf.extend(chunk)
                if len(buf) > MAX_CLIENT_BUFFER:
                    LOG.warning("Client %s exceeded max buffer; closing", peer)
                    break
                while True:
                    cmd_bytes = extract_command(buf)
                    if cmd_bytes is None:
                        break
                    try:
                        resp_frame = await relay.forward(cmd_bytes)
                    except Exception as exc:
                        LOG.warning("Upstream error for client %s: %s", peer, exc)
                        return
                    writer.write(resp_frame)
                    await writer.drain()
        except (OSError, ValueError, asyncio.IncompleteReadError):
            pass
        finally:
            writer.close()
            with contextlib.suppress(Exception):
                await writer.wait_closed()


    async def run_server() -> None:
        relay = UpstreamRelay()
        reaper = asyncio.create_task(relay.idle_reaper())
        server = await asyncio.start_server(
            lambda r, w: handle_client(relay, r, w),
            LISTEN_HOST,
            LISTEN_PORT,
            reuse_address=True,
        )
        LOG.info("Listening on %s:%d -> %s:%d", LISTEN_HOST, LISTEN_PORT, TARGET_HOST, TARGET_PORT)
        try:
            async with server:
                await server.serve_forever()
        finally:
            reaper.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await reaper


    if __name__ == "__main__":
        asyncio.run(run_server())
  '';
in
{
  options.services.dlight-relay = {
    enable = lib.mkEnableOption "Multi-client TCP relay for single-connection dLight devices";

    listenHost = lib.mkOption {
      type = lib.types.str;
      default = "0.0.0.0";
      description = "Address to bind the dLight TCP relay.";
    };

    listenPort = lib.mkOption {
      type = lib.types.port;
      default = 3333;
      description = "TCP port to listen on for downstream dLight clients.";
    };

    targetHost = lib.mkOption {
      type = lib.types.str;
      default = "192.168.20.215";
      description = "Target dLight lamp IP address.";
    };

    targetPort = lib.mkOption {
      type = lib.types.port;
      default = 3333;
      description = "Target dLight lamp TCP port.";
    };

    upstreamTimeout = lib.mkOption {
      type = lib.types.float;
      default = 8.0;
      description = "Seconds before timing out an upstream dLight connection or response.";
    };

    idleTimeout = lib.mkOption {
      type = lib.types.float;
      default = 45.0;
      description = "Seconds of inactivity before closing the upstream connection (0 keeps open).";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.dlight-relay = {
      description = "Multi-client dLight TCP relay (${cfg.targetHost}:${toString cfg.targetPort})";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = "${dlightRelay}";
        User = "nobody";
        Restart = "always";
        RestartSec = "3s";
        MemoryMax = "32M";
        NoNewPrivileges = true;
      };
    };
  };
}
