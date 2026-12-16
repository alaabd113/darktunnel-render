#!/usr/bin/env python3
"""HTTP front door for the Xray VLESS + WebSocket inbound on Render.

Render routes one port (PORT) and asks a health-check path for a 200. A bare
WebSocket server can do neither, so this process sits in front of Xray:

    GET  /health            -> 200 "ok"            (Render health check)
    GET  /                  -> 200 "ok"            (nothing here to see)
    anything else           -> 404
    Upgrade: websocket on WS_PATH -> raw TCP pipe to 127.0.0.1:XRAY_PORT

Everything that is not a WebSocket upgrade on the exact path is answered here
and never reaches Xray. Xray still terminates the WebSocket handshake itself,
so the pipe is a plain byte forwarder: no HTTP parsing on the tunneled side, no
rewriting of headers, no TLS (Render terminates TLS at its edge).

It also supervises the Xray child process when GATEWAY_SUPERVISE=1: it waits
for the inbound to accept connections before reporting healthy, and exits if
Xray dies so Render restarts the service.
"""

from __future__ import annotations

import asyncio
import logging
import os
import signal
import sys

LISTEN_HOST = os.environ.get("GATEWAY_LISTEN", "0.0.0.0")
PORT = int(os.environ.get("PORT", "10000") or 10000)
WS_PATH = os.environ.get("WS_PATH", "/ws") or "/ws"
BACKEND_HOST = os.environ.get("XRAY_HOST", "127.0.0.1")
BACKEND_PORT = int(os.environ.get("XRAY_PORT", "18011") or 18011)
XRAY_BIN = os.environ.get("XRAY_BIN", "/usr/local/bin/xray")
XRAY_CONFIG = os.environ.get("XRAY_CONFIG", "/tmp/xray-config.json")
READY_TIMEOUT = float(os.environ.get("XRAY_READY_TIMEOUT", "30"))
SUPERVISE = os.environ.get("GATEWAY_SUPERVISE", "1").strip().lower() not in (
    "0",
    "no",
    "off",
    "false",
)

HEAD_LIMIT = 16 * 1024
HEAD_TIMEOUT = 15.0
CONNECT_TIMEOUT = 10.0

READY = asyncio.Event()
logging.basicConfig(
    level=os.environ.get("GATEWAY_LOG_LEVEL", "INFO").upper(),
    format="%(asctime)s gateway: %(levelname)s %(message)s",
    stream=sys.stdout,
)
log = logging.getLogger("gateway")


# --------------------------------------------------------------------------- #
# HTTP helpers
# --------------------------------------------------------------------------- #
REASONS = {200: "OK", 400: "Bad Request", 404: "Not Found", 502: "Bad Gateway", 503: "Service Unavailable"}


async def respond(writer, status, body=b"", content_type="text/plain; charset=utf-8", head_only=False):
    reason = REASONS.get(status, "OK")
    head = (
        f"HTTP/1.1 {status} {reason}\r\n"
        f"Content-Type: {content_type}\r\n"
        f"Content-Length: {len(body)}\r\n"
        "Cache-Control: no-store\r\n"
        "Connection: close\r\n\r\n"
    ).encode("ascii")
    try:
        writer.write(head if head_only else head + body)
        await writer.drain()
    except (ConnectionError, OSError):
        pass
    finally:
        try:
            writer.close()
        except Exception:  # noqa: BLE001 - closing never matters here
            pass


async def read_head(reader):
    """Return (head_bytes, leftover_bytes) up to and including the blank line."""
    buf = b""
    while b"\r\n\r\n" not in buf:
        if len(buf) > HEAD_LIMIT:
            raise ValueError("request head too large")
        chunk = await asyncio.wait_for(reader.read(2048), HEAD_TIMEOUT)
        if not chunk:
            break
        buf += chunk
    cut = buf.find(b"\r\n\r\n")
    if cut < 0:
        return buf, b""
    return buf[: cut + 4], buf[cut + 4 :]


def parse_head(head):
    text = head.decode("latin-1")
    lines = text.split("\r\n")
    request_line = lines[0] if lines else ""
    parts = request_line.split()
    method = parts[0].upper() if parts else ""
    target = parts[1] if len(parts) > 1 else "/"
    headers = {}
    for line in lines[1:]:
        if ":" in line:
            name, value = line.split(":", 1)
            headers[name.strip().lower()] = value.strip()
    return method, target.split("?", 1)[0], headers


# --------------------------------------------------------------------------- #
# Tunnel
# --------------------------------------------------------------------------- #
async def pump(src, dst):
    try:
        while True:
            data = await src.read(65536)
            if not data:
                break
            dst.write(data)
            await dst.drain()
    except (ConnectionError, OSError, asyncio.CancelledError):
        pass
    finally:
        try:
            dst.write_eof()
        except (OSError, RuntimeError):
            pass


