# ===== PART 2 of 6: console core + main GUI windows =====
# RemoteCare - run from the remotecare folder (PowerShell 5.1 or 7+)
$ErrorActionPreference = "Stop"
function W([string]$Path, [string]$Text) {
    $full = Join-Path (Get-Location) $Path
    $dir = Split-Path $full -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    if ($Text.Length -gt 0) { $Text = $Text.Replace("`r`n", "`n") + "`n" }
    [System.IO.File]::WriteAllText($full, $Text, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "created $Path"
}

W 'remotecare\console\__init__.py' ''

W 'remotecare\console\__main__.py' @'
"""RemoteCare console (administrator GUI).

    python -m remotecare.console [--data-dir DIR] [--port N]
"""
from __future__ import annotations

import argparse
import logging
import sys
from pathlib import Path


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(prog="remotecare-console")
    ap.add_argument("--data-dir", type=Path, help="where certificates, settings and logs are stored")
    ap.add_argument("--port", type=int, help="override the listening port")
    ap.add_argument("-v", "--verbose", action="store_true")
    args, qt_args = ap.parse_known_args(argv)
    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO,
                        format="%(asctime)s %(levelname)s %(name)s: %(message)s")

    from PySide6.QtWidgets import QApplication

    from .bridge import Bridge
    from .settings import ConsoleSettings, default_data_dir
    from .ui.main_window import MainWindow

    app = QApplication([sys.argv[0]] + qt_args)
    app.setApplicationName("RemoteCare Console")
    app.setStyle("Fusion")
    data_dir = args.data_dir or default_data_dir()
    settings = ConsoleSettings.load_or_create(data_dir)
    if args.port:
        settings.port = args.port
    bridge = Bridge(data_dir)
    bridge.server.settings = settings
    win = MainWindow(bridge)
    win.show()
    bridge.start()
    rc = app.exec()
    bridge.stop()
    return rc


if __name__ == "__main__":
    sys.exit(main())
'@

W 'remotecare\console\settings.py' @'
"""Console persistent settings, certificate and known-agent store."""
from __future__ import annotations

import getpass
import json
import os
import sys
import time
from dataclasses import asdict, dataclass
from pathlib import Path

from ..common import security


def default_data_dir() -> Path:
    if sys.platform == "win32":
        return Path(os.environ.get("APPDATA", Path.home())) / "RemoteCare" / "console"
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Application Support" / "RemoteCare" / "console"
    return Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config")) / "remotecare-console"


@dataclass
class ConsoleSettings:
    bind: str = "0.0.0.0"
    port: int = 47900
    secret: str = ""
    operator: str = ""
    public_address: str = ""       # address agents should use (DNS name / public IP)
    default_fps: int = 15
    default_quality: int = 70

    @classmethod
    def load_or_create(cls, data_dir: Path) -> "ConsoleSettings":
        data_dir.mkdir(parents=True, exist_ok=True)
        p = data_dir / "console.json"
        if p.exists():
            d = json.loads(p.read_text(encoding="utf-8"))
            s = cls(**{k: v for k, v in d.items() if k in cls.__dataclass_fields__})
        else:
            s = cls()
        changed = False
        if not s.secret:
            s.secret = security.new_secret()
            changed = True
        if not s.operator:
            try:
                s.operator = getpass.getuser()
            except Exception:  # noqa: BLE001
                s.operator = "administrator"
            changed = True
        if changed or not p.exists():
            s.save(data_dir)
        cert, key = data_dir / "console-cert.pem", data_dir / "console-key.pem"
        if not cert.exists() or not key.exists():
            security.generate_self_signed(cert, key)
        return s

    def save(self, data_dir: Path) -> None:
        p = data_dir / "console.json"
        p.write_text(json.dumps(asdict(self), indent=2), encoding="utf-8")
        try:
            os.chmod(p, 0o600)
        except OSError:
            pass


class KnownAgents:
    """Remembers every agent ever seen, so offline machines stay listed."""

    def __init__(self, data_dir: Path):
        self.path = data_dir / "agents.json"
        try:
            self.data = json.loads(self.path.read_text(encoding="utf-8"))
        except Exception:  # noqa: BLE001
            self.data = {}

    def update(self, agent_id: str, info: dict, address: str, token: str = "") -> None:
        token = token or self.token(agent_id)
        self.data[agent_id] = {"info": info, "address": address, "last_seen": time.time(), "token": token}
        self.save()

    def token(self, agent_id: str) -> str:
        return self.data.get(agent_id, {}).get("token", "")

    def touch(self, agent_id: str) -> None:
        if agent_id in self.data:
            self.data[agent_id]["last_seen"] = time.time()
            self.save()

    def remove(self, agent_id: str) -> None:
        self.data.pop(agent_id, None)
        self.save()

    def save(self) -> None:
        tmp = self.path.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.data, indent=1), encoding="utf-8")
        try:
            os.chmod(tmp, 0o600)        # contains per-agent identity tokens
        except OSError:
            pass
        os.replace(tmp, self.path)
'@

W 'remotecare\console\server.py' @'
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
'@

W 'remotecare\console\transfers.py' @'
"""File transfer helpers (pipelined chunked download/upload, folders)."""
from __future__ import annotations

import asyncio
import os
from collections import deque
from pathlib import Path
from typing import Callable, Optional

from .server import AgentConnection

CHUNK = 1024 * 1024
WINDOW = 4

Progress = Optional[Callable[[int, int], None]]


class Cancelled(Exception):
    pass


def safe_local(base: Path, rel: str) -> Path:
    """Resolve an agent-supplied relative path, refusing anything that escapes base."""
    base = Path(base).resolve()
    target = (base / rel.replace("\\", "/")).resolve()
    if target != base and base not in target.parents:
        raise PermissionError(f"agent sent an unsafe path: {rel!r}")
    return target


def remote_join(base: str, rel: str, sep: str) -> str:
    rel = rel.replace("/", sep)
    return base + rel if base.endswith(sep) else base + sep + rel


async def download_file(conn: AgentConnection, remote: str, local: Path, progress: Progress = None,
                        cancel: Optional[asyncio.Event] = None) -> int:
    st, _ = await conn.request("fs.stat", {"path": remote})
    if st.get("dir"):
        raise IsADirectoryError(remote)
    size = int(st.get("size", 0))
    local = Path(local)
    local.parent.mkdir(parents=True, exist_ok=True)
    tmp = local.with_name(local.name + ".part")
    done = 0
    try:
        with open(tmp, "wb") as f:
            nxt = 0
            pending: deque = deque()
            while nxt < size or pending:
                while len(pending) < WINDOW and nxt < size:
                    pending.append((nxt, asyncio.ensure_future(
                        conn.request("fs.read", {"path": remote, "offset": nxt, "length": CHUNK}))))
                    nxt += CHUNK
                off, task = pending.popleft()
                if cancel is not None and cancel.is_set():
                    for _, t in pending:
                        t.cancel()
                    task.cancel()
                    raise Cancelled()
                _, data = await task
                f.seek(off)
                f.write(data)
                done += len(data)
                if progress:
                    progress(done, size)
        os.replace(tmp, local)
        if st.get("mtime"):
            os.utime(local, (st["mtime"], st["mtime"]))
    except BaseException:
        try:
            tmp.unlink()
        except OSError:
            pass
        raise
    return done


