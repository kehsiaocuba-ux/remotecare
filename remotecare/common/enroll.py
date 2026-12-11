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
