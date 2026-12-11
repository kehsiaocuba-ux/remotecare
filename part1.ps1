# ===== PART 1 of 6: project setup + shared code + agent =====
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

W 'pyproject.toml' @'
[build-system]
requires = ["setuptools>=68"]
build-backend = "setuptools.build_meta"

[project]
name = "remotecare"
version = "0.1.0"
description = "Cross-platform remote administration: GUI console + agents (remote desktop, processes, files, shell)"
readme = "README.md"
requires-python = ">=3.9"
dependencies = ["cryptography>=41", "psutil>=5.9"]

[project.optional-dependencies]
agent = ["mss>=9", "pynput>=1.7", "Pillow>=10"]
console = ["PySide6>=6.5"]
dev = ["pytest>=7", "pyinstaller>=6"]

[project.scripts]
remotecare-agent = "remotecare.agent.__main__:main"

[project.gui-scripts]
remotecare-console = "remotecare.console.__main__:main"

[tool.setuptools.packages.find]
include = ["remotecare*"]
'@

W 'requirements-agent.txt' @'
cryptography>=41
psutil>=5.9
mss>=9
pynput>=1.7
Pillow>=10
'@

W 'requirements-console.txt' @'
cryptography>=41
psutil>=5.9
PySide6>=6.5
'@

