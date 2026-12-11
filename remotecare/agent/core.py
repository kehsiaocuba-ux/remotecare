"""Agent connection loop and request dispatcher."""
from __future__ import annotations

import asyncio
import getpass
import logging
import platform
import random
import socket
import sys
from typing import Any, Awaitable, Callable, Dict, Optional

from .. import PROTOCOL_VERSION, __version__
from ..common import security
from ..common.protocol import FrameWriter, ProtocolError, read_frame
from . import consent
from .config import AgentConfig

log = logging.getLogger("agent")

Handler = Callable[["Session", dict, bytes], Awaitable[Any]]
IDLE_TIMEOUT = 60     # the console pings every 20 s; silence means a dead (half-open) connection


class Denied(Exception):
    pass


class Session:
    """State of one authenticated connection to the console."""

    def __init__(self, agent: "Agent", writer: FrameWriter, peer: str):
        self.agent = agent
        self.writer = writer
        self.peer = peer
        self.loop = asyncio.get_running_loop()
        self.resources: Dict[str, Any] = {}     # shells, screen sessions...
        self.closed = False
        self._tasks: set = set()
        self._granted: set = set()          # consent given during this connection
        self._consent_lock = asyncio.Lock()

    @property
    def policy(self):
        return self.agent.config.policy

    async def send_event(self, event: str, data: Optional[dict] = None, payload: bytes = b"") -> None:
        if self.closed:
            return
        await self.writer.send({"t": "evt", "event": event, "data": data or {}}, payload)

    def send_event_threadsafe(self, event: str, data: Optional[dict] = None, payload: bytes = b""):
        """For use from worker threads (shell readers etc.)."""
        if self.closed:
            return None
        return asyncio.run_coroutine_threadsafe(self.send_event(event, data, payload), self.loop)

    def spawn(self, coro) -> asyncio.Task:
        t = asyncio.ensure_future(coro)
        self._tasks.add(t)
        t.add_done_callback(self._tasks.discard)
        return t

    async def require(self, feature: str, operator: str = "administrator") -> None:
        """Check policy (+ interactive consent) for a feature, raise Denied otherwise."""
        pol = self.policy
        allowed = {
            "processes": pol.allow_processes, "files": pol.allow_files, "shell": pol.allow_shell,
            "view": pol.allow_view, "control": pol.allow_control,
        }.get(feature, False)
        if not allowed:
            raise Denied(f"'{feature}' is disabled by this computer's policy")
        if feature in pol.consent_for:
            # Files/processes/shell: ask once per connection.  Screen: every session.
            async with self._consent_lock:
                if feature in self._granted:
                    return
                await self._ask(feature, operator)
                if feature not in ("view", "control"):
                    self._granted.add(feature)
        if pol.notify_user and feature in ("view", "control", "shell"):
            consent.notify("RemoteCare", f"{operator} started a remote {feature} session.")

    async def _ask(self, feature: str, operator: str) -> None:
        pol = self.policy
        what = {"view": "VIEW your screen", "control": "VIEW AND CONTROL your screen",
                "shell": "open a command shell on", "files": "access the files of",
                "processes": "manage the processes of"}[feature]
        msg = f"{operator} is requesting to {what} this computer.\n\nDo you allow it?"
        answer = await asyncio.to_thread(consent.ask, "RemoteCare - remote support request",
                                         msg, pol.consent_timeout)
        if answer is None:
            answer = pol.consent_fallback == "allow"
        if not answer:
            raise Denied(f"the user at the remote computer denied '{feature}' access")

    async def cleanup(self) -> None:
        self.closed = True
        for res in list(self.resources.values()):
            try:
                r = res.close()
                if asyncio.iscoroutine(r):
                    await r
            except Exception:  # noqa: BLE001
                log.exception("cleanup failed")
        self.resources.clear()
        for t in list(self._tasks):
            t.cancel()


