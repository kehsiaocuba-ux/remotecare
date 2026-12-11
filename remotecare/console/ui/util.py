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
