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
