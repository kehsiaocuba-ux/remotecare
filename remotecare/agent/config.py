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