async def upload_file(conn: AgentConnection, local: Path, remote: str, progress: Progress = None,
                      cancel: Optional[asyncio.Event] = None) -> int:
    local = Path(local)
    size = local.stat().st_size
    mtime = local.stat().st_mtime
    with open(local, "rb") as f:
        data = f.read(CHUNK)
        await conn.request("fs.write", {"path": remote, "offset": 0, "truncate": True,
                                        "mtime": mtime if len(data) >= size else None}, data)
        done = len(data)
        if progress:
            progress(done, size)
        pending: deque = deque()
        off = done
        while off < size or pending:
            while len(pending) < WINDOW and off < size:
                chunk = f.read(CHUNK)
                last = off + len(chunk) >= size
                pending.append((len(chunk), asyncio.ensure_future(conn.request(
                    "fs.write", {"path": remote, "offset": off, "mtime": mtime if last else None}, chunk))))
                off += len(chunk)
            n, task = pending.popleft()
            if cancel is not None and cancel.is_set():
                for _, t in pending:
                    t.cancel()
                task.cancel()
                raise Cancelled()
            await task
            done += n
            if progress:
                progress(done, size)
    return done


async def download_tree(conn: AgentConnection, remote_dir: str, local_dir: Path, sep: str,
                        progress: Progress = None, cancel: Optional[asyncio.Event] = None,
                        on_file: Optional[Callable[[str], None]] = None) -> int:
    tree, _ = await conn.request("fs.walk", {"path": remote_dir}, timeout=300)
    total = sum(f["size"] for f in tree["files"]) or 1
    local_dir = Path(local_dir)
    local_dir.mkdir(parents=True, exist_ok=True)
    for d in tree["dirs"]:
        safe_local(local_dir, d).mkdir(parents=True, exist_ok=True)
    base = 0
    for item in tree["files"]:
        if on_file:
            on_file(item["rel"])
        await download_file(conn, remote_join(tree["path"], item["rel"], sep), safe_local(local_dir, item["rel"]),
                            (lambda d, _s, b=base: progress(b + d, total)) if progress else None, cancel)
        base += item["size"]
    return base


async def upload_tree(conn: AgentConnection, local_dir: Path, remote_dir: str, sep: str,
                      progress: Progress = None, cancel: Optional[asyncio.Event] = None,
                      on_file: Optional[Callable[[str], None]] = None) -> int:
    local_dir = Path(local_dir)
    files = [p for p in local_dir.rglob("*") if p.is_file()]
    total = sum(p.stat().st_size for p in files) or 1
    await conn.request("fs.mkdir", {"path": remote_dir})
    for d in sorted({p for p in local_dir.rglob("*") if p.is_dir()}):
        await conn.request("fs.mkdir", {"path": remote_join(remote_dir, d.relative_to(local_dir).as_posix(), sep)})
    base = 0
    for p in files:
        rel = p.relative_to(local_dir).as_posix()
        if on_file:
            on_file(rel)
        await upload_file(conn, p, remote_join(remote_dir, rel, sep),
                          (lambda d, _s, b=base: progress(b + d, total)) if progress else None, cancel)
        base += p.stat().st_size
    return base
'@

W 'remotecare\console\bridge.py' @'
"""Runs the asyncio ConsoleServer in a background thread and bridges it to Qt.

* Network callbacks are re-emitted as Qt signals (delivered in the GUI thread).
* `Bridge.call(coro, ok, err)` runs a coroutine on the network loop and calls
  `ok(result)` or `err(exception)` back in the GUI thread.
"""
from __future__ import annotations

import asyncio
import logging
import threading
from pathlib import Path
from typing import Any, Callable, Optional

from PySide6.QtCore import QObject, Qt, Signal, Slot

from .server import AgentConnection, ConsoleServer

log = logging.getLogger("console.bridge")


class _Invoker(QObject):
    invoke = Signal(object)

    def __init__(self):
        super().__init__()
        self.invoke.connect(self._run, Qt.QueuedConnection)

    @Slot(object)
    def _run(self, fn):
        try:
            fn()
        except RuntimeError as e:          # receiver widget already deleted
            if "already deleted" not in str(e):
                log.exception("GUI callback failed")
        except Exception:  # noqa: BLE001
            log.exception("GUI callback failed")


class Bridge(QObject):
    agent_connected = Signal(object)            # AgentConnection
    agent_disconnected = Signal(object)         # AgentConnection
    agent_event = Signal(object, str, object, object)   # conn, event, data, payload
    server_started = Signal()
    server_failed = Signal(str)

    def __init__(self, data_dir: Path):
        super().__init__()
        self.data_dir = data_dir
        self.loop = asyncio.new_event_loop()
        self.server = ConsoleServer(data_dir)
        self._invoker = _Invoker()
        self.server.on_connect.append(lambda c: self.agent_connected.emit(c))
        self.server.on_disconnect.append(lambda c: self.agent_disconnected.emit(c))
        self.server.on_event.append(lambda c, e, d, p: self.agent_event.emit(c, e, d, p))
        self._thread = threading.Thread(target=self._run, daemon=True, name="network")

    def start(self) -> None:
        self._thread.start()

    def _run(self) -> None:
        asyncio.set_event_loop(self.loop)
        try:
            self.loop.run_until_complete(self.server.start())
        except Exception as e:  # noqa: BLE001
            self.server_failed.emit(str(e))
        else:
            self.server_started.emit()
        self.loop.run_forever()

    def restart_server(self) -> None:
        async def _restart():
            await self.server.stop()
            await self.server.start()
        self.call(_restart(), lambda _r: self.server_started.emit(), lambda e: self.server_failed.emit(str(e)))

    def stop(self) -> None:
        if not self.loop.is_running():
            return
        fut = asyncio.run_coroutine_threadsafe(self.server.stop(), self.loop)
        try:
            fut.result(5)
        except Exception:  # noqa: BLE001
            pass
        self.loop.call_soon_threadsafe(self.loop.stop)

    def in_gui(self, fn: Callable[[], None]) -> None:
        """Schedule fn() in the GUI thread (thread-safe)."""
        self._invoker.invoke.emit(fn)

    def call(self, coro, ok: Optional[Callable[[Any], None]] = None,
             err: Optional[Callable[[BaseException], None]] = None) -> "asyncio.Future":
        fut = asyncio.run_coroutine_threadsafe(coro, self.loop)

        def done(f):
            if f.cancelled():
                return
            exc = f.exception()
            if exc is not None:
                if err:
                    self.in_gui(lambda: err(exc))
                else:
                    log.warning("background call failed: %s", exc)
            elif ok:
                res = f.result()
                self.in_gui(lambda: ok(res))
        fut.add_done_callback(done)
        return fut

    def request(self, conn: AgentConnection, method: str, params: Optional[dict] = None, payload: bytes = b"",
                ok=None, err=None, timeout: float = 60.0, with_payload: bool = False):
        """ok(result) - or ok((result, payload)) when with_payload=True."""
        async def _req():
            res, data = await conn.request(method, params, payload, timeout)
            return (res, data) if with_payload else res
        return self.call(_req(), ok, err)

    def notify(self, conn: AgentConnection, method: str, params: Optional[dict] = None, payload: bytes = b"") -> None:
        asyncio.run_coroutine_threadsafe(conn.notify(method, params, payload), self.loop)

    def threadsafe_event(self) -> asyncio.Event:
        """Create an asyncio.Event owned by the network loop (for cancellation flags)."""
        return asyncio.run_coroutine_threadsafe(_make_event(), self.loop).result(5)

    def set_event(self, ev: asyncio.Event) -> None:
        self.loop.call_soon_threadsafe(ev.set)


async def _make_event() -> asyncio.Event:
    return asyncio.Event()
'@

W 'remotecare\console\ui\__init__.py' ''

W 'remotecare\console\ui\util.py' @'
"""Small GUI helpers."""
from __future__ import annotations

import datetime
import time

from PySide6.QtWidgets import QApplication, QMessageBox, QStyle, QWidget


def human_bytes(n) -> str:
    try:
        n = float(n)
    except (TypeError, ValueError):
        return ""
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if abs(n) < 1024 or unit == "TB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.1f} {unit}"
        n /= 1024
    return ""


