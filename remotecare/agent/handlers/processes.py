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
