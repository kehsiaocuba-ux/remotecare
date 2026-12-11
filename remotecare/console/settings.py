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