def human_duration(sec) -> str:
    try:
        sec = int(sec)
    except (TypeError, ValueError):
        return ""
    d, sec = divmod(sec, 86400)
    h, sec = divmod(sec, 3600)
    m, _ = divmod(sec, 60)
    return f"{d}d {h}h {m}m" if d else f"{h}h {m}m"


def fmt_time(ts) -> str:
    try:
        return datetime.datetime.fromtimestamp(float(ts)).strftime("%Y-%m-%d %H:%M:%S")
    except (TypeError, ValueError, OSError):
        return ""


def ago(ts) -> str:
    try:
        s = time.time() - float(ts)
    except (TypeError, ValueError):
        return ""
    if s < 60:
        return "just now"
    if s < 3600:
        return f"{int(s // 60)} min ago"
    if s < 86400:
        return f"{int(s // 3600)} h ago"
    return f"{int(s // 86400)} days ago"


def std_icon(name: str):
    return QApplication.style().standardIcon(getattr(QStyle.StandardPixmap, name))


def error_box(parent: QWidget, title: str, exc) -> None:
    QMessageBox.warning(parent, title, str(exc))
'@

W 'remotecare\console\ui\keymap.py' @'
"""Translate Qt key events to RemoteCare protocol key names.

Protocol key names are pynput's Key attribute names ("enter", "ctrl", "f5"...)
or a single character.  Printable text without Ctrl/Alt/Meta is sent as an
`input.text` event so the remote keyboard layout does not matter.
"""
from __future__ import annotations

import sys

from PySide6.QtCore import Qt

SPECIAL = {
    Qt.Key_Return: "enter", Qt.Key_Enter: "enter", Qt.Key_Escape: "esc", Qt.Key_Tab: "tab",
    Qt.Key_Backtab: "tab", Qt.Key_Backspace: "backspace", Qt.Key_Delete: "delete", Qt.Key_Insert: "insert",
    Qt.Key_Home: "home", Qt.Key_End: "end", Qt.Key_PageUp: "page_up", Qt.Key_PageDown: "page_down",
    Qt.Key_Left: "left", Qt.Key_Right: "right", Qt.Key_Up: "up", Qt.Key_Down: "down",
    Qt.Key_Space: "space", Qt.Key_Shift: "shift", Qt.Key_Alt: "alt", Qt.Key_AltGr: "alt_gr",
    Qt.Key_CapsLock: "caps_lock", Qt.Key_NumLock: "num_lock", Qt.Key_ScrollLock: "scroll_lock",
    Qt.Key_Menu: "menu", Qt.Key_Print: "print_screen", Qt.Key_Pause: "pause",
}
# On macOS Qt reports Command as Key_Control and Control as Key_Meta.  Mapping
# Command -> "ctrl" is what a Mac admin wants on a Windows/Linux machine
# (Cmd+C = copy).  Use the "Send keys" menu for the real Windows/Cmd key.
SPECIAL[Qt.Key_Control] = "ctrl"
SPECIAL[Qt.Key_Meta] = "ctrl" if sys.platform == "darwin" else "cmd"
for i in range(1, 21):
    SPECIAL[getattr(Qt, f"Key_F{i}")] = f"f{i}"

MODIFIER_KEYS = {Qt.Key_Shift, Qt.Key_Control, Qt.Key_Alt, Qt.Key_Meta, Qt.Key_AltGr}


def translate(event):
    """Returns ("text", str) | ("key", name) | (None, None) for a QKeyEvent."""
    key = event.key()
    mods = event.modifiers()
    command_mods = mods & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier)
    if key in SPECIAL:
        return "key", SPECIAL[key]
    text = event.text()
    if text and text.isprintable() and not command_mods:
        return "text", text
    if Qt.Key_A <= key <= Qt.Key_Z:
        return "key", chr(key).lower()
    if Qt.Key_0 <= key <= Qt.Key_9:
        return "key", chr(key)
    if 0x20 < key < 0x7F:
        return "key", chr(key).lower()
    if text and text.isprintable():
        return "text", text
    return None, None


# Named combinations for the "Send keys" menu
COMBOS = [
    ("Ctrl+Alt+Del", ["ctrl", "alt", "delete"]),
    ("Alt+Tab", ["alt", "tab"]),
    ("Alt+F4", ["alt", "f4"]),
    ("Windows / Command key", ["cmd"]),
    ("Win+R (Run)", ["cmd", "r"]),
    ("Win+E (Explorer)", ["cmd", "e"]),
    ("Win+L (Lock)", ["cmd", "l"]),
    ("Ctrl+Shift+Esc (Task Manager)", ["ctrl", "shift", "esc"]),
    ("Ctrl+Esc (Start menu)", ["ctrl", "esc"]),
    ("Print Screen", ["print_screen"]),
    ("Cmd+Space (Spotlight)", ["cmd", "space"]),
    ("Cmd+Tab (macOS)", ["cmd", "tab"]),
    ("Ctrl+Alt+T (Linux terminal)", ["ctrl", "alt", "t"]),
]
'@

W 'remotecare\console\ui\main_window.py' @'
"""Console main window: list of managed computers."""
from __future__ import annotations


from PySide6.QtCore import QAbstractTableModel, QModelIndex, QSortFilterProxyModel, Qt, QTimer
from PySide6.QtGui import QAction, QColor, QKeySequence
from PySide6.QtWidgets import (QAbstractItemView, QComboBox, QHeaderView, QLabel, QLineEdit, QMainWindow, QMenu,
                               QMessageBox, QTableView, QToolBar, QVBoxLayout, QWidget)

from ... import __version__
from .agent_window import AgentWindow
from .dialogs import AuditDialog, EnrollDialog, SettingsDialog
from .remote_desktop import RemoteDesktopWindow
from .util import ago, human_duration, std_icon


class AgentsModel(QAbstractTableModel):
    COLS = ["", "Name", "Group", "OS", "User", "Address", "CPU", "Memory", "Uptime", "Last seen", "Agent"]

    def __init__(self, server):
        super().__init__()
        self.server = server
        self.ids: list = []
        self.reload()

    def reload(self):
        self.beginResetModel()
        ids = set(self.server.known.data) | set(self.server.agents)
        self.ids = sorted(ids, key=lambda i: self._info(i).get("name", "").lower())
        self.endResetModel()

    def refresh_values(self):
        if self.ids:
            self.dataChanged.emit(self.index(0, 0), self.index(len(self.ids) - 1, len(self.COLS) - 1))

    def _info(self, aid):
        c = self.server.agents.get(aid)
        return c.info if c else self.server.known.data.get(aid, {}).get("info", {})

    def rowCount(self, parent=QModelIndex()):
        return 0 if parent.isValid() else len(self.ids)

    def columnCount(self, parent=QModelIndex()):
        return len(self.COLS)

    def headerData(self, s, o, role=Qt.DisplayRole):
        return self.COLS[s] if o == Qt.Horizontal and role == Qt.DisplayRole else None

    def data(self, index, role=Qt.DisplayRole):
        aid = self.ids[index.row()]
        conn = self.server.agents.get(aid)
        info = self._info(aid)
        known = self.server.known.data.get(aid, {})
        st = conn.status if conn else {}
        col = index.column()
        if role == Qt.DisplayRole:
            if col == 0:
                return "\u25cf"
            return [None, info.get("name", aid), info.get("group", ""),
                    info.get("os_version") or info.get("os", ""),
                    ", ".join(st.get("users", [])) if st.get("users") else info.get("user", ""),
                    conn.address if conn else known.get("address", ""),
                    f"{st['cpu']:.0f}%" if "cpu" in st else "", f"{st['mem']:.0f}%" if "mem" in st else "",
                    human_duration(st["uptime"]) if "uptime" in st else "",
                    "online" if conn else ago(known.get("last_seen")),
                    info.get("agent_version", "")][col]
        if role == Qt.ForegroundRole:
            if col == 0:
                return QColor("#2a2") if conn else QColor("#999")
            if not conn:
                return QColor("#888")
        if role == Qt.ToolTipRole:
            return f"{info.get('name')} - {info.get('hostname')} - id {aid}"
        if role == Qt.UserRole:
            return aid
        if role == Qt.UserRole + 1:     # sort key
            if col == 0:
                return 0 if conn else 1
            if col in (6, 7):
                return st.get("cpu" if col == 6 else "mem", -1)
            return str(self.data(index, Qt.DisplayRole)).lower()
        return None