async def tunnel(peer, head, leftover, client_reader, client_writer):
    try:
        backend_reader, backend_writer = await asyncio.wait_for(
            asyncio.open_connection(BACKEND_HOST, BACKEND_PORT), CONNECT_TIMEOUT
        )
    except (OSError, asyncio.TimeoutError) as exc:
        log.warning("backend %s:%s unreachable for %s: %s", BACKEND_HOST, BACKEND_PORT, peer, exc)
        await respond(client_writer, 502, b"backend unavailable\n")
        return

    backend_writer.write(head + leftover)
    try:
        await backend_writer.drain()
    except (ConnectionError, OSError):
        backend_writer.close()
        client_writer.close()
        return

    log.debug("tunnel open %s", peer)
    try:
        await asyncio.gather(
            pump(client_reader, backend_writer),
            pump(backend_reader, client_writer),
        )
    finally:
        for writer in (backend_writer, client_writer):
            try:
                writer.close()
            except Exception:  # noqa: BLE001
                pass
        log.debug("tunnel closed %s", peer)


# --------------------------------------------------------------------------- #
# Connection handler
# --------------------------------------------------------------------------- #
async def handle(reader, writer):
    peer = writer.get_extra_info("peername")
    peer = f"{peer[0]}:{peer[1]}" if peer else "?"
    try:
        head, leftover = await read_head(reader)
    except (asyncio.TimeoutError, ValueError, ConnectionError, OSError):
        writer.close()
        return

    if not head:
        writer.close()
        return

    try:
        method, path, headers = parse_head(head)
    except Exception:  # noqa: BLE001 - a malformed request is a 400, never a crash
        await respond(writer, 400, b"bad request\n")
        return

    is_upgrade = (
        headers.get("upgrade", "").lower() == "websocket"
        and "upgrade" in headers.get("connection", "").lower()
    )
    head_only = method == "HEAD"

    if is_upgrade:
        if path == WS_PATH:
            await tunnel(peer, head, leftover, reader, writer)
        else:
            await respond(writer, 404, b"not found\n", head_only=head_only)
        return

    if path == "/health" and method in ("GET", "HEAD"):
        if READY.is_set():
            await respond(writer, 200, b"ok\n", head_only=head_only)
        else:
            await respond(writer, 503, b"starting\n", head_only=head_only)
        return

    if path == "/" and method in ("GET", "HEAD"):
        await respond(writer, 200, b"ok\n", head_only=head_only)
        return

    await respond(writer, 404, b"not found\n", head_only=head_only)


# --------------------------------------------------------------------------- #
# Supervisor
# --------------------------------------------------------------------------- #
async def backend_ready(timeout: float, proc=None) -> bool:
    deadline = asyncio.get_running_loop().time() + timeout
    while True:
        try:
            _, w = await asyncio.open_connection(BACKEND_HOST, BACKEND_PORT)
            w.close()
            return True
        except OSError:
            if proc is not None and proc.returncode is not None:
                return False
            if asyncio.get_running_loop().time() >= deadline:
                return False
            await asyncio.sleep(0.25)


async def amain() -> int:
    loop = asyncio.get_running_loop()
    stop = asyncio.Event()

    def _stop(*_):
        log.info("shutdown signal received")
        stop.set()

    for sig in (signal.SIGTERM, signal.SIGINT):
        try:
            loop.add_signal_handler(sig, _stop)
        except (NotImplementedError, RuntimeError):
            pass

    server = await asyncio.start_server(handle, LISTEN_HOST, PORT, backlog=512)
    log.info(
        "front door on %s:%d | ws path %s -> %s:%d | %s",
        LISTEN_HOST,
        PORT,
        WS_PATH,
        BACKEND_HOST,
        BACKEND_PORT,
        "supervising xray" if SUPERVISE else "no child process",
    )

    proc = None
    try:
        if SUPERVISE:
            cmd = [XRAY_BIN, "run", "-c", XRAY_CONFIG]
            log.info("starting %s", " ".join(cmd))
            proc = await asyncio.create_subprocess_exec(*cmd, stdout=None, stderr=None)
            if not await backend_ready(READY_TIMEOUT, proc):
                log.error(
                    "xray did not accept connections on %s:%d within %.0fs",
                    BACKEND_HOST,
                    BACKEND_PORT,
                    READY_TIMEOUT,
                )
                return 1
        else:
            if not await backend_ready(1.0):
                log.warning("backend %s:%d not reachable yet; serving anyway", BACKEND_HOST, BACKEND_PORT)

        READY.set()

        if proc is None:
            await stop.wait()
            return 0

        watchdog = asyncio.create_task(proc.wait())
        stopper = asyncio.create_task(stop.wait())
        done, pending = await asyncio.wait({watchdog, stopper}, return_when=asyncio.FIRST_COMPLETED)
        for task in pending:
            task.cancel()
        if watchdog in done and not stop.is_set():
            code = watchdog.result()
            log.error("xray exited with code %s", code)
            return code or 1
        return 0
    finally:
        READY.clear()
        server.close()
        try:
            await asyncio.wait_for(server.wait_closed(), 5)
        except asyncio.TimeoutError:
            pass
        if proc is not None and proc.returncode is None:
            proc.terminate()
            try:
                await asyncio.wait_for(proc.wait(), 5)
            except asyncio.TimeoutError:
                proc.kill()
                await proc.wait()


def main() -> int:
    try:
        return asyncio.run(amain())
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    sys.exit(main())
