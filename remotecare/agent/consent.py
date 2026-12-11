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