class AgentsFilter(QSortFilterProxyModel):
    def __init__(self):
        super().__init__()
        self.text = ""
        self.group = ""
        self.online_only = False
        self.setSortRole(Qt.UserRole + 1)

    def filterAcceptsRow(self, r, parent):
        m = self.sourceModel()
        aid = m.ids[r]
        info = m._info(aid)
        if self.online_only and aid not in m.server.agents:
            return False
        if self.group and info.get("group", "") != self.group:
            return False
        if self.text:
            hay = " ".join(str(v) for v in (info.get("name"), info.get("hostname"), info.get("group"),
                                            info.get("os_version"), info.get("user"), aid)).lower()
            return self.text in hay
        return True


class MainWindow(QMainWindow):
    def __init__(self, bridge):
        super().__init__()
        self.bridge = bridge
        self.server = bridge.server
        self.agent_windows: dict = {}
        self.setWindowTitle(f"RemoteCare Console {__version__}")

        self.model = AgentsModel(self.server)
        self.proxy = AgentsFilter()
        self.proxy.setSourceModel(self.model)

        tb = QToolBar("Main")
        tb.setMovable(False)
        tb.setToolButtonStyle(Qt.ToolButtonTextUnderIcon)
        self.addToolBar(tb)

        def act(text, icon, fn, shortcut=None, needs_online=True):
            a = QAction(std_icon(icon), text, self)
            a.triggered.connect(fn)
            if shortcut:
                a.setShortcut(QKeySequence(shortcut))
            a.setData(needs_online)
            tb.addAction(a)
            return a
        self.agent_actions = [
            act("Manage", "SP_FileDialogInfoView", lambda: self.open_agent(), "Return", needs_online=False),
            act("View screen", "SP_DesktopIcon", lambda: self.open_desktop(control=False), "Ctrl+Shift+V"),
            act("Control", "SP_ComputerIcon", lambda: self.open_desktop(control=True), "Ctrl+Shift+C"),
            act("Processes", "SP_FileDialogListView", lambda: self.open_agent(tab="processes")),
            act("Files", "SP_DirIcon", lambda: self.open_agent(tab="files")),
            act("Terminal", "SP_CommandLink", lambda: self.open_agent(tab="terminal")),
        ]
        tb.addSeparator()
        act("Add computer", "SP_FileDialogNewFolder", self.enroll, needs_online=False)
        act("Settings", "SP_FileDialogDetailedView", self.settings, needs_online=False)
        act("Audit log", "SP_FileDialogContentsView", self.audit, needs_online=False)

        central = QWidget()
        lay = QVBoxLayout(central)
        filt = QToolBar()
        self.search = QLineEdit(placeholderText="Search computers (name, user, OS, group)...")
        self.search.setClearButtonEnabled(True)
        self.search.textChanged.connect(self._filter_changed)
        filt.addWidget(self.search)
        self.group_cb = QComboBox()
        self.group_cb.currentIndexChanged.connect(self._filter_changed)
        filt.addWidget(QLabel("  Group: "))
        filt.addWidget(self.group_cb)
        self.show_cb = QComboBox()
        self.show_cb.addItems(["All computers", "Online only"])
        self.show_cb.currentIndexChanged.connect(self._filter_changed)
        filt.addWidget(QLabel("  Show: "))
        filt.addWidget(self.show_cb)
        lay.addWidget(filt)

        self.view = QTableView()
        self.view.setModel(self.proxy)
        self.view.setSortingEnabled(True)
        self.view.sortByColumn(0, Qt.AscendingOrder)
        self.view.setSelectionBehavior(QAbstractItemView.SelectRows)
        self.view.setSelectionMode(QAbstractItemView.SingleSelection)
        self.view.verticalHeader().hide()
        self.view.setAlternatingRowColors(True)
        self.view.setEditTriggers(QAbstractItemView.NoEditTriggers)
        hh = self.view.horizontalHeader()
        hh.setSectionResizeMode(QHeaderView.Interactive)
        hh.setStretchLastSection(True)
        for c, w in enumerate([26, 180, 110, 200, 110, 150, 55, 65, 90, 90]):
            self.view.setColumnWidth(c, w)
        self.view.doubleClicked.connect(lambda _i: self.open_agent())
        self.view.selectionModel().selectionChanged.connect(self._update_actions)
        self.view.setContextMenuPolicy(Qt.CustomContextMenu)
        self.view.customContextMenuRequested.connect(self._menu)
        lay.addWidget(self.view)
        self.setCentralWidget(central)

        self.lbl_server = QLabel()
        self.lbl_count = QLabel()
        self.statusBar().addWidget(self.lbl_server, 1)
        self.statusBar().addPermanentWidget(self.lbl_count)

        bridge.agent_connected.connect(self._agents_changed)
        bridge.agent_disconnected.connect(self._agents_changed)
        bridge.server_started.connect(self._server_started)
        bridge.server_failed.connect(self._server_failed)
        self._timer = QTimer(self, interval=2000, timeout=self._tick)
        self._timer.start()
        self._refresh_groups()
        self._update_actions()
        self.resize(1250, 650)

    # ---------------------------------------------------------- state
    def _server_started(self):
        s = self.server
        self.lbl_server.setText(f"Listening on {s.settings.bind}:{s.port}   |   certificate fingerprint "
                                f"{s.fingerprint[:23]}...   |   operator: {s.settings.operator}")

    def _server_failed(self, msg):
        self.lbl_server.setText(f"<b style='color:#c00'>Server not running: {msg}</b>")
        QMessageBox.critical(self, "Console server", f"Cannot listen on port {self.server.settings.port}:\n{msg}\n\n"
                                                     "Change the port in Settings.")

    def _tick(self):
        self.model.refresh_values()
        self.lbl_count.setText(f"{len(self.server.agents)} online / {len(self.model.ids)} computers")

    def _agents_changed(self, _conn=None):
        sel = self.current_id()
        self.model.reload()
        self._refresh_groups()
        if sel:
            for r in range(self.proxy.rowCount()):
                if self.proxy.index(r, 0).data(Qt.UserRole) == sel:
                    self.view.selectRow(r)
        self._tick()
        self._update_actions()

    def _refresh_groups(self):
        groups = sorted({self.model._info(a).get("group", "") for a in self.model.ids} - {""})
        cur = self.group_cb.currentText()
        self.group_cb.blockSignals(True)
        self.group_cb.clear()
        self.group_cb.addItem("(all)")
        self.group_cb.addItems(groups)
        i = self.group_cb.findText(cur)
        self.group_cb.setCurrentIndex(max(i, 0))
        self.group_cb.blockSignals(False)

    def _filter_changed(self, *_):
        self.proxy.text = self.search.text().lower().strip()
        self.proxy.group = "" if self.group_cb.currentIndex() <= 0 else self.group_cb.currentText()
        self.proxy.online_only = self.show_cb.currentIndex() == 1
        self.proxy.invalidateFilter()

    def current_id(self):
        rows = self.view.selectionModel().selectedRows()
        return rows[0].data(Qt.UserRole) if rows else None

    def _update_actions(self, *_):
        aid = self.current_id()
        online = aid in self.server.agents
        for a in self.agent_actions:
            a.setEnabled(bool(aid) and (online or not a.data()))

    def _menu(self, pos):
        aid = self.current_id()
        if not aid:
            return
        m = QMenu(self)
        for a in self.agent_actions:
            m.addAction(a)
        m.addSeparator()
        if aid in self.server.agents:
            m.addAction("Disconnect agent", lambda: self.bridge.call(self.server.agents[aid].close()))
        else:
            m.addAction("Remove from list", lambda: self._remove(aid))
        m.exec(self.view.viewport().mapToGlobal(pos))

    def _remove(self, aid):
        self.server.known.remove(aid)
        self._agents_changed()

    # ---------------------------------------------------------- actions
    def open_agent(self, agent_id=None, tab=None):
        aid = agent_id or self.current_id()
        if not aid:
            return None
        w = self.agent_windows.get(aid)
        if w is None:
            info = self.server.known.data.get(aid, {}).get("info", {})
            w = AgentWindow(self, self.bridge, aid, self.server.agents.get(aid), info)
            self.agent_windows[aid] = w
        w.show()
        w.raise_()
        w.activateWindow()
        if tab:
            w.open_tab(tab)
        return w

    def agent_window_closed(self, aid):
        self.agent_windows.pop(aid, None)

    def open_desktop(self, agent_id=None, control=False):
        aid = agent_id or self.current_id()
        conn = self.server.agents.get(aid)
        if not conn:
            QMessageBox.information(self, "Remote desktop", "This computer is offline.")
            return
        if not conn.has("screen"):
            QMessageBox.information(self, "Remote desktop", "This agent does not support screen sharing.")
            return
        w = RemoteDesktopWindow(self.bridge, conn, control)
        w.show()

    def enroll(self):
        EnrollDialog(self.server, self).exec()

    def settings(self):
        if SettingsDialog(self.bridge, self).exec():
            self._server_started()

    def audit(self):
        AuditDialog(self.server.data_dir / "audit.log", self).exec()

    def closeEvent(self, ev):
        for w in list(self.agent_windows.values()):
            w.close()
        super().closeEvent(ev)
