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
