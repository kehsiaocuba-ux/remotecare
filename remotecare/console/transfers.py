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