'@

W 'remotecare\console\ui\dialogs.py' @'
"""Enrollment ("Add computer"), settings and audit-log dialogs."""
from __future__ import annotations

import json
import socket

import psutil
from PySide6.QtGui import QFontDatabase, QGuiApplication
from PySide6.QtWidgets import (QCheckBox, QComboBox, QDialog, QDialogButtonBox, QFileDialog, QFormLayout, QGroupBox,
                               QHBoxLayout, QLabel, QLineEdit, QMessageBox, QPlainTextEdit, QPushButton, QSpinBox,
                               QTabWidget, QVBoxLayout)

from ...common import security
from ...common.enroll import make_code


def local_addresses() -> list:
    out = []
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("10.255.255.255", 1))
        out.append(s.getsockname()[0])
        s.close()
    except OSError:
        pass
    for addrs in psutil.net_if_addrs().values():
        for a in addrs:
            if a.family == socket.AF_INET and not a.address.startswith("127.") and a.address not in out:
                out.append(a.address)
    return out or ["127.0.0.1"]


class EnrollDialog(QDialog):
    """Generates everything needed to install an agent on a new computer."""

    def __init__(self, server, parent=None):
        super().__init__(parent)
        self.server = server
        self.setWindowTitle("Add a computer")
        lay = QVBoxLayout(self)
        lay.addWidget(QLabel(
            "Install the agent on the computer you want to manage and give it the enrollment code below.\n"
            "The agent connects OUT to this console, so the remote computer needs no open ports or "
            "firewall changes.\nThis console's port must be reachable from the remote computer "
            "(same network, VPN, or a port-forward on your router)."))
        form = QFormLayout()
        self.addr = QComboBox(editable=True)
        if server.settings.public_address:
            self.addr.addItem(server.settings.public_address)
        for a in local_addresses():
            self.addr.addItem(a)
        self.addr.currentTextChanged.connect(self.update_output)
        form.addRow("Console address (as seen by the remote computer):", self.addr)
        self.group = QLineEdit(placeholderText="optional, e.g. customer or department")
        self.group.textChanged.connect(self.update_output)
        form.addRow("Group:", self.group)
        box = QGroupBox("Ask the remote user for permission before:")
        bl = QHBoxLayout(box)
        self.consent = {}
        for feat, label, default in (("view", "Viewing screen", True), ("control", "Controlling", True),
                                     ("shell", "Shell", False), ("files", "Files", False),
                                     ("processes", "Processes", False)):
            cb = QCheckBox(label, checked=default)
            cb.toggled.connect(self.update_output)
            self.consent[feat] = cb
            bl.addWidget(cb)
        form.addRow(box)
        lay.addLayout(form)
        lay.addWidget(QLabel("Untick everything for unattended access (servers, your own machines)."))

        mono = QFontDatabase.systemFont(QFontDatabase.FixedFont)
        self.tabs = QTabWidget()
        self.code = QPlainTextEdit(readOnly=True)
        self.code.setFont(mono)
        self.cmd_win = QPlainTextEdit(readOnly=True)
        self.cmd_unix = QPlainTextEdit(readOnly=True)
        self.cfg = QPlainTextEdit(readOnly=True)
        for w in (self.cmd_win, self.cmd_unix, self.cfg):
            w.setFont(mono)
        self.tabs.addTab(self.code, "Enrollment code (mobile / any agent)")
        self.tabs.addTab(self.cmd_win, "Windows")
        self.tabs.addTab(self.cmd_unix, "macOS / Linux")
        self.tabs.addTab(self.cfg, "agent.json")
        lay.addWidget(self.tabs)
        fp = QLabel(f"Console certificate fingerprint (agents pin it):\n{server.fingerprint}")
        fp.setFont(mono)
        fp.setWordWrap(True)
        lay.addWidget(fp)
        btns = QHBoxLayout()
        b_copy = QPushButton("Copy")
        b_copy.clicked.connect(lambda: QGuiApplication.clipboard().setPlainText(
            self.code_text if self.tabs.currentIndex() == 0 else self.tabs.currentWidget().toPlainText()))
        b_save = QPushButton("Save agent.json...")
        b_save.clicked.connect(self.save_cfg)
        b_close = QPushButton("Close")
        b_close.clicked.connect(self.accept)
        btns.addWidget(b_copy)
        btns.addWidget(b_save)
        btns.addStretch(1)
        btns.addWidget(b_close)
        lay.addLayout(btns)
        self.resize(860, 600)
        self.update_output()

    def _values(self):
        addr = self.addr.currentText().strip() or "127.0.0.1"
        server = addr if ":" in addr and not addr.count(":") > 1 else f"{addr}:{self.server.port}"
        consent = [k for k, cb in self.consent.items() if cb.isChecked()]
        return server, consent

    def update_output(self, *_):
        server, consent = self._values()
        s = self.server
        code = make_code(server, s.fingerprint, s.settings.secret, consent, self.group.text().strip())
        self.code_text = code
        self.code.setPlainText(code + "\n\nAndroid: open the RemoteCare Agent app and paste this code.\n"
                                      "Desktop: remotecare-agent --enroll " + code)
        self.cmd_win.setPlainText(
            "REM Run in a normal (non-elevated is fine) Command Prompt on the remote PC:\n"
            f"remotecare-agent.exe --enroll {code} --save \"%LOCALAPPDATA%\\RemoteCare\\agent\\agent.json\"\n\n"
            "REM Start automatically at logon (needed to see/control the desktop):\n"
            "powershell -ExecutionPolicy Bypass -File install-agent-windows.ps1\n")
        self.cmd_unix.setPlainText(
            "# macOS / Linux (grant Screen Recording + Accessibility permissions on macOS):\n"
            f"remotecare-agent --enroll {code} \\\n  --save ~/.config/remotecare-agent/agent.json\n\n"
            "# from source:\n"
            f"python3 -m remotecare.agent --enroll {code}\n\n"
            "# autostart: packaging/linux/install-agent-linux.sh or packaging/macos/install-agent-macos.sh\n")
        cfg = {"server": server, "fingerprint": s.fingerprint, "secret": s.settings.secret,
               "group": self.group.text().strip(),
               "policy": {"consent_for": consent, "allow_processes": True, "allow_files": True,
                          "allow_shell": True, "allow_view": True, "allow_control": True}}
        self.cfg.setPlainText(json.dumps(cfg, indent=2))

    def save_cfg(self):
        fn, _ = QFileDialog.getSaveFileName(self, "Save agent configuration", "agent.json", "JSON (*.json)")
        if fn:
            with open(fn, "w", encoding="utf-8") as f:
                f.write(self.cfg.toPlainText())


