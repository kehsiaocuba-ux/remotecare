"""Console network server (asyncio, no GUI dependencies).

Agents connect *to* the console (reverse connection), so client machines need
no open ports: only the console's port must be reachable.
"""
from __future__ import annotations

import asyncio
import itertools
import logging
import time
from pathlib import Path
from typing import Callable, Dict, List, Optional, Tuple

from .. import PROTOCOL_VERSION, __version__
from ..common import security
from ..common.protocol import FrameWriter, ProtocolError, RemoteError, read_frame
from .settings import ConsoleSettings, KnownAgents

log = logging.getLogger("console.server")

PING_INTERVAL = 20.0      # console -> agent heartbeat
IDLE_TIMEOUT = 60.0       # drop connections that have been silent for this long

# Requests that are worth writing into the audit log
_AUDITED = {"proc.kill", "proc.suspend", "proc.resume", "proc.priority", "proc.start", "fs.delete",
            "fs.rename", "fs.mkdir", "shell.open", "shell.close", "screen.start", "screen.stop",
            "screen.set_control", "clipboard.set"}


class AgentConnection:
    def __init__(self, server: "ConsoleServer", agent_id: str, info: dict, address: str,
                 reader: asyncio.StreamReader, writer: FrameWriter):
        self.server = server
        self.id = agent_id
        self.info = info
        self.address = address
        self.reader = reader
        self.writer = writer
        self.connected_at = time.time()
        self.status: dict = {}
        self.last_rx = time.monotonic()
        self._ids = itertools.count(1)
        self._pending: Dict[int, asyncio.Future] = {}
        self.closed = False

    @property
    def name(self) -> str:
        return self.info.get("name") or self.info.get("hostname") or self.id

    def has(self, capability: str) -> bool:
        return capability in self.info.get("capabilities", [])

    async def request(self, method: str, params: Optional[dict] = None, payload: bytes = b"",
                      timeout: float = 60.0) -> Tuple[dict, bytes]:
        if self.closed:
            raise ConnectionError("agent disconnected")
        params = dict(params or {})
        params.setdefault("operator", self.server.settings.operator)
        rid = next(self._ids)
        fut = asyncio.get_running_loop().create_future()
        self._pending[rid] = fut
        if method in _AUDITED or (method in ("fs.read", "fs.write") and int(params.get("offset", 0)) == 0):
            self.server.audit(self, method, {k: v for k, v in params.items() if k != "operator"})
        try:
            await self.writer.send({"t": "req", "id": rid, "method": method, "params": params}, payload)
            hdr, data = await asyncio.wait_for(fut, timeout)
        finally:
            self._pending.pop(rid, None)
        if not hdr.get("ok"):
            raise RemoteError(hdr.get("error", "unknown error"))
        return hdr.get("result") or {}, data

    async def notify(self, method: str, params: Optional[dict] = None, payload: bytes = b"") -> None:
        if self.closed:
            return
        await self.writer.send({"t": "ntf", "method": method, "params": params or {}}, payload)

    async def _read_loop(self) -> None:
        while True:
            hdr, payload = await read_frame(self.reader)
            self.last_rx = time.monotonic()
            t = hdr.get("t")
            if t == "res":
                fut = self._pending.get(hdr.get("id"))
                if fut and not fut.done():
                    fut.set_result((hdr, payload))
            elif t == "evt":
                ev, data = hdr.get("event", ""), hdr.get("data") or {}
                if ev == "status":
                    self.status = data
                self.server._emit_event(self, ev, data, payload)
            elif t == "pong":
                pass

    def _fail_pending(self) -> None:
        self.closed = True
        for fut in self._pending.values():
            if not fut.done():
                fut.set_exception(ConnectionError("agent disconnected"))
        self._pending.clear()

    async def close(self) -> None:
        self._fail_pending()
        await self.writer.close()


