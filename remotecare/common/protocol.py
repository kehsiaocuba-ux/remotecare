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