class SettingsDialog(QDialog):
    def __init__(self, bridge, parent=None):
        super().__init__(parent)
        self.bridge = bridge
        s = bridge.server.settings
        self.setWindowTitle("Console settings")
        form = QFormLayout(self)
        self.operator = QLineEdit(s.operator)
        form.addRow("Operator name (shown to remote users):", self.operator)
        self.bind = QLineEdit(s.bind)
        form.addRow("Listen address:", self.bind)
        self.port = QSpinBox(minimum=1, maximum=65535, value=s.port)
        form.addRow("Listen port:", self.port)
        self.public = QLineEdit(s.public_address, placeholderText="e.g. support.mycompany.com:47900")
        form.addRow("Public address for agents:", self.public)
        secret_row = QHBoxLayout()
        self.secret = QLineEdit(s.secret, readOnly=True)
        b = QPushButton("Regenerate")
        b.clicked.connect(self.regen_secret)
        secret_row.addWidget(self.secret)
        secret_row.addWidget(b)
        form.addRow("Enrollment secret:", secret_row)
        form.addRow(QLabel("Changing the secret invalidates old enrollment codes. Already enrolled computers "
                           "keep working (they use their own identity token)."))
        bb = QDialogButtonBox(QDialogButtonBox.Save | QDialogButtonBox.Cancel)
        bb.accepted.connect(self.save)
        bb.rejected.connect(self.reject)
        form.addRow(bb)
        self.resize(560, 0)

    def regen_secret(self):
        if QMessageBox.warning(self, "Regenerate secret", "Old enrollment codes will stop working for NEW "
                               "computers. Enrolled computers are not affected. Continue?",
                               QMessageBox.Yes | QMessageBox.No) == QMessageBox.Yes:
            self.secret.setText(security.new_secret())

    def save(self):
        s = self.bridge.server.settings
        restart = (s.bind, s.port) != (self.bind.text().strip(), self.port.value())
        s.operator = self.operator.text().strip() or s.operator
        s.bind = self.bind.text().strip() or "0.0.0.0"
        s.port = self.port.value()
        s.public_address = self.public.text().strip()
        s.secret = self.secret.text()
        s.save(self.bridge.data_dir)
        if restart:
            self.bridge.restart_server()
        self.accept()


class AuditDialog(QDialog):
    def __init__(self, path, parent=None):
        super().__init__(parent)
        self.setWindowTitle("Audit log")
        lay = QVBoxLayout(self)
        lay.addWidget(QLabel(str(path)))
        text = QPlainTextEdit(readOnly=True)
        text.setFont(QFontDatabase.systemFont(QFontDatabase.FixedFont))
        try:
            lines = path.read_text(encoding="utf-8").splitlines()[-5000:]
        except OSError:
            lines = ["(empty)"]
        text.setPlainText("\n".join(lines))
        text.moveCursor(text.textCursor().MoveOperation.End)
        lay.addWidget(text)
        self.resize(1000, 600)
'@

W 'remotecare\console\ui\remote_desktop.py' @'
"""Remote desktop window (view / control)."""
from __future__ import annotations

import time

from PySide6.QtCore import QPointF, QRectF, QSize, Qt, QTimer, Signal
from PySide6.QtGui import QAction, QColor, QGuiApplication, QImage, QKeySequence, QPainter, QPen, QPolygonF
from PySide6.QtWidgets import (QComboBox, QFileDialog, QLabel, QMainWindow, QMenu, QMessageBox, QScrollArea,
                               QToolBar, QToolButton, QWidget)

from . import keymap
from .util import std_icon