class Agent:
    def __init__(self, config: AgentConfig):
        self.config = config
        self.handlers: Dict[str, Handler] = {}
        self.notifications: Dict[str, Handler] = {}
        self.capabilities: set = set()
        self._stop = asyncio.Event()
        self.session: Optional[Session] = None
        from . import handlers  # noqa: WPS433 (registers everything)
        handlers.register_all(self)

    # ------------------------------------------------------------ registration
    def method(self, name: str, capability: Optional[str] = None):
        def deco(fn: Handler):
            self.handlers[name] = fn
            if capability:
                self.capabilities.add(capability)
            return fn
        return deco

    def notification(self, name: str):
        def deco(fn: Handler):
            self.notifications[name] = fn
            return fn
        return deco

    # ----------------------------------------------------------------- running
    def stop(self) -> None:
        self._stop.set()

    async def run_forever(self) -> None:
        delay = self.config.reconnect_min
        while not self._stop.is_set():
            try:
                connected = await self._connect_once()
                if connected:
                    delay = self.config.reconnect_min
            except (OSError, asyncio.IncompleteReadError, ProtocolError, ConnectionError) as e:
                log.warning("connection problem: %s", e)
            except PermissionError as e:
                log.error("%s", e)
            except Exception:  # noqa: BLE001
                log.exception("unexpected error")
            if self._stop.is_set():
                break
            wait = delay * (0.8 + random.random() * 0.4)
            log.info("reconnecting in %.1fs", wait)
            try:
                await asyncio.wait_for(self._stop.wait(), wait)
            except asyncio.TimeoutError:
                pass
            delay = min(delay * 2, self.config.reconnect_max)

    def info(self) -> dict:
        try:
            user = getpass.getuser()
        except Exception:  # noqa: BLE001
            user = ""
        return {
            "name": self.config.name or platform.node(),
            "group": self.config.group,
            "hostname": socket.gethostname(),
            "os": {"win32": "Windows", "darwin": "macOS"}.get(sys.platform, platform.system()),
            "os_version": platform.platform(terse=True) if sys.platform != "darwin" else f"macOS {platform.mac_ver()[0]}",
            "arch": platform.machine(),
            "user": user,
            "agent_version": __version__,
            "agent_platform": "python-desktop",
            "protocol": PROTOCOL_VERSION,
            "capabilities": sorted(self.capabilities),
            "policy": {
                "processes": self.config.policy.allow_processes,
                "files": self.config.policy.allow_files,
                "shell": self.config.policy.allow_shell,
                "view": self.config.policy.allow_view,
                "control": self.config.policy.allow_control,
                "consent_for": list(self.config.policy.consent_for),
            },
        }

    async def _connect_once(self) -> bool:
        host, port = self.config.host_port
        log.info("connecting to %s:%s", host, port)
        reader, raw_writer = await asyncio.wait_for(
            asyncio.open_connection(host, port, ssl=security.client_ssl_context(), server_hostname=host or None),
            timeout=20,
        )
        writer = FrameWriter(raw_writer)
        _enable_keepalive(raw_writer.get_extra_info("socket"))
        try:
            sslobj = raw_writer.get_extra_info("ssl_object")
            if not security.verify_pinned(sslobj, self.config.fingerprint):
                raise PermissionError("console certificate fingerprint does not match the pinned one - "
                                      "refusing to connect (possible man-in-the-middle or wrong console)")
            hdr, _ = await asyncio.wait_for(read_frame(reader), 20)
            if hdr.get("t") != "challenge":
                raise ProtocolError("expected challenge")
            nonce = hdr["nonce"]
            mac = security.auth_hmac(self.config.secret, nonce, self.config.agent_id)
            hello = {"t": "hello", "agent_id": self.config.agent_id, "hmac": mac, "info": self.info()}
            token = self.config.load_token()
            if token:
                hello["token_proof"] = security.auth_hmac(token, nonce, self.config.agent_id)
            await writer.send(hello)
            hdr, _ = await asyncio.wait_for(read_frame(reader), 20)
            if hdr.get("t") != "welcome":
                raise PermissionError(f"console rejected agent: {hdr.get('reason', hdr)}")
            if hdr.get("token"):
                self.config.save_token(hdr["token"])     # identity issued on first enrollment
            log.info("connected and authenticated")
            session = Session(self, writer, f"{host}:{port}")
            self.session = session
            try:
                await self._serve(session, reader)
            finally:
                self.session = None
                await session.cleanup()
            return True
        finally:
            await writer.close()

    async def _serve(self, session: Session, reader: asyncio.StreamReader) -> None:
        status_task = session.spawn(self._status_loop(session))
        stop_task = asyncio.ensure_future(self._stop.wait())
        try:
            while True:
                read_task = asyncio.ensure_future(read_frame(reader))
                done, _ = await asyncio.wait({read_task, stop_task}, timeout=IDLE_TIMEOUT,
                                             return_when=asyncio.FIRST_COMPLETED)
                if stop_task in done:
                    read_task.cancel()
                    return
                if not done:
                    read_task.cancel()
                    raise ConnectionError("no data from the console for %ds - reconnecting" % IDLE_TIMEOUT)
                hdr, payload = read_task.result()
                t = hdr.get("t")
                if t == "req":
                    session.spawn(self._handle_request(session, hdr, payload))
                elif t == "ntf":
                    fn = self.notifications.get(hdr.get("method", ""))
                    if fn:
                        try:
                            await fn(session, hdr.get("params") or {}, payload)
                        except Exception as e:  # noqa: BLE001
                            log.debug("notification %s failed: %s", hdr.get("method"), e)
                elif t == "ping":
                    await session.writer.send({"t": "pong"})
        finally:
            stop_task.cancel()
            status_task.cancel()

    async def _handle_request(self, session: Session, hdr: dict, payload: bytes) -> None:
        rid = hdr.get("id")
        method = hdr.get("method", "")
        fn = self.handlers.get(method)
        out_payload = b""
        try:
            if fn is None:
                raise ValueError(f"unknown method '{method}'")
            result = await fn(session, hdr.get("params") or {}, payload)
            if isinstance(result, tuple):
                result, out_payload = result
            resp = {"t": "res", "id": rid, "ok": True, "result": result}
        except Denied as e:
            resp = {"t": "res", "id": rid, "ok": False, "error": str(e), "code": "denied"}
        except Exception as e:  # noqa: BLE001
            log.debug("request %s failed", method, exc_info=True)
            resp = {"t": "res", "id": rid, "ok": False, "error": f"{type(e).__name__}: {e}"}
        try:
            await session.writer.send(resp, out_payload)
        except Exception:  # noqa: BLE001
            pass

    async def _status_loop(self, session: Session) -> None:
        from .handlers.system import quick_status
        while True:
            try:
                await session.send_event("status", await asyncio.to_thread(quick_status))
            except Exception:  # noqa: BLE001
                return
            await asyncio.sleep(5)



def _enable_keepalive(sock) -> None:
    """TCP keepalive as a second line of defence against half-open connections."""
    import socket as _s
    if sock is None:
        return
    try:
        sock.setsockopt(_s.SOL_SOCKET, _s.SO_KEEPALIVE, 1)
        for opt, val in (("TCP_KEEPIDLE", 30), ("TCP_KEEPINTVL", 10), ("TCP_KEEPCNT", 3)):
            if hasattr(_s, opt):
                sock.setsockopt(_s.IPPROTO_TCP, getattr(_s, opt), val)
    except OSError:
        pass
