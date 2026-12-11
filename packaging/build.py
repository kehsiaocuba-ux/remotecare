"""Build self-contained executables with PyInstaller (run on each target OS).

    pip install -r requirements-console.txt -r requirements-agent.txt pyinstaller
    python packaging/build.py [agent|console|all]

Output goes to dist/:
  Windows: remotecare-agent.exe (CLI), remotecare-agentw.exe (no console window, for autostart),
           "RemoteCare Console/RemoteCare Console.exe"
  macOS:   remotecare-agent, "RemoteCare Console.app"
  Linux:   remotecare-agent, "RemoteCare Console/RemoteCare Console"
"""
import os
import sys
from pathlib import Path

import PyInstaller.__main__

ROOT = Path(__file__).resolve().parents[1]
HERE = Path(__file__).resolve().parent
SEP = os.pathsep

# pynput chooses its backend at runtime, so PyInstaller cannot see the imports.
PYNPUT_BACKENDS = {
    "win32": ["pynput.keyboard._win32", "pynput.mouse._win32"],
    "darwin": ["pynput.keyboard._darwin", "pynput.mouse._darwin"],
}.get(sys.platform, ["pynput.keyboard._xorg", "pynput.mouse._xorg", "pynput.keyboard._uinput"])


def build_agent():
    common = ["--noconfirm", "--clean", "--onefile", "--paths", str(ROOT), "--exclude-module", "numpy",
              "--exclude-module", "tkinter",
              "--collect-submodules", "remotecare.agent"]
    for m in PYNPUT_BACKENDS:
        common += ["--hidden-import", m]
    PyInstaller.__main__.run([str(HERE / "agent_entry.py"), "--name", "remotecare-agent", *common])
    if sys.platform == "win32":
        # windowless variant for the logon task (no black console window)
        PyInstaller.__main__.run([str(HERE / "agent_entry.py"), "--name", "remotecare-agentw", "--noconsole",
                                  *common])


def build_console():
    PyInstaller.__main__.run([
        str(HERE / "console_entry.py"), "--name", "RemoteCare Console", "--noconfirm", "--clean", "--windowed",
        "--paths", str(ROOT), "--collect-submodules", "remotecare.console",
        # keep the bundle small: we only use QtCore/QtGui/QtWidgets
        "--exclude-module", "PySide6.QtWebEngineCore", "--exclude-module", "PySide6.QtWebEngineWidgets",
        "--exclude-module", "PySide6.Qt3DCore", "--exclude-module", "PySide6.QtQuick",
        "--exclude-module", "PySide6.QtQml", "--exclude-module", "PySide6.QtPdf",
        "--exclude-module", "PySide6.QtMultimedia", "--exclude-module", "tkinter",
    ])


if __name__ == "__main__":
    what = sys.argv[1] if len(sys.argv) > 1 else "all"
    os.chdir(ROOT)
    if what in ("agent", "all"):
        build_agent()
    if what in ("console", "all"):
        build_console()