class DesktopCanvas(QWidget):
    """Displays the remote framebuffer and turns local input into protocol events."""

    mouse_event = Signal(dict)
    key_event = Signal(str, dict)     # kind ("key"/"text"), params

    def __init__(self, parent=None):
        super().__init__(parent)
        self.fb: QImage | None = None
        self.cursor = None
        self.control = False
        self.fit = True
        self.message = "Connecting..."
        self._pending_move = None
        self._pressed = set()
        self._move_timer = QTimer(self, singleShot=True, interval=15, timeout=self._flush_move)
        self.setFocusPolicy(Qt.StrongFocus)
        self.setMouseTracking(True)
        self.setAttribute(Qt.WA_OpaquePaintEvent)
        self.setMinimumSize(320, 200)

    # ------------------------------------------------------------ drawing
    def apply_frame(self, data: dict, payload: bytes) -> None:
        w, h = data.get("w"), data.get("h")
        if w and h and (self.fb is None or self.fb.width() != w or self.fb.height() != h):
            self.fb = QImage(w, h, QImage.Format_RGB32)
            self.fb.fill(Qt.black)
            self.message = ""
            if not self.fit:
                self.setFixedSize(w, h)
        if self.fb is not None and data.get("rects"):
            p = QPainter(self.fb)
            off = 0
            for x, y, rw, rh, n in data["rects"]:
                img = QImage.fromData(payload[off:off + n], "JPG")
                off += n
                if not img.isNull():
                    p.drawImage(x, y, img)
            p.end()
        if "cursor" in data:
            self.cursor = data.get("cursor")
        self.update()

    def target_rect(self) -> QRectF:
        if self.fb is None:
            return QRectF()
        fw, fh = self.fb.width(), self.fb.height()
        if not self.fit:
            return QRectF(0, 0, fw, fh)
        s = min(self.width() / fw, self.height() / fh)
        tw, th = fw * s, fh * s
        return QRectF((self.width() - tw) / 2, (self.height() - th) / 2, tw, th)

    def paintEvent(self, ev):
        p = QPainter(self)
        p.fillRect(self.rect(), QColor(32, 32, 36))
        if self.fb is None:
            p.setPen(Qt.white)
            p.drawText(self.rect(), Qt.AlignCenter, self.message)
            return
        r = self.target_rect()
        p.setRenderHint(QPainter.SmoothPixmapTransform, r.width() != self.fb.width())
        p.drawImage(r, self.fb)
        if self.cursor and not self.control:   # in control mode the local cursor is shown
            cx = r.x() + self.cursor[0] * r.width()
            cy = r.y() + self.cursor[1] * r.height()
            arrow = QPolygonF([QPointF(cx, cy), QPointF(cx, cy + 16), QPointF(cx + 4, cy + 12),
                               QPointF(cx + 7, cy + 18), QPointF(cx + 9, cy + 17), QPointF(cx + 6, cy + 11),
                               QPointF(cx + 11, cy + 11)])
            p.setRenderHint(QPainter.Antialiasing)
            p.setPen(QPen(Qt.black, 1))
            p.setBrush(Qt.white)
            p.drawPolygon(arrow)
        if self.message:
            p.fillRect(QRectF(0, 0, self.width(), 28), QColor(180, 40, 40, 220))
            p.setPen(Qt.white)
            p.drawText(QRectF(0, 0, self.width(), 28), Qt.AlignCenter, self.message)

    def set_fit(self, fit: bool) -> None:
        self.fit = fit
        if fit:
            self.setMinimumSize(320, 200)
            self.setMaximumSize(QSize(16777215, 16777215))
        elif self.fb is not None:
            self.setFixedSize(self.fb.width(), self.fb.height())
        self.update()

    def sizeHint(self):
        return QSize(1280, 760)

    # -------------------------------------------------------------- input
    def _norm(self, pos):
        r = self.target_rect()
        if r.isEmpty():
            return None
        nx = (pos.x() - r.x()) / r.width()
        ny = (pos.y() - r.y()) / r.height()
        if not (0 <= nx <= 1 and 0 <= ny <= 1):
            return None
        return round(nx, 5), round(ny, 5)

    @staticmethod
    def _button(b) -> str | None:
        return {Qt.LeftButton: "left", Qt.RightButton: "right", Qt.MiddleButton: "middle"}.get(b)

    def _flush_move(self):
        if self._pending_move:
            self.mouse_event.emit({"action": "move", "x": self._pending_move[0], "y": self._pending_move[1]})
            self._pending_move = None

    def mouseMoveEvent(self, ev):
        if not self.control:
            return
        n = self._norm(ev.position())
        if n:
            self._pending_move = n
            if not self._move_timer.isActive():
                self._move_timer.start()

    def mousePressEvent(self, ev):
        self.setFocus()
        if not self.control:
            return
        n, b = self._norm(ev.position()), self._button(ev.button())
        if n and b:
            self._flush_move()
            self.mouse_event.emit({"action": "down", "x": n[0], "y": n[1], "button": b})

    def mouseDoubleClickEvent(self, ev):
        self.mousePressEvent(ev)

    def mouseReleaseEvent(self, ev):
        if not self.control:
            return
        n, b = self._norm(ev.position()), self._button(ev.button())
        if b:
            self._flush_move()
            params = {"action": "up", "button": b}
            if n:
                params.update(x=n[0], y=n[1])
            self.mouse_event.emit(params)

    def wheelEvent(self, ev):
        if not self.control:
            return
        d = ev.angleDelta()
        dy, dx = round(d.y() / 120), round(d.x() / 120)
        if dx or dy:
            self.mouse_event.emit({"action": "scroll", "dx": dx, "dy": dy})

    def focusNextPrevChild(self, nxt):
        return False          # keep Tab for the remote computer

    def keyPressEvent(self, ev):
        if not self.control:
            return super().keyPressEvent(ev)
        kind, val = keymap.translate(ev)
        if kind == "text":
            self.key_event.emit("text", {"text": val})
        elif kind == "key":
            self._pressed.add(val)
            self.key_event.emit("key", {"key": val, "down": True})

    def keyReleaseEvent(self, ev):
        if not self.control or ev.isAutoRepeat():
            return
        kind, val = keymap.translate(ev)
        if kind == "key":
            self._pressed.discard(val)
            self.key_event.emit("key", {"key": val, "down": False})

    def release_all(self):
        for k in list(self._pressed):
            self.key_event.emit("key", {"key": k, "down": False})
        self._pressed.clear()

    def focusOutEvent(self, ev):
        self.release_all()       # never leave modifiers stuck on the remote side
        super().focusOutEvent(ev)