W '.gitignore' @'
__pycache__/
*.pyc
build/
dist/
*.spec
.pytest_cache/
*.egg-info/
mobile/android/.gradle/
mobile/android/app/build/
mobile/android/local.properties
mobile/ios/*.xcodeproj
'@

W 'remotecare\__init__.py' @'
"""RemoteCare - cross-platform remote administration (console + agents)."""
__version__ = "0.1.0"
PROTOCOL_VERSION = 1
'@

W 'remotecare\common\__init__.py' ''

W 'remotecare\common\protocol.py' @'
"""Wire protocol shared by console and agents.

Every message is a *frame*:

    +----------------+-----------------+----------------------+-----------------+
    | u32 header_len | u32 payload_len | header (UTF-8 JSON)  | payload (bytes) |
    +----------------+-----------------+----------------------+-----------------+

Integers are big-endian.  The JSON header always has a "t" (type) field:

    challenge  console -> agent   {"nonce", "server_version", "protocol"}
    hello      agent   -> console {"agent_id", "hmac", "info"}
    welcome    console -> agent   {}
    error      either             {"reason"}
    req        console -> agent   {"id", "method", "params"}       (expects res)
    res        agent   -> console {"id", "ok", "result" | "error"}
    ntf        console -> agent   {"method", "params"}             (no reply)
    evt        agent   -> console {"event", "data"}                (no reply)

The binary payload is used for file chunks, screen frames and shell output so
that bulk data never has to be base64-encoded.  See docs/PROTOCOL.md.
"""
from __future__ import annotations

import asyncio
import json
import struct
from typing import Any, Tuple

_HDR = struct.Struct(">II")
MAX_HEADER = 4 * 1024 * 1024
MAX_PAYLOAD = 64 * 1024 * 1024


class ProtocolError(Exception):
    pass


def encode_frame(header: dict, payload: bytes = b"") -> bytes:
    h = json.dumps(header, separators=(",", ":"), default=str).encode("utf-8")
    if len(h) > MAX_HEADER:
        raise ProtocolError("header too large")
    if len(payload) > MAX_PAYLOAD:
        raise ProtocolError("payload too large")
    return _HDR.pack(len(h), len(payload)) + h + payload


async def read_frame(reader: asyncio.StreamReader) -> Tuple[dict, bytes]:
    raw = await reader.readexactly(_HDR.size)
    hlen, plen = _HDR.unpack(raw)
    if hlen == 0 or hlen > MAX_HEADER or plen > MAX_PAYLOAD:
        raise ProtocolError(f"invalid frame sizes ({hlen}, {plen})")
    header = json.loads((await reader.readexactly(hlen)).decode("utf-8"))
    if not isinstance(header, dict) or "t" not in header:
        raise ProtocolError("malformed header")
    payload = await reader.readexactly(plen) if plen else b""
    return header, payload


class FrameWriter:
    """Serialises writes from many coroutines onto one stream."""

    def __init__(self, writer: asyncio.StreamWriter):
        self._writer = writer
        self._lock = asyncio.Lock()

    async def send(self, header: dict, payload: bytes = b"") -> None:
        data = encode_frame(header, payload)
        async with self._lock:
            self._writer.write(data)
            await self._writer.drain()

    def buffered(self) -> int:
        t = self._writer.transport
        return t.get_write_buffer_size() if t else 0

    async def close(self) -> None:
        try:
            self._writer.close()
            await asyncio.wait_for(self._writer.wait_closed(), 3)
        except Exception:
            pass


class RemoteError(Exception):
    """Raised on the console when an agent answers a request with ok=false."""


def jsonable(obj: Any) -> Any:
    return json.loads(json.dumps(obj, default=str))
'@

W 'remotecare\common\security.py' @'
"""TLS certificates, fingerprint pinning and HMAC challenge/response."""
from __future__ import annotations

import datetime
import hashlib
import hmac
import os
import secrets
import ssl
from pathlib import Path


def generate_self_signed(cert_path: Path, key_path: Path, common_name: str = "RemoteCare Console") -> None:
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.x509.oid import NameOID

    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, common_name)])
    now = datetime.datetime.now(datetime.timezone.utc)
    cert = (
        x509.CertificateBuilder()
        .subject_name(name)
        .issuer_name(name)
        .public_key(key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - datetime.timedelta(days=1))
        .not_valid_after(now + datetime.timedelta(days=3650 * 2))
        .sign(key, hashes.SHA256())
    )
    key_path.parent.mkdir(parents=True, exist_ok=True)
    key_path.write_bytes(
        key.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        )
    )
    try:
        os.chmod(key_path, 0o600)
    except OSError:
        pass
    cert_path.write_bytes(cert.public_bytes(serialization.Encoding.PEM))


def cert_fingerprint_from_pem(cert_path: Path) -> str:
    der = ssl.PEM_cert_to_DER_cert(cert_path.read_text())
    return fingerprint(der)


def fingerprint(der: bytes) -> str:
    """SHA-256 of the DER certificate as uppercase hex pairs joined by ':'."""
    d = hashlib.sha256(der).hexdigest().upper()
    return ":".join(d[i:i + 2] for i in range(0, len(d), 2))


def normalize_fingerprint(fp: str) -> str:
    h = "".join(c for c in fp.upper() if c in "0123456789ABCDEF")
    return ":".join(h[i:i + 2] for i in range(0, len(h), 2))


def server_ssl_context(cert_path: Path, key_path: Path) -> ssl.SSLContext:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(str(cert_path), str(key_path))
    return ctx


def client_ssl_context() -> ssl.SSLContext:
    # Certificate validation is done by *pinning* the console's fingerprint
    # right after the handshake (see verify_pinned).  This is stronger than a
    # CA check for a self-hosted deployment: only *your* console is accepted.
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    return ctx


def verify_pinned(ssl_object: ssl.SSLObject, expected_fp: str) -> bool:
    der = ssl_object.getpeercert(binary_form=True)
    if not der:
        return False
    return hmac.compare_digest(fingerprint(der), normalize_fingerprint(expected_fp))


def new_secret() -> str:
    return secrets.token_urlsafe(24)


def new_nonce() -> str:
    return secrets.token_hex(32)


def auth_hmac(secret: str, nonce: str, agent_id: str) -> str:
    return hmac.new(secret.encode(), (nonce + agent_id).encode(), hashlib.sha256).hexdigest()


def check_hmac(secret: str, nonce: str, agent_id: str, mac: str) -> bool:
    return hmac.compare_digest(auth_hmac(secret, nonce, agent_id), str(mac))
'@

W 'remotecare\common\enroll.py' @'
"""Enrollment codes: one copy-pasteable string holding everything an agent needs."""
from __future__ import annotations

import base64
import json


def make_code(server: str, fingerprint: str, secret: str, consent=None, group: str = "") -> str:
    d = {"v": 1, "s": server, "f": fingerprint, "k": secret}
    if consent is not None:
        d["c"] = list(consent)
    if group:
        d["g"] = group
    raw = json.dumps(d, separators=(",", ":")).encode()
    return "RC1-" + base64.urlsafe_b64encode(raw).decode().rstrip("=")


def parse_code(code: str) -> dict:
    code = code.strip()
    if not code.startswith("RC1-"):
        raise ValueError("not a RemoteCare enrollment code")
    b = code[4:]
    raw = base64.urlsafe_b64decode(b + "=" * (-len(b) % 4))
    d = json.loads(raw)
    return {"server": d["s"], "fingerprint": d["f"], "secret": d["k"], "consent_for": d.get("c"),
            "group": d.get("g", "")}
'@

W 'remotecare\agent\__init__.py' ''

W 'remotecare\agent\__main__.py' @'
"""RemoteCare agent.

    python -m remotecare.agent --config agent.json
    python -m remotecare.agent --server console.example.com:47900 \
        --fingerprint AB:CD:... --secret XXXXX [--save agent.json]
"""
from __future__ import annotations

import argparse
import asyncio
import logging
import signal
import sys
from pathlib import Path

from .. import __version__
from .config import CONSENT_FEATURES, AgentConfig, default_state_dir


def _set_dpi_awareness() -> None:
    """Windows: make screen capture and mouse coordinates use real pixels."""
    if sys.platform != "win32":
        return
    try:
        import ctypes
        ctypes.windll.user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))  # per-monitor v2
    except Exception:  # noqa: BLE001
        try:
            import ctypes
            ctypes.windll.shcore.SetProcessDpiAwareness(2)
        except Exception:  # noqa: BLE001
            pass


def parse_args(argv=None):
    ap = argparse.ArgumentParser(prog="remotecare-agent", description="RemoteCare agent " + __version__)
    ap.add_argument("--config", "-c", type=Path, help="agent JSON config file")
    ap.add_argument("--enroll", help="enrollment code (RC1-...) generated by the console")
    ap.add_argument("--server", help="console address host:port")
    ap.add_argument("--fingerprint", help="console certificate SHA-256 fingerprint")
    ap.add_argument("--secret", help="enrollment secret")
    ap.add_argument("--name", help="display name for this computer")
    ap.add_argument("--group", help="group/customer name shown in the console")
    ap.add_argument("--consent", help="comma separated features that need the local user's approval "
                                      f"({','.join(CONSENT_FEATURES)}) or 'none' for unattended access")
    ap.add_argument("--save", type=Path, help="write the resulting config to this file and continue")
    ap.add_argument("--no-run", action="store_true", help="with --save: only write the config, then exit")
    ap.add_argument("--log", help="log file")
    ap.add_argument("-v", "--verbose", action="store_true")
    return ap.parse_args(argv)


def build_config(args) -> AgentConfig:
    state = default_state_dir()
    cfg_path = args.config
    if cfg_path is None and (state / "agent.json").exists():
        cfg_path = state / "agent.json"
    cfg = AgentConfig.load(cfg_path) if cfg_path else AgentConfig()
    if args.enroll:
        from ..common.enroll import parse_code
        e = parse_code(args.enroll)
        cfg.server, cfg.fingerprint, cfg.secret = e["server"], e["fingerprint"], e["secret"]
        if e.get("consent_for") is not None:
            cfg.policy.consent_for = e["consent_for"]
        if e.get("group"):
            cfg.group = e["group"]
    for attr in ("server", "fingerprint", "secret", "name", "group"):
        v = getattr(args, attr)
        if v:
            setattr(cfg, attr, v)
    if args.consent:
        c = args.consent.strip().lower()
        cfg.policy.consent_for = [] if c == "none" else [x.strip() for x in c.split(",") if x.strip() in CONSENT_FEATURES]
    missing = [a for a in ("server", "fingerprint", "secret") if not getattr(cfg, a)]
    if missing:
        raise SystemExit(f"missing configuration: {', '.join(missing)} (use --config or command line options)")
    cfg.ensure_identity(state)
    if args.save:
        cfg.save(args.save)
    return cfg


def main(argv=None) -> None:
    args = parse_args(argv)
    handlers = [logging.StreamHandler()]
    if args.log:
        handlers.append(logging.FileHandler(args.log, encoding="utf-8"))
    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO,
                        format="%(asctime)s %(levelname)s %(name)s: %(message)s", handlers=handlers)
    _set_dpi_awareness()
    cfg = build_config(args)
    if args.no_run:
        print(f"configuration saved to {args.save}" if args.save else "nothing to do (use --save)")
        return

    from .core import Agent

    async def runner():
        agent = Agent(cfg)
        loop = asyncio.get_running_loop()
        for sig in (signal.SIGINT, signal.SIGTERM):
            try:
                loop.add_signal_handler(sig, agent.stop)
            except (NotImplementedError, RuntimeError):
                pass
        logging.getLogger("agent").info("RemoteCare agent %s (id %s, name %s)", __version__, cfg.agent_id, cfg.name)
        await agent.run_forever()

    try:
        asyncio.run(runner())
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
'@

W 'remotecare\agent\config.py' @'
"""Agent configuration (JSON file + CLI overrides)."""
from __future__ import annotations

import json
import os
import platform
import sys
import uuid
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import List

CONSENT_FEATURES = ("view", "control", "shell", "files", "processes")


def default_state_dir() -> Path:
    if sys.platform == "win32":
        base = Path(os.environ.get("LOCALAPPDATA", Path.home() / "AppData" / "Local"))
        return base / "RemoteCare" / "agent"
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Application Support" / "RemoteCare" / "agent"
    return Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config")) / "remotecare-agent"


@dataclass
class Policy:
    """What this machine allows the console to do.  Enforced on the agent side,
    so a compromised or misconfigured console cannot exceed it."""
    allow_processes: bool = True
    allow_files: bool = True
    allow_shell: bool = True
    allow_view: bool = True
    allow_control: bool = True
    # Features that need the local user's explicit "Allow" click each time.
    # Use [] for unattended machines (servers, kiosks).
    consent_for: List[str] = field(default_factory=lambda: ["view", "control"])
    consent_timeout: int = 30
    # What to do when consent is required but nobody can be asked
    # (no desktop session / no dialog tool): "deny" or "allow".
    consent_fallback: str = "deny"
    notify_user: bool = True


@dataclass
class AgentConfig:
    server: str = ""                  # host:port of the console
    fingerprint: str = ""             # pinned SHA-256 fingerprint of the console cert
    secret: str = ""                  # enrollment secret
    name: str = ""                    # display name (default: hostname)
    group: str = ""                   # optional grouping shown in the console
    agent_id: str = ""
    state_dir: str = ""               # where agent_id / identity token live (default: per-user dir)
    reconnect_min: float = 2.0
    reconnect_max: float = 60.0
    policy: Policy = field(default_factory=Policy)

    @property
    def host_port(self):
        host, _, port = self.server.rpartition(":")
        if not host:
            return self.server, 47900
        return host.strip("[]"), int(port)

    @classmethod
    def load(cls, path: Path) -> "AgentConfig":
        data = json.loads(Path(path).read_text(encoding="utf-8"))
        pol = Policy(**{k: v for k, v in data.pop("policy", {}).items() if k in Policy.__dataclass_fields__})
        cfg = cls(**{k: v for k, v in data.items() if k in cls.__dataclass_fields__})
        cfg.policy = pol
        return cfg

    def save(self, path: Path) -> None:
        path = Path(path)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(asdict(self), indent=2), encoding="utf-8")
        try:
            os.chmod(path, 0o600)
        except OSError:
            pass

    @property
    def state_path(self) -> Path:
        return Path(self.state_dir) if self.state_dir else default_state_dir()

    def load_token(self) -> str:
        f = self.state_path / "agent_token"
        return f.read_text().strip() if f.exists() else ""

    def save_token(self, token: str) -> None:
        d = self.state_path
        d.mkdir(parents=True, exist_ok=True)
        f = d / "agent_token"
        f.write_text(token)
        try:
            os.chmod(f, 0o600)
        except OSError:
            pass

    def ensure_identity(self, state_dir: Path) -> None:
        """Persist a stable agent id so the console recognises the machine."""
        if not self.state_dir:
            self.state_dir = str(state_dir)
        if self.agent_id:
            return
        id_file = state_dir / "agent_id"
        if id_file.exists():
            self.agent_id = id_file.read_text().strip()
        else:
            self.agent_id = str(uuid.uuid4())
            state_dir.mkdir(parents=True, exist_ok=True)
            id_file.write_text(self.agent_id)
        if not self.name:
            self.name = platform.node()
'@

W 'remotecare\agent\consent.py' @'
"""Ask the local user for permission / notify them, using native dialogs.

No GUI toolkit is required on the agent: we use whatever the OS provides
(PowerShell/WScript on Windows, osascript on macOS, zenity/kdialog on Linux),
with tkinter as an extra fallback.
"""
from __future__ import annotations

import logging
import os
import shutil
import subprocess
import sys
from typing import Optional

log = logging.getLogger("agent.consent")

# Tests / headless deployments can force an answer: REMOTECARE_CONSENT=allow|deny
_FORCED = os.environ.get("REMOTECARE_CONSENT", "").lower()


def _run(cmd, timeout) -> Optional[int]:
    try:
        p = subprocess.run(cmd, timeout=timeout + 5, capture_output=True, text=True)
        return p.returncode if p.returncode is not None else None
    except subprocess.TimeoutExpired:
        return 1
    except Exception as e:  # noqa: BLE001
        log.debug("dialog command failed: %s", e)
        return None


def _ps_quote(s: str) -> str:
    return "'" + s.replace("'", "''") + "'"


def _as_quote(s: str) -> str:
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def ask(title: str, message: str, timeout: int = 30) -> Optional[bool]:
    """Returns True (allowed), False (denied / timed out) or None (cannot ask)."""
    if _FORCED in ("allow", "deny"):
        return _FORCED == "allow"
    if sys.platform == "win32":
        # WScript.Shell.Popup supports a timeout; 4=Yes/No, 32=question, 4096=system modal
        script = (f"$r=(New-Object -ComObject WScript.Shell).Popup({_ps_quote(message)},{int(timeout)},"
                  f"{_ps_quote(title)},4+32+4096); exit ([int]($r -ne 6))")
        rc = _run(["powershell", "-NoProfile", "-NonInteractive", "-Command", script], timeout)
        return None if rc is None else rc == 0
    if sys.platform == "darwin":
        script = (f"display dialog {_as_quote(message)} with title {_as_quote(title)} "
                  f'buttons {{"Deny", "Allow"}} default button "Deny" giving up after {int(timeout)}\n'
                  'if gave up of result then error number -128\n'
                  'if button returned of result is not "Allow" then error number -128')
        rc = _run(["osascript", "-e", script], timeout)
        return None if rc is None else rc == 0
    # Linux / BSD
    if os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY"):
        if shutil.which("zenity"):
            rc = _run(["zenity", "--question", "--title", title, "--text", message,
                       "--ok-label", "Allow", "--cancel-label", "Deny", f"--timeout={int(timeout)}"], timeout)
            return None if rc is None else rc == 0
        if shutil.which("kdialog"):
            rc = _run(["timeout", str(int(timeout)), "kdialog", "--title", title, "--yesno", message], timeout)
            return None if rc is None else rc == 0
    return _ask_tk(title, message, timeout)


def _ask_tk(title: str, message: str, timeout: int) -> Optional[bool]:
    code = (
        "import sys,tkinter as tk\n"
        "from tkinter import messagebox\n"
        "r=tk.Tk();r.withdraw();r.attributes('-topmost',True)\n"
        f"r.after({int(timeout) * 1000}, lambda: sys.exit(1))\n"
        "sys.exit(0 if messagebox.askyesno(sys.argv[1], sys.argv[2], parent=r) else 1)\n"
    )
    try:
        import tkinter  # noqa: F401  (availability check)
    except Exception:
        return None
    rc = _run([sys.executable, "-c", code, title, message], timeout)
    return None if rc is None else rc == 0


def notify(title: str, message: str) -> None:
    """Best-effort, non-blocking desktop notification."""
    if _FORCED:
        log.info("notify: %s - %s", title, message)
        return
    try:
        if sys.platform == "win32":
            script = ("Add-Type -AssemblyName System.Windows.Forms;"
                      "$n=New-Object System.Windows.Forms.NotifyIcon;"
                      "$n.Icon=[System.Drawing.SystemIcons]::Information;$n.Visible=$true;"
                      f"$n.ShowBalloonTip(6000,{_ps_quote(title)},{_ps_quote(message)},'Info');"
                      "Start-Sleep 7;$n.Dispose()")
            subprocess.Popen(["powershell", "-NoProfile", "-WindowStyle", "Hidden", "-Command", script],
                             creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        elif sys.platform == "darwin":
            subprocess.Popen(["osascript", "-e",
                              f"display notification {_as_quote(message)} with title {_as_quote(title)}"])
        elif shutil.which("notify-send"):
            subprocess.Popen(["notify-send", "-a", "RemoteCare", title, message])
        else:
            log.info("notify: %s - %s", title, message)
    except Exception as e:  # noqa: BLE001
        log.debug("notify failed: %s", e)
'@

W 'remotecare\agent\core.py' @'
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
'@

W 'remotecare\agent\handlers\__init__.py' @'
"""Feature handlers.  Each module exposes register(agent)."""


def register_all(agent) -> None:
    from . import files, processes, screen, shell, system
    for mod in (system, processes, files, shell, screen):
        mod.register(agent)
'@

W 'remotecare\agent\handlers\system.py' @'
"""System information."""
from __future__ import annotations

import asyncio
import os
import platform
import socket
import sys
import time

import psutil

from ... import __version__


def quick_status() -> dict:
    vm = psutil.virtual_memory()
    try:
        users = sorted({u.name for u in psutil.users()})
    except Exception:  # noqa: BLE001
        users = []
    return {
        "cpu": psutil.cpu_percent(interval=None),
        "mem": vm.percent,
        "uptime": int(time.time() - psutil.boot_time()),
        "users": users,
    }


def full_info() -> dict:
    vm = psutil.virtual_memory()
    sw = psutil.swap_memory()
    disks = []
    for p in psutil.disk_partitions(all=False):
        try:
            u = psutil.disk_usage(p.mountpoint)
            disks.append({"device": p.device, "mount": p.mountpoint, "fstype": p.fstype,
                          "total": u.total, "used": u.used, "free": u.free, "percent": u.percent})
        except Exception:  # noqa: BLE001
            continue
    nics = []
    stats = psutil.net_if_stats()
    for name, addrs in psutil.net_if_addrs().items():
        nics.append({
            "name": name,
            "up": bool(stats.get(name).isup) if name in stats else None,
            "addresses": [a.address for a in addrs if a.family in (socket.AF_INET, socket.AF_INET6)],
            "mac": next((a.address for a in addrs if a.family == psutil.AF_LINK), ""),
        })
    try:
        users = [{"name": u.name, "terminal": u.terminal, "host": u.host, "started": u.started}
                 for u in psutil.users()]
    except Exception:  # noqa: BLE001
        users = []
    freq = None
    try:
        f = psutil.cpu_freq()
        freq = f.current if f else None
    except Exception:  # noqa: BLE001
        pass
    battery = None
    try:
        b = psutil.sensors_battery()
        if b:
            battery = {"percent": b.percent, "plugged": b.power_plugged}
    except Exception:  # noqa: BLE001
        pass
    return {
        "hostname": socket.gethostname(),
        "platform": platform.platform(),
        "system": platform.system(),
        "release": platform.release(),
        "version": platform.version(),
        "machine": platform.machine(),
        "processor": platform.processor() or platform.machine(),
        "cpu_logical": psutil.cpu_count(),
        "cpu_physical": psutil.cpu_count(logical=False),
        "cpu_freq_mhz": freq,
        "cpu_percent": psutil.cpu_percent(interval=0.2),
        "mem_total": vm.total, "mem_used": vm.total - vm.available, "mem_percent": vm.percent,
        "swap_total": sw.total, "swap_used": sw.used,
        "boot_time": psutil.boot_time(),
        "disks": disks,
        "network": nics,
        "users": users,
        "battery": battery,
        "python": sys.version.split()[0],
        "agent_version": __version__,
        "agent_pid": os.getpid(),
    }


def register(agent) -> None:
    @agent.method("sys.info", capability="sysinfo")
    async def sys_info(session, params, payload):
        return await asyncio.to_thread(full_info)

    @agent.method("agent.ping")
    async def ping(session, params, payload):
        return {"time": time.time()}
'@

W 'remotecare\agent\handlers\processes.py' @'
"""Process management."""
from __future__ import annotations

import asyncio
import os
import shlex
import subprocess
import sys

import psutil

_ATTRS = ["pid", "ppid", "name", "username", "cpu_percent", "memory_info", "memory_percent",
          "status", "create_time", "exe", "cmdline", "num_threads", "nice"]

if sys.platform == "win32":
    PRIORITIES = {
        "idle": psutil.IDLE_PRIORITY_CLASS,
        "below_normal": psutil.BELOW_NORMAL_PRIORITY_CLASS,
        "normal": psutil.NORMAL_PRIORITY_CLASS,
        "above_normal": psutil.ABOVE_NORMAL_PRIORITY_CLASS,
        "high": psutil.HIGH_PRIORITY_CLASS,
        "realtime": psutil.REALTIME_PRIORITY_CLASS,
    }
else:
    PRIORITIES = {"idle": 19, "below_normal": 10, "normal": 0, "above_normal": -5, "high": -10, "realtime": -20}


def list_processes() -> dict:
    ncpu = psutil.cpu_count() or 1
    out = []
    for p in psutil.process_iter(_ATTRS, ad_value=None):   # psutil caches Process objects -> cpu% works
        i = p.info
        mem = i.get("memory_info")
        cmd = i.get("cmdline") or []
        out.append({
            "pid": i["pid"], "ppid": i.get("ppid"),
            "name": i.get("name") or "",
            "user": i.get("username") or "",
            "cpu": round((i.get("cpu_percent") or 0.0) / ncpu, 1),
            "rss": mem.rss if mem else 0,
            "mem": round(i.get("memory_percent") or 0.0, 2),
            "status": i.get("status") or "",
            "started": i.get("create_time"),
            "exe": i.get("exe") or "",
            "cmdline": subprocess.list2cmdline(cmd) if sys.platform == "win32" else shlex.join(cmd),
            "threads": i.get("num_threads"),
            "nice": i.get("nice") if isinstance(i.get("nice"), int) else None,
        })
    return {"processes": out, "cpu_count": ncpu, "self_pid": os.getpid()}


def details(pid: int) -> dict:
    p = psutil.Process(pid)
    d: dict = {"pid": pid}

    def grab(key, fn):
        try:
            d[key] = fn()
        except Exception as e:  # noqa: BLE001
            d[key] = f"<{type(e).__name__}>"

    with p.oneshot():
        grab("name", p.name)
        grab("exe", p.exe)
        grab("cmdline", p.cmdline)
        grab("cwd", p.cwd)
        grab("user", p.username)
        grab("status", p.status)
        grab("started", p.create_time)
        grab("ppid", p.ppid)
        grab("threads", p.num_threads)
        grab("memory", lambda: p.memory_info()._asdict())
        grab("cpu_times", lambda: p.cpu_times()._asdict())
        grab("children", lambda: [c.pid for c in p.children()])
        grab("open_files", lambda: [f.path for f in p.open_files()][:500])
        grab("connections", lambda: [
            {"family": str(c.family), "type": str(c.type),
             "laddr": f"{c.laddr.ip}:{c.laddr.port}" if c.laddr else "",
             "raddr": f"{c.raddr.ip}:{c.raddr.port}" if c.raddr else "",
             "status": c.status}
            for c in (p.net_connections() if hasattr(p, "net_connections") else p.connections())][:500])
        grab("environ", lambda: dict(list(p.environ().items())[:300]))
    return d


def kill(pid: int, force: bool, tree: bool) -> dict:
    if pid == os.getpid():
        raise ValueError("refusing to kill the agent itself (use the agent service instead)")
    root = psutil.Process(pid)
    procs = (root.children(recursive=True) if tree else []) + [root]
    for p in procs:
        try:
            p.kill() if force else p.terminate()
        except psutil.NoSuchProcess:
            pass
    _, alive = psutil.wait_procs(procs, timeout=3)
    return {"killed": [p.pid for p in procs if p not in alive], "alive": [p.pid for p in alive]}


def start(command: str, cwd: str | None, hidden: bool) -> dict:
    kwargs: dict = {"shell": True, "cwd": cwd or None, "stdin": subprocess.DEVNULL,
                    "stdout": subprocess.DEVNULL, "stderr": subprocess.DEVNULL}
    if sys.platform == "win32":
        flags = subprocess.CREATE_NEW_PROCESS_GROUP
        if hidden:
            flags |= subprocess.CREATE_NO_WINDOW
        kwargs["creationflags"] = flags
    else:
        kwargs["start_new_session"] = True
    p = subprocess.Popen(command, **kwargs)
    return {"pid": p.pid}


def register(agent) -> None:
    async def guard(session, params):
        await session.require("processes", params.get("operator", "administrator"))

    @agent.method("proc.list", capability="processes")
    async def proc_list(session, params, payload):
        await guard(session, params)
        return await asyncio.to_thread(list_processes)

    @agent.method("proc.details")
    async def proc_details(session, params, payload):
        await guard(session, params)
        return await asyncio.to_thread(details, int(params["pid"]))

    @agent.method("proc.kill")
    async def proc_kill(session, params, payload):
        await guard(session, params)
        return await asyncio.to_thread(kill, int(params["pid"]), bool(params.get("force")), bool(params.get("tree")))

    @agent.method("proc.suspend")
    async def proc_suspend(session, params, payload):
        await guard(session, params)
        await asyncio.to_thread(psutil.Process(int(params["pid"])).suspend)
        return {}

    @agent.method("proc.resume")
    async def proc_resume(session, params, payload):
        await guard(session, params)
        await asyncio.to_thread(psutil.Process(int(params["pid"])).resume)
        return {}

    @agent.method("proc.priority")
    async def proc_priority(session, params, payload):
        await guard(session, params)
        level = params["level"]
        if level not in PRIORITIES:
            raise ValueError(f"unknown priority '{level}', use one of {list(PRIORITIES)}")
        await asyncio.to_thread(psutil.Process(int(params["pid"])).nice, PRIORITIES[level])
        return {}

    @agent.method("proc.start")
    async def proc_start(session, params, payload):
        await guard(session, params)
        return await asyncio.to_thread(start, params["command"], params.get("cwd"), bool(params.get("hidden")))
'@

W 'remotecare\agent\handlers\files.py' @'
"""File-system management (browse, transfer, delete, rename...)."""
from __future__ import annotations

import asyncio
import hashlib
import os
import shutil
import stat
import sys
from pathlib import Path

import psutil

MAX_CHUNK = 4 * 1024 * 1024
MAX_WALK = 200_000


def _expand(path: str) -> str:
    if not path:
        raise ValueError("empty path")
    return os.path.abspath(os.path.expanduser(path))


def _entry(path: str, name: str) -> dict:
    full = os.path.join(path, name)
    try:
        st = os.lstat(full)
        is_link = stat.S_ISLNK(st.st_mode)
        if is_link:
            try:
                st = os.stat(full)
            except OSError:
                pass
        hidden = name.startswith(".")
        attrs = getattr(st, "st_file_attributes", 0)
        if attrs and attrs & 2:  # FILE_ATTRIBUTE_HIDDEN
            hidden = True
        return {"name": name, "dir": stat.S_ISDIR(st.st_mode), "size": st.st_size, "mtime": st.st_mtime,
                "mode": stat.filemode(st.st_mode), "link": is_link, "hidden": hidden}
    except OSError as e:
        return {"name": name, "dir": False, "size": 0, "mtime": 0, "mode": "?", "link": False,
                "hidden": name.startswith("."), "error": str(e)}


def roots() -> dict:
    out = []
    if sys.platform == "win32":
        for p in psutil.disk_partitions(all=False):
            out.append({"path": p.mountpoint, "label": f"{p.mountpoint} ({p.fstype or p.opts})"})
    else:
        out.append({"path": "/", "label": "/"})
        for p in psutil.disk_partitions(all=False):
            if p.mountpoint != "/" and not p.mountpoint.startswith(("/snap", "/boot/efi", "/System/Volumes")):
                out.append({"path": p.mountpoint, "label": p.mountpoint})
    home = str(Path.home())
    out.insert(0, {"path": home, "label": f"Home ({home})"})
    return {"roots": out, "home": home, "sep": os.sep}


def list_dir(path: str) -> dict:
    path = _expand(path)
    names = os.listdir(path)
    entries = [_entry(path, n) for n in names]
    entries.sort(key=lambda e: (not e["dir"], e["name"].lower()))
    parent = os.path.dirname(path.rstrip("\\/")) or path
    if sys.platform == "win32" and len(path) <= 3:
        parent = path
    return {"path": path, "parent": parent, "entries": entries}


def read_chunk(path: str, offset: int, length: int):
    path = _expand(path)
    length = max(0, min(int(length), MAX_CHUNK))
    with open(path, "rb") as f:
        size = os.fstat(f.fileno()).st_size
        f.seek(offset)
        data = f.read(length)
    return {"size": size, "offset": offset, "eof": offset + len(data) >= size}, data


def write_chunk(path: str, offset: int, data: bytes, truncate: bool, mtime) -> dict:
    path = _expand(path)
    if truncate and offset == 0:
        os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
        mode = "wb"
    else:
        mode = "r+b"
    with open(path, mode) as f:
        f.seek(offset)
        f.write(data)
    if mtime:
        os.utime(path, (float(mtime), float(mtime)))
    return {"written": len(data)}


def walk(path: str) -> dict:
    """Recursive listing used for folder downloads."""
    path = _expand(path)
    files, dirs = [], []
    for root, dnames, fnames in os.walk(path):
        rel_root = os.path.relpath(root, path)
        for d in dnames:
            dirs.append(os.path.normpath(os.path.join(rel_root, d)).replace(os.sep, "/"))
        for n in fnames:
            full = os.path.join(root, n)
            try:
                size = os.path.getsize(full)
            except OSError:
                continue
            files.append({"rel": os.path.normpath(os.path.join(rel_root, n)).replace(os.sep, "/"), "size": size})
            if len(files) > MAX_WALK:
                raise ValueError("too many files to transfer as a folder")
    return {"path": path, "files": files, "dirs": dirs}


def delete(path: str, recursive: bool) -> dict:
    path = _expand(path)
    if os.path.isdir(path) and not os.path.islink(path):
        if recursive:
            shutil.rmtree(path)
        else:
            os.rmdir(path)
    else:
        os.remove(path)
    return {}


def file_hash(path: str) -> dict:
    h = hashlib.sha256()
    with open(_expand(path), "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return {"sha256": h.hexdigest()}


def register(agent) -> None:
    async def guard(session, params):
        await session.require("files", params.get("operator", "administrator"))

    def simple(name, fn, capability=None):
        @agent.method(name, capability=capability)
        async def _h(session, params, payload):
            await guard(session, params)
            return await asyncio.to_thread(fn, params)

    simple("fs.roots", lambda p: roots(), capability="files")
    simple("fs.list", lambda p: list_dir(p["path"]))
    simple("fs.stat", lambda p: _entry(*os.path.split(_expand(p["path"]))))
    simple("fs.walk", lambda p: walk(p["path"]))
    simple("fs.mkdir", lambda p: (os.makedirs(_expand(p["path"]), exist_ok=True), {})[1])
    simple("fs.delete", lambda p: delete(p["path"], bool(p.get("recursive"))))
    simple("fs.rename", lambda p: (shutil.move(_expand(p["src"]), _expand(p["dst"])), {})[1])
    simple("fs.hash", lambda p: file_hash(p["path"]))

    @agent.method("fs.read")
    async def fs_read(session, params, payload):
        await guard(session, params)
        return await asyncio.to_thread(read_chunk, params["path"], int(params.get("offset", 0)),
                                       int(params.get("length", 512 * 1024)))

    @agent.method("fs.write")
    async def fs_write(session, params, payload):
        await guard(session, params)
        return await asyncio.to_thread(write_chunk, params["path"], int(params.get("offset", 0)), payload,
                                       bool(params.get("truncate")), params.get("mtime"))
'@

W 'remotecare\agent\handlers\shell.py' @'
"""Interactive remote command shell (PTY on Unix, pipes on Windows)."""
from __future__ import annotations

import codecs
import logging
import os
import subprocess
import sys
import threading
import uuid

log = logging.getLogger("agent.shell")


def _default_shell() -> list:
    if sys.platform == "win32":
        return [os.environ.get("COMSPEC", "cmd.exe")]
    sh = os.environ.get("SHELL") or ("/bin/bash" if os.path.exists("/bin/bash") else "/bin/sh")
    return [sh, "-i"]


def _windows_encoding() -> str:
    try:
        import ctypes
        return f"cp{ctypes.windll.kernel32.GetOEMCP()}"
    except Exception:  # noqa: BLE001
        return "utf-8"


class ShellSession:
    def __init__(self, session, sid: str, shell: str | None, cols: int, rows: int):
        self.session = session
        self.sid = sid
        self.closed = False
        argv = [shell] if shell else _default_shell()
        env = dict(os.environ)
        if sys.platform == "win32":
            self.encoding = _windows_encoding()
            self.proc = subprocess.Popen(
                argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                cwd=os.path.expanduser("~"), env=env,
                creationflags=subprocess.CREATE_NO_WINDOW | subprocess.CREATE_NEW_PROCESS_GROUP)
            self._out = self.proc.stdout
            self._in = self.proc.stdin
            self.master = None
        else:
            import pty
            import struct
            import fcntl
            import termios
            self.encoding = "utf-8"
            env.update({"TERM": "dumb", "PAGER": "cat", "GIT_PAGER": "cat", "COLUMNS": str(cols), "LINES": str(rows)})
            master, slave = pty.openpty()
            try:
                fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
            except OSError:
                pass
            self.proc = subprocess.Popen(argv, stdin=slave, stdout=slave, stderr=slave,
                                         cwd=os.path.expanduser("~"), env=env, start_new_session=True,
                                         close_fds=True)
            os.close(slave)
            self.master = master
        self._decoder = codecs.getincrementaldecoder(self.encoding)(errors="replace")
        self._thread = threading.Thread(target=self._reader, daemon=True, name=f"shell-{sid}")
        self._thread.start()

    def _read(self) -> bytes:
        if self.master is not None:
            try:
                return os.read(self.master, 65536)
            except OSError:
                return b""
        return self._out.read1(65536) if hasattr(self._out, "read1") else self._out.read(1)

    def _reader(self) -> None:
        while True:
            data = self._read()
            if not data:
                break
            text = self._decoder.decode(data)
            if text:
                fut = self.session.send_event_threadsafe("shell.output", {"session": self.sid}, text.encode("utf-8"))
                if fut is None:
                    break
                try:
                    fut.result(timeout=30)     # back-pressure: don't outrun the network
                except Exception:  # noqa: BLE001
                    break
        code = self.proc.wait()
        self.session.send_event_threadsafe("shell.exit", {"session": self.sid, "code": code})
        self.session.resources.pop(f"shell:{self.sid}", None)

    def write(self, data: bytes) -> None:
        if self.master is not None:
            os.write(self.master, data)
        else:
            text = data.decode("utf-8", errors="replace").replace("\r\n", "\n").replace("\n", "\r\n")
            self._in.write(text.encode(self.encoding, errors="replace"))
            self._in.flush()

    def interrupt(self) -> None:
        if self.master is not None:
            os.write(self.master, b"\x03")
        else:
            import signal
            try:
                os.kill(self.proc.pid, signal.CTRL_BREAK_EVENT)
            except Exception:  # noqa: BLE001
                pass

    def resize(self, cols: int, rows: int) -> None:
        if self.master is not None:
            import fcntl
            import struct
            import termios
            try:
                fcntl.ioctl(self.master, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
            except OSError:
                pass

    def close(self) -> None:
        if self.closed:
            return
        self.closed = True
        try:
            if sys.platform == "win32":
                subprocess.run(["taskkill", "/F", "/T", "/PID", str(self.proc.pid)], capture_output=True)
            else:
                import signal
                try:
                    os.killpg(self.proc.pid, signal.SIGHUP)
                except ProcessLookupError:
                    pass
                try:
                    self.proc.wait(2)
                except subprocess.TimeoutExpired:
                    os.killpg(self.proc.pid, signal.SIGKILL)
        except Exception:  # noqa: BLE001
            log.debug("shell close", exc_info=True)
        if self.master is not None:
            try:
                os.close(self.master)
            except OSError:
                pass


def register(agent) -> None:
    def get(session, params) -> ShellSession:
        sh = session.resources.get(f"shell:{params.get('session')}")
        if sh is None:
            raise ValueError("no such shell session")
        return sh

    @agent.method("shell.open", capability="shell")
    async def shell_open(session, params, payload):
        await session.require("shell", params.get("operator", "administrator"))
        sid = uuid.uuid4().hex[:12]
        sh = ShellSession(session, sid, params.get("shell"), int(params.get("cols", 120)), int(params.get("rows", 40)))
        session.resources[f"shell:{sid}"] = sh
        return {"session": sid, "pid": sh.proc.pid, "encoding": sh.encoding}

    @agent.method("shell.close")
    async def shell_close(session, params, payload):
        sh = session.resources.pop(f"shell:{params.get('session')}", None)
        if sh:
            sh.close()
        return {}

    @agent.notification("shell.input")
    async def shell_input(session, params, payload):
        get(session, params).write(payload)

    @agent.notification("shell.interrupt")
    async def shell_interrupt(session, params, payload):
        get(session, params).interrupt()

    @agent.notification("shell.resize")
    async def shell_resize(session, params, payload):
        get(session, params).resize(int(params.get("cols", 120)), int(params.get("rows", 40)))
'@

W 'remotecare\agent\handlers\screen.py' @'
"""Remote desktop: screen streaming (view) and input injection (control).

Streaming strategy
------------------
* Capture with `mss` (fast native capture on Windows/macOS/X11).
* If the raw frame is byte-identical to the previous one, nothing is sent.
* Otherwise the frame is diffed against the previous one in horizontal bands
  and only the changed rectangles are JPEG-encoded and sent ("dirty rects").
* Flow control: at most MAX_INFLIGHT frames may be un-acknowledged by the
  console, so a slow link lowers the frame rate instead of building latency.
"""
from __future__ import annotations

import asyncio
import io
import logging
import os
import subprocess
import sys
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from typing import List, Optional

log = logging.getLogger("agent.screen")

MAX_INFLIGHT = 2
BAND = 64


def _wayland_warning() -> Optional[str]:
    if sys.platform.startswith("linux") and os.environ.get("XDG_SESSION_TYPE") == "wayland":
        return ("This Linux session uses Wayland: screen capture/control only works for X11 apps "
                "(XWayland). Log in with an 'Xorg' session for full remote desktop support.")
    return None


def _mss():
    import mss
    return getattr(mss, "MSS", None)() if hasattr(mss, "MSS") else mss.mss()


def list_monitors() -> dict:
    with _mss() as sct:
        mons = [{"index": i, "left": m["left"], "top": m["top"], "width": m["width"], "height": m["height"],
                 "label": "All monitors" if i == 0 else f"Monitor {i} ({m['width']}x{m['height']})"}
                for i, m in enumerate(sct.monitors)]
    return {"monitors": mons, "warning": _wayland_warning()}


class ScreenSession:
    def __init__(self, session, sid: str, params: dict, control: bool):
        self.session = session
        self.sid = sid
        self.control = control
        self.monitor = int(params.get("monitor", 1))
        self.fps = float(params.get("fps", 15))
        self.quality = int(params.get("quality", 70))
        self.scale = float(params.get("scale", 1.0))
        self.closed = False
        self.seq = 0
        self.inflight = 0
        self._ack = asyncio.Event()
        self._force_key = True
        self._prev_raw = None
        self._prev_img = None
        self._geom = None                 # monitor geometry in OS input coordinates
        self._sct = None
        self._mouse = None
        self._kbd = None
        self._pressed_keys: set = set()
        self._pressed_buttons: set = set()
        self._last_cursor = None
        self._cap = ThreadPoolExecutor(1, thread_name_prefix=f"cap-{sid}")
        self._inp = ThreadPoolExecutor(1, thread_name_prefix=f"inp-{sid}")
        self.stats = {"frames": 0, "bytes": 0}
        self.task = session.spawn(self._run())

    # ------------------------------------------------------------ capturing
    def _grab(self):
        """Runs in the capture thread.  Returns (header, payload) or None."""
        from PIL import Image, ImageChops

        if self._sct is None:
            self._sct = _mss()
        mons = self._sct.monitors
        if self.monitor >= len(mons):
            self.monitor = 1 if len(mons) > 1 else 0
        mon = mons[self.monitor]
        self._geom = (mon["left"], mon["top"], mon["width"], mon["height"])
        shot = self._sct.grab(mon)
        raw = shot.bgra
        cursor = self._cursor_pos()
        key = self._force_key
        if not key and raw == self._prev_raw:
            if cursor != self._last_cursor:
                self._last_cursor = cursor
                return {"cursor": cursor, "rects": []}, b""
            return None
        self._prev_raw = raw
        img = Image.frombytes("RGB", shot.size, raw, "raw", "BGRX")
        if self.scale < 0.999:
            img = img.resize((max(1, int(img.width * self.scale)), max(1, int(img.height * self.scale))),
                             Image.BILINEAR)
        prev = self._prev_img
        self._prev_img = img
        w, h = img.size
        if key or prev is None or prev.size != img.size:
            rects = [(0, 0, w, h)]
            key = True
        else:
            rects = self._dirty_rects(ImageChops.difference(img, prev), w, h)
            if not rects:
                self._last_cursor = cursor
                return {"cursor": cursor, "rects": []}, b""
        self._force_key = False
        self._last_cursor = cursor
        parts: List[bytes] = []
        meta = []
        sub = 0 if self.quality >= 90 else 2
        for (x0, y0, x1, y1) in rects:
            buf = io.BytesIO()
            img.crop((x0, y0, x1, y1)).save(buf, "JPEG", quality=self.quality, subsampling=sub)
            data = buf.getvalue()
            parts.append(data)
            meta.append([x0, y0, x1 - x0, y1 - y0, len(data)])
        return {"w": w, "h": h, "rects": meta, "key": key, "cursor": cursor}, b"".join(parts)

    @staticmethod
    def _dirty_rects(diff, w: int, h: int):
        rects = []
        cur = None
        for y in range(0, h, BAND):
            y1 = min(h, y + BAND)
            bb = diff.crop((0, y, w, y1)).getbbox()
            if bb:
                r = [bb[0], y + bb[1], bb[2], y + bb[3]]
                if cur and cur[3] >= y:     # touches the previous band -> merge
                    cur = [min(cur[0], r[0]), cur[1], max(cur[2], r[2]), r[3]]
                else:
                    if cur:
                        rects.append(cur)
                    cur = r
            elif cur:
                rects.append(cur)
                cur = None
        if cur:
            rects.append(cur)
        out = []
        for x0, y0, x1, y1 in rects:        # align to 8px (JPEG blocks) to avoid seams
            x0, y0 = max(0, x0 - x0 % 8), max(0, y0 - y0 % 8)
            x1, y1 = min(w, x1 + (-x1) % 8), min(h, y1 + (-y1) % 8)
            out.append((x0, y0, x1, y1))
        return out

    def _cursor_pos(self):
        try:
            if self._mouse is None:
                from pynput.mouse import Controller
                self._mouse = Controller()
            x, y = self._mouse.position
            left, top, w, h = self._geom
            nx, ny = (x - left) / w, (y - top) / h
            if 0 <= nx <= 1 and 0 <= ny <= 1:
                return [round(nx, 5), round(ny, 5)]
        except Exception:  # noqa: BLE001
            pass
        return None

    async def _run(self) -> None:
        loop = asyncio.get_running_loop()
        try:
            while not self.closed:
                t0 = time.monotonic()
                if self.inflight >= MAX_INFLIGHT:
                    self._ack.clear()
                    try:
                        await asyncio.wait_for(self._ack.wait(), 3.0)
                    except asyncio.TimeoutError:
                        self.inflight = 0          # console stalled; resync
                        self._force_key = True
                    continue
                result = await loop.run_in_executor(self._cap, self._grab)
                if self.closed:
                    break
                if result is not None:
                    hdr, payload = result
                    self.seq += 1
                    hdr.update({"session": self.sid, "seq": self.seq})
                    await self.session.send_event("screen.frame", hdr, payload)
                    if payload:
                        self.inflight += 1
                        self.stats["frames"] += 1
                        self.stats["bytes"] += len(payload)
                delay = max(0.0, 1.0 / max(self.fps, 0.5) - (time.monotonic() - t0))
                await asyncio.sleep(delay if delay > 0 else 0.001)
        except asyncio.CancelledError:
            pass
        except Exception as e:  # noqa: BLE001
            log.exception("screen session failed")
            await self.session.send_event("screen.stopped", {"session": self.sid, "reason": str(e)})
        finally:
            self.close()

    def ack(self, seq: int) -> None:
        self.inflight = max(0, self.inflight - 1)
        self._ack.set()

    def configure(self, params: dict) -> None:
        if "fps" in params:
            self.fps = max(0.5, min(60.0, float(params["fps"])))
        if "quality" in params:
            self.quality = max(5, min(95, int(params["quality"])))
        if "scale" in params:
            self.scale = max(0.1, min(1.0, float(params["scale"])))
        if "monitor" in params:
            self.monitor = int(params["monitor"])
        self._force_key = True

    # --------------------------------------------------------------- input
    def _abs(self, nx: float, ny: float):
        left, top, w, h = self._geom
        nx, ny = min(max(nx, 0.0), 1.0), min(max(ny, 0.0), 1.0)
        return int(left + nx * (w - 1)), int(top + ny * (h - 1))

    def input(self, kind: str, params: dict) -> None:
        if not self.control:
            raise PermissionError("session is view-only")
        if self._geom is None:
            return
        self._inp.submit(self._do_input, kind, params)

    def _do_input(self, kind: str, p: dict) -> None:
        try:
            from pynput.keyboard import Controller as KController
            from pynput.mouse import Button, Controller as MController
            if self._mouse is None:
                self._mouse = MController()
            if self._kbd is None:
                self._kbd = KController()
            if kind == "mouse":
                action = p.get("action", "move")
                if "x" in p and "y" in p:
                    self._mouse.position = self._abs(float(p["x"]), float(p["y"]))
                btn = {"left": Button.left, "right": Button.right, "middle": Button.middle}.get(p.get("button", "left"))
                if action == "down":
                    self._mouse.press(btn)
                    self._pressed_buttons.add(btn)
                elif action == "up":
                    self._mouse.release(btn)
                    self._pressed_buttons.discard(btn)
                elif action == "click":
                    self._mouse.click(btn, int(p.get("count", 1)))
                elif action == "scroll":
                    self._mouse.scroll(int(p.get("dx", 0)), int(p.get("dy", 0)))
            elif kind == "key":
                k = _key(p["key"])
                if p.get("down", True):
                    self._kbd.press(k)
                    self._pressed_keys.add(k)
                else:
                    self._kbd.release(k)
                    self._pressed_keys.discard(k)
            elif kind == "text":
                self._kbd.type(p.get("text", ""))
            elif kind == "combo":
                keys = [_key(k) for k in p.get("keys", [])]
                for k in keys:
                    self._kbd.press(k)
                for k in reversed(keys):
                    self._kbd.release(k)
        except Exception as e:  # noqa: BLE001
            log.debug("input %s failed: %s", kind, e)

    def _release_all(self) -> None:
        try:
            for k in list(self._pressed_keys):
                self._kbd.release(k)
            for b in list(self._pressed_buttons):
                self._mouse.release(b)
        except Exception:  # noqa: BLE001
            pass
        self._pressed_keys.clear()
        self._pressed_buttons.clear()

    def close(self) -> None:
        if self.closed:
            return
        self.closed = True
        self._ack.set()
        self.session.resources.pop(f"screen:{self.sid}", None)
        self._inp.submit(self._release_all)
        self._inp.shutdown(wait=False)
        sct = self._sct

        def _close_sct():
            if sct is not None:
                try:
                    sct.close()
                except Exception:  # noqa: BLE001
                    pass
        self._cap.submit(_close_sct)
        self._cap.shutdown(wait=False)
        if not self.task.done() and asyncio.current_task() is not self.task:
            self.task.cancel()


def _key(name: str):
    from pynput.keyboard import Key, KeyCode
    if len(name) == 1:
        return KeyCode.from_char(name)
    k = getattr(Key, name, None)
    if k is None:
        raise ValueError(f"unknown key {name!r}")
    return k


# ------------------------------------------------------------------ clipboard
def clipboard_get() -> str:
    if sys.platform == "win32":
        r = subprocess.run(["powershell", "-NoProfile", "-Command", "Get-Clipboard -Raw"], capture_output=True,
                           creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        return r.stdout.decode("utf-8", "replace").rstrip("\r\n")
    if sys.platform == "darwin":
        return subprocess.run(["pbpaste"], capture_output=True).stdout.decode("utf-8", "replace")
    for cmd in (["wl-paste", "-n"], ["xclip", "-selection", "clipboard", "-o"], ["xsel", "-b", "-o"]):
        try:
            r = subprocess.run(cmd, capture_output=True, timeout=5)
            if r.returncode == 0:
                return r.stdout.decode("utf-8", "replace")
        except (FileNotFoundError, subprocess.TimeoutExpired):
            continue
    raise RuntimeError("no clipboard tool available (install xclip, xsel or wl-clipboard)")


def clipboard_set(text: str) -> None:
    data = text.encode("utf-8")
    if sys.platform == "win32":
        subprocess.run(["powershell", "-NoProfile", "-Command",
                        "[Console]::InputEncoding=[Text.Encoding]::UTF8; Set-Clipboard -Value ([Console]::In.ReadToEnd())"],
                       input=data, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0), check=True)
        return
    if sys.platform == "darwin":
        subprocess.run(["pbcopy"], input=data, check=True)
        return
    for cmd in (["wl-copy"], ["xclip", "-selection", "clipboard"], ["xsel", "-b", "-i"]):
        try:
            # xclip/xsel fork a daemon that owns the selection; don't wait on its pipes
            p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            p.communicate(data, timeout=5)
            if p.returncode == 0:
                return
        except (FileNotFoundError, subprocess.TimeoutExpired):
            continue
    raise RuntimeError("no clipboard tool available (install xclip, xsel or wl-clipboard)")


def register(agent) -> None:
    def get(session, params) -> ScreenSession:
        s = session.resources.get(f"screen:{params.get('session')}")
        if s is None:
            raise ValueError("no such screen session")
        return s

    @agent.method("screen.monitors", capability="screen")
    async def monitors(session, params, payload):
        if not session.policy.allow_view:
            raise PermissionError("screen viewing is disabled by policy")
        return await asyncio.to_thread(list_monitors)

    @agent.method("screen.start")
    async def start(session, params, payload):
        control = bool(params.get("control"))
        await session.require("control" if control else "view", params.get("operator", "administrator"))
        sid = uuid.uuid4().hex[:12]
        s = ScreenSession(session, sid, params, control)
        session.resources[f"screen:{sid}"] = s
        return {"session": sid, "control": control, "warning": _wayland_warning()}

    @agent.method("screen.set_control")
    async def set_control(session, params, payload):
        s = get(session, params)
        want = bool(params.get("control"))
        if want and not s.control:
            await session.require("control", params.get("operator", "administrator"))
        s.control = want
        if not want:
            s._inp.submit(s._release_all)
        return {"control": s.control}

    @agent.method("screen.stop")
    async def stop(session, params, payload):
        s = session.resources.get(f"screen:{params.get('session')}")
        if s:
            s.close()
        return {}

    @agent.method("clipboard.get", capability="clipboard")
    async def clip_get(session, params, payload):
        get(session, params)  # only within an active screen session
        return {"text": await asyncio.to_thread(clipboard_get)}

    @agent.method("clipboard.set")
    async def clip_set(session, params, payload):
        s = get(session, params)
        if not s.control:
            raise PermissionError("session is view-only")
        await asyncio.to_thread(clipboard_set, params.get("text", ""))
        return {}

    @agent.notification("screen.ack")
    async def ack(session, params, payload):
        get(session, params).ack(int(params.get("seq", 0)))

    @agent.notification("screen.config")
    async def config(session, params, payload):
        get(session, params).configure(params)

    @agent.notification("screen.refresh")
    async def refresh(session, params, payload):
        get(session, params)._force_key = True

    for kind in ("mouse", "key", "text", "combo"):
        def make(kind=kind):
            @agent.notification(f"input.{kind}")
            async def _inp(session, params, payload):
                get(session, params).input(kind, params)
        make()
'@

Write-Host "PART 1 of 6: project setup + shared code + agent - done" -ForegroundColor Green