class ConsoleServer:
    def __init__(self, data_dir: Path, settings: Optional[ConsoleSettings] = None):
        self.data_dir = Path(data_dir)
        self.settings = settings or ConsoleSettings.load_or_create(self.data_dir)
        self.cert = self.data_dir / "console-cert.pem"
        self.key = self.data_dir / "console-key.pem"
        self.fingerprint = security.cert_fingerprint_from_pem(self.cert)
        self.known = KnownAgents(self.data_dir)
        self.agents: Dict[str, AgentConnection] = {}
        self._server: Optional[asyncio.base_events.Server] = None
        self._watchdog: Optional[asyncio.Task] = None
        self.on_connect: List[Callable[[AgentConnection], None]] = []
        self.on_disconnect: List[Callable[[AgentConnection], None]] = []
        self.on_event: List[Callable[[AgentConnection, str, dict, bytes], None]] = []
        self._audit_path = self.data_dir / "audit.log"

    # ------------------------------------------------------------------ audit
    def audit(self, conn: Optional[AgentConnection], action: str, details: Optional[dict] = None) -> None:
        line = "{} operator={} agent={} ({}) action={} {}\n".format(
            time.strftime("%Y-%m-%d %H:%M:%S"), self.settings.operator,
            conn.name if conn else "-", conn.id if conn else "-", action, details or "")
        try:
            with open(self._audit_path, "a", encoding="utf-8") as f:
                f.write(line)
        except OSError:
            log.warning("cannot write audit log")

    # --------------------------------------------------------------- lifecycle
    async def start(self) -> None:
        ctx = security.server_ssl_context(self.cert, self.key)
        self._server = await asyncio.start_server(self._handle, self.settings.bind, self.settings.port, ssl=ctx,
                                                  ssl_handshake_timeout=20)
        log.info("console listening on %s:%s (fingerprint %s)", self.settings.bind, self.port, self.fingerprint)
        if self._watchdog is None or self._watchdog.done():
            self._watchdog = asyncio.ensure_future(self._heartbeat())

    async def _heartbeat(self) -> None:
        """Ping agents and drop half-open connections (e.g. after a silent NAT/Wi-Fi drop)."""
        while True:
            await asyncio.sleep(PING_INTERVAL)
            now = time.monotonic()
            for conn in list(self.agents.values()):
                if now - conn.last_rx > IDLE_TIMEOUT:
                    log.info("agent %s timed out", conn.name)
                    await conn.close()
                    continue
                try:
                    await asyncio.wait_for(conn.writer.send({"t": "ping"}), 10)
                except Exception:  # noqa: BLE001
                    await conn.close()

    @property
    def port(self) -> int:
        if self._server and self._server.sockets:
            return self._server.sockets[0].getsockname()[1]
        return self.settings.port

    async def stop(self) -> None:
        if self._watchdog:
            self._watchdog.cancel()
            self._watchdog = None
        if self._server:
            self._server.close()
        for conn in list(self.agents.values()):
            await conn.close()
        if self._server:
            try:
                await asyncio.wait_for(self._server.wait_closed(), 3)
            except asyncio.TimeoutError:
                pass

    def _emit(self, listeners, *args) -> None:
        for cb in list(listeners):
            try:
                cb(*args)
            except Exception:  # noqa: BLE001
                log.exception("listener failed")

    def _emit_event(self, conn, event, data, payload) -> None:
        self._emit(self.on_event, conn, event, data, payload)

    async def _handle(self, reader: asyncio.StreamReader, raw_writer: asyncio.StreamWriter) -> None:
        peer = raw_writer.get_extra_info("peername")
        address = f"{peer[0]}:{peer[1]}" if peer else "?"
        writer = FrameWriter(raw_writer)
        conn: Optional[AgentConnection] = None
        try:
            nonce = security.new_nonce()
            await writer.send({"t": "challenge", "nonce": nonce, "server_version": __version__,
                               "protocol": PROTOCOL_VERSION})
            hdr, _ = await asyncio.wait_for(read_frame(reader), 20)
            agent_id = str(hdr.get("agent_id", ""))
            if hdr.get("t") != "hello" or not agent_id or len(agent_id) > 128:
                raise ProtocolError("bad hello")
            welcome: dict = {"t": "welcome"}
            token = self.known.token(agent_id)
            if token:
                # Enrolled machine: authenticates with its personal identity token.  This means a
                # leaked enrollment secret cannot impersonate it, and rotating the secret does not
                # lock out existing machines.
                if not security.check_hmac(token, nonce, agent_id, hdr.get("token_proof", "")):
                    log.warning("rejected agent %s from %s: identity token mismatch", agent_id, address)
                    self.audit(None, "identity-mismatch", {"agent_id": agent_id, "address": address})
                    await writer.send({"t": "error", "reason": "identity token mismatch - if this computer was "
                                       "reinstalled, remove it from the console list and re-enroll it"})
                    return
            else:
                # New machine: must know the current enrollment secret.
                if not security.check_hmac(self.settings.secret, nonce, agent_id, hdr.get("hmac", "")):
                    log.warning("rejected agent %s from %s: bad enrollment secret", agent_id, address)
                    await writer.send({"t": "error", "reason": "authentication failed (wrong enrollment code?)"})
                    return
                token = security.new_secret()
                welcome["token"] = token
            await writer.send(welcome)
            info = hdr.get("info") or {}
            old = self.agents.get(agent_id)
            if old:
                await old.close()
            conn = AgentConnection(self, agent_id, info, address, reader, writer)
            self.agents[agent_id] = conn
            self.known.update(agent_id, info, address, token)
            self.audit(conn, "connected", {"address": address})
            log.info("agent %s (%s) connected from %s", conn.name, agent_id, address)
            self._emit(self.on_connect, conn)
            await conn._read_loop()
        except (asyncio.IncompleteReadError, ConnectionError, asyncio.TimeoutError, ProtocolError, OSError) as e:
            log.debug("connection %s ended: %s", address, e)
        except Exception:  # noqa: BLE001
            log.exception("connection handler failed")
        finally:
            if conn is not None:
                conn._fail_pending()
                if self.agents.get(conn.id) is conn:
                    del self.agents[conn.id]
                    self.known.touch(conn.id)
                    self.audit(conn, "disconnected")
                    self._emit(self.on_disconnect, conn)
            await writer.close()