class RemoteDesktopWindow(QMainWindow):
    QUALITIES = [("Low (fast)", 40), ("Medium", 65), ("High", 80), ("Best", 92)]
    FPS = [5, 10, 15, 20, 30]
    SCALES = [("100%", 1.0), ("75%", 0.75), ("50%", 0.5), ("33%", 0.33)]

    def __init__(self, bridge, conn, control: bool, parent=None):
        super().__init__(parent)
        self.setAttribute(Qt.WA_DeleteOnClose)
        self.bridge, self.conn = bridge, conn
        self.sid = None
        self.closing = False
        self._frames = 0
        self._bytes = 0
        self._fps_txt = ""
        self.setWindowTitle(f"Remote desktop - {conn.name}")
        self.canvas = DesktopCanvas()
        self.scroll = QScrollArea()
        self.scroll.setWidget(self.canvas)
        self.scroll.setWidgetResizable(True)
        self.scroll.setAlignment(Qt.AlignCenter)
        self.setCentralWidget(self.scroll)
        self.canvas.mouse_event.connect(lambda p: self._input("mouse", p))
        self.canvas.key_event.connect(self._input)
        self._build_toolbar(control)
        self.status = QLabel()
        self.statusBar().addPermanentWidget(self.status)
        self._stats_timer = QTimer(self, interval=1000, timeout=self._update_stats)
        self._stats_timer.start()
        bridge.agent_event.connect(self._on_event)
        bridge.agent_disconnected.connect(self._on_disconnect)
        self.resize(1300, 820)
        bridge.request(conn, "screen.monitors", ok=self._got_monitors, err=self._failed)

    # ---------------------------------------------------------------- UI
    def _build_toolbar(self, control: bool):
        tb = QToolBar("Remote desktop")
        tb.setMovable(False)
        self.addToolBar(tb)
        self.act_control = QAction("Control", self, checkable=True, checked=control)
        self.act_control.setToolTip("Toggle between view-only and full control")
        self.act_control.toggled.connect(self._toggle_control)
        tb.addAction(self.act_control)
        tb.addSeparator()
        tb.addWidget(QLabel(" Screen: "))
        self.cb_monitor = QComboBox()
        self.cb_monitor.setSizeAdjustPolicy(QComboBox.AdjustToContents)
        self.cb_monitor.currentIndexChanged.connect(self._config_changed)
        tb.addWidget(self.cb_monitor)
        tb.addWidget(QLabel(" Quality: "))
        self.cb_quality = QComboBox()
        for label, q in self.QUALITIES:
            self.cb_quality.addItem(label, q)
        self.cb_quality.setCurrentIndex(1)
        self.cb_quality.currentIndexChanged.connect(self._config_changed)
        tb.addWidget(self.cb_quality)
        tb.addWidget(QLabel(" FPS: "))
        self.cb_fps = QComboBox()
        for f in self.FPS:
            self.cb_fps.addItem(str(f), f)
        self.cb_fps.setCurrentIndex(2)
        self.cb_fps.currentIndexChanged.connect(self._config_changed)
        tb.addWidget(self.cb_fps)
        tb.addWidget(QLabel(" Resolution: "))
        self.cb_scale = QComboBox()
        for label, s in self.SCALES:
            self.cb_scale.addItem(label, s)
        self.cb_scale.currentIndexChanged.connect(self._config_changed)
        tb.addWidget(self.cb_scale)
        tb.addSeparator()
        self.act_fit = QAction("Fit to window", self, checkable=True, checked=True)
        self.act_fit.toggled.connect(self._toggle_fit)
        tb.addAction(self.act_fit)

        keys_btn = QToolButton(text="Send keys", popupMode=QToolButton.InstantPopup)
        keys_menu = QMenu(keys_btn)
        for label, keys in keymap.COMBOS:
            keys_menu.addAction(label, lambda k=keys: self._input("combo", {"keys": k}))
        keys_btn.setMenu(keys_menu)
        tb.addWidget(keys_btn)
        self.keys_btn = keys_btn

        self.is_android = self.conn.info.get("agent_platform") == "android"
        self.android_btn = None
        if self.is_android:
            ab = QToolButton(text="Android", popupMode=QToolButton.InstantPopup)
            am = QMenu(ab)
            for label, action in (("Back", "back"), ("Home", "home"), ("Recent apps", "recents"),
                                  ("Notifications", "notifications"), ("Quick settings", "quick_settings"),
                                  ("Power menu", "power_dialog"), ("Lock screen", "lock_screen"),
                                  ("Take screenshot", "screenshot")):
                am.addAction(label, lambda a=action: self._input("action", {"action": a}))
            ab.setMenu(am)
            tb.addWidget(ab)
            self.android_btn = ab

        clip_btn = QToolButton(text="Clipboard", popupMode=QToolButton.InstantPopup)
        clip_menu = QMenu(clip_btn)
        clip_menu.addAction("Send my clipboard to remote", self._clip_send)
        clip_menu.addAction("Get remote clipboard", self._clip_get)
        clip_menu.addAction("Type my clipboard text (for login screens)", self._clip_type)
        clip_btn.setMenu(clip_menu)
        tb.addWidget(clip_btn)
        self.clip_btn = clip_btn

        tb.addSeparator()
        tb.addAction(std_icon("SP_BrowserReload"), "Refresh", self._refresh)
        tb.addAction(std_icon("SP_DialogSaveButton"), "Save screenshot", self._screenshot)
        fs = QAction("Full screen", self, shortcut=QKeySequence("Ctrl+Alt+F"), checkable=True)
        fs.toggled.connect(lambda on: self.showFullScreen() if on else self.showNormal())
        tb.addAction(fs)
        self._apply_control_ui(control)

    def _apply_control_ui(self, control: bool):
        self.canvas.control = control
        self.keys_btn.setEnabled(control)
        self.clip_btn.setEnabled(control)
        if self.android_btn is not None:
            self.android_btn.setEnabled(control)
            if control:
                self.statusBar().showMessage("Android: click = tap, drag = swipe, hold = long press, "
                                             "right click = Back, wheel = scroll, type to enter text", 15000)
        self.canvas.update()
        mode = "CONTROL" if control else "VIEW ONLY"
        self.setWindowTitle(f"Remote desktop - {self.conn.name} [{mode}]")
        if control:
            self.canvas.setFocus()

    # ---------------------------------------------------------- protocol
    def _got_monitors(self, res):
        mons = res.get("monitors", [])
        self.cb_monitor.blockSignals(True)
        for m in mons:
            self.cb_monitor.addItem(m["label"], m["index"])
        self.cb_monitor.setCurrentIndex(1 if len(mons) > 1 else 0)
        self.cb_monitor.blockSignals(False)
        if res.get("warning"):
            self.statusBar().showMessage(res["warning"], 20000)
        self.canvas.message = ("Waiting for the remote user to accept..."
                               if self._needs_consent() else "Starting...")
        self.canvas.update()
        params = self._params()
        params["control"] = self.act_control.isChecked()
        self.bridge.request(self.conn, "screen.start", params, ok=self._started, err=self._failed, timeout=180)

    def _needs_consent(self) -> bool:
        if self.conn.info.get("agent_platform") == "android":
            return True        # Android always shows its own screen-capture approval dialog
        c = self.conn.info.get("policy", {}).get("consent_for", [])
        return ("control" if self.act_control.isChecked() else "view") in c

    def _params(self) -> dict:
        return {"monitor": self.cb_monitor.currentData() if self.cb_monitor.count() else 1,
                "quality": self.cb_quality.currentData(), "fps": self.cb_fps.currentData(),
                "scale": self.cb_scale.currentData()}

    def _started(self, res):
        if self.closing:
            self.bridge.request(self.conn, "screen.stop", {"session": res["session"]})
            return
        self.sid = res["session"]
        self.canvas.message = ""
        if res.get("warning"):
            self.statusBar().showMessage(res["warning"], 20000)

    def _failed(self, exc):
        self.canvas.message = f"Remote desktop unavailable: {exc}"
        self.canvas.update()
        QMessageBox.warning(self, "Remote desktop", str(exc))

    def _on_event(self, conn, event, data, payload):
        if conn.id != self.conn.id or data.get("session") != self.sid or self.sid is None:
            return
        if event == "screen.frame":
            self.canvas.apply_frame(data, payload)
            if payload:
                self._frames += 1
                self._bytes += len(payload)
                self.bridge.notify(self.conn, "screen.ack", {"session": self.sid, "seq": data.get("seq")})
        elif event == "screen.stopped":
            self.canvas.message = f"Session ended: {data.get('reason', '')}"
            self.sid = None
            self.canvas.update()

    def _on_disconnect(self, conn):
        if conn.id == self.conn.id:
            self.sid = None
            self.canvas.message = "Agent disconnected"
            self.canvas.update()

    def _input(self, kind: str, params: dict):
        if self.sid and self.canvas.control:
            params = dict(params, session=self.sid)
            self.bridge.notify(self.conn, f"input.{kind}", params)

    def _config_changed(self, *_):
        if self.sid:
            self.bridge.notify(self.conn, "screen.config", dict(self._params(), session=self.sid))

    def _toggle_control(self, on: bool):
        if not self.sid:
            self._apply_control_ui(on)
            return
        if on:
            self.statusBar().showMessage("Requesting control...")

        def ok(res):
            self._apply_control_ui(res.get("control", False))
            self.statusBar().clearMessage()

        def err(exc):
            self.act_control.blockSignals(True)
            self.act_control.setChecked(False)
            self.act_control.blockSignals(False)
            self._apply_control_ui(False)
            QMessageBox.warning(self, "Control", str(exc))
        if not on:
            self.canvas.release_all()
        self.bridge.request(self.conn, "screen.set_control", {"session": self.sid, "control": on},
                            ok=ok, err=err, timeout=180)

    def _toggle_fit(self, fit: bool):
        self.scroll.setWidgetResizable(fit)
        self.canvas.set_fit(fit)

    def _refresh(self):
        if self.sid:
            self.bridge.notify(self.conn, "screen.refresh", {"session": self.sid})

    def _screenshot(self):
        if self.canvas.fb is None:
            return
        fn, _ = QFileDialog.getSaveFileName(self, "Save screenshot",
                                            f"{self.conn.name}-{time.strftime('%Y%m%d-%H%M%S')}.png",
                                            "PNG image (*.png)")
        if fn:
            self.canvas.fb.save(fn, "PNG")

    def _clip_send(self):
        text = QGuiApplication.clipboard().text()
        if self.sid:
            self.bridge.request(self.conn, "clipboard.set", {"session": self.sid, "text": text},
                                ok=lambda r: self.statusBar().showMessage("Clipboard sent", 3000),
                                err=lambda e: QMessageBox.warning(self, "Clipboard", str(e)))

    def _clip_get(self):
        if self.sid:
            def ok(res):
                QGuiApplication.clipboard().setText(res.get("text", ""))
                self.statusBar().showMessage("Remote clipboard copied to your clipboard", 3000)
            self.bridge.request(self.conn, "clipboard.get", {"session": self.sid}, ok=ok,
                                err=lambda e: QMessageBox.warning(self, "Clipboard", str(e)))

    def _clip_type(self):
        text = QGuiApplication.clipboard().text()
        if text:
            self._input("text", {"text": text})

    def _update_stats(self):
        if self.canvas.fb is not None:
            mode = "control" if self.canvas.control else "view only"
            self.status.setText(f"{mode} | {self._frames} fps | {self._bytes / 1024:.0f} KB/s | "
                                f"{self.canvas.fb.width()}x{self.canvas.fb.height()}")
        self._frames = self._bytes = 0

    def closeEvent(self, ev):
        self.closing = True
        self.canvas.release_all()
        if self.sid:
            self.bridge.request(self.conn, "screen.stop", {"session": self.sid})
            self.sid = None
        try:
            self.bridge.agent_event.disconnect(self._on_event)
            self.bridge.agent_disconnected.disconnect(self._on_disconnect)
        except (RuntimeError, TypeError):
            pass
        super().closeEvent(ev)
'@

Write-Host "PART 2 of 6: console core + main GUI windows - done" -ForegroundColor Green
