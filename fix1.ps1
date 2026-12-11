# ===== FIX 1: Copy button + Add THIS computer now =====
# RemoteCare - run from the remotecare folder (PowerShell 5.1 or 7+)
$ErrorActionPreference = "Stop"
function W([string]$Path, [string]$Text) {
    $full = Join-Path (Get-Location) $Path
    $dir = Split-Path $full -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    if ($Text.Length -gt 0) { $Text = $Text.Replace("`r`n", "`n") + "`n" }
    [System.IO.File]::WriteAllText($full, $Text, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "created $Path"
}

W 'remotecare\console\ui\dialogs.py' @'
"""Enrollment ("Add computer"), settings and audit-log dialogs."""
from __future__ import annotations

import atexit
import json
import os
import socket
import subprocess
import sys
from pathlib import Path

import psutil
from PySide6.QtCore import QTimer
from PySide6.QtGui import QFontDatabase, QGuiApplication
from PySide6.QtWidgets import (QCheckBox, QComboBox, QDialog, QDialogButtonBox, QFileDialog, QFormLayout, QGroupBox,
                               QHBoxLayout, QLabel, QLineEdit, QMessageBox, QPlainTextEdit, QPushButton, QSpinBox,
                               QTabWidget, QVBoxLayout)

from ...common import security
from ...common.enroll import make_code


def local_addresses() -> list:
    out = []
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("10.255.255.255", 1))
        out.append(s.getsockname()[0])
        s.close()
    except OSError:
        pass
    for addrs in psutil.net_if_addrs().values():
        for a in addrs:
            if a.family == socket.AF_INET and not a.address.startswith("127.") and a.address not in out:
                out.append(a.address)
    return out or ["127.0.0.1"]


def start_local_agent(code: str, name: str, log_file: Path) -> subprocess.Popen:
    """Start an agent for THIS computer in the background (stopped when the console exits)."""
    if getattr(sys, "frozen", False):                      # packaged console: use the agent exe next to it
        exe_dir = Path(sys.executable).parent
        for cand in ("remotecare-agentw.exe", "remotecare-agent.exe", "remotecare-agent"):
            if (exe_dir / cand).exists():
                argv = [str(exe_dir / cand)]
                break
        else:
            raise FileNotFoundError(f"remotecare-agent executable not found in {exe_dir}")
    else:
        argv = [sys.executable, "-m", "remotecare.agent"]
    argv += ["--enroll", code, "--name", name, "--log", str(log_file)]
    project_root = Path(__file__).resolve().parents[3]     # folder that contains the "remotecare" package
    env = dict(os.environ)
    env["PYTHONPATH"] = str(project_root) + os.pathsep + env.get("PYTHONPATH", "")
    kwargs = {"creationflags": subprocess.CREATE_NO_WINDOW} if sys.platform == "win32" else {}
    proc = subprocess.Popen(argv, cwd=str(project_root), env=env, stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, **kwargs)
    atexit.register(lambda: proc.poll() is None and proc.terminate())     # stop it when the console exits
    return proc


class EnrollDialog(QDialog):
    """Generates everything needed to install an agent on a new computer."""

    def __init__(self, server, parent=None):
        super().__init__(parent)
        self.server = server
        self.main = parent
        self.setWindowTitle("Add a computer")
        lay = QVBoxLayout(self)
        lay.addWidget(QLabel(
            "<b>How computers are added:</b> a computer appears in the list as soon as its <b>agent</b> "
            "connects to this console.<br>"
            "1. Choose the console address the remote computer can reach and copy the enrollment code.<br>"
            "2. On the remote computer run: <code>python -m remotecare.agent --enroll &lt;code&gt;</code> "
            "(or the installer from the packaging folder).<br>"
            "3. It shows up here automatically. The agent connects OUT to this console, so the remote "
            "computer needs no open ports.<br>"
            "To manage <b>this</b> computer, just click <b>Add THIS computer now</b>."))
        form = QFormLayout()
        self.addr = QComboBox(editable=True)
        if server.settings.public_address:
            self.addr.addItem(server.settings.public_address)
        for a in local_addresses():
            self.addr.addItem(a)
        self.addr.currentTextChanged.connect(self.update_output)
        form.addRow("Console address (as seen by the remote computer):", self.addr)
        self.group = QLineEdit(placeholderText="optional, e.g. customer or department")
        self.group.textChanged.connect(self.update_output)
        form.addRow("Group:", self.group)
        box = QGroupBox("Ask the remote user for permission before:")
        bl = QHBoxLayout(box)
        self.consent = {}
        for feat, label, default in (("view", "Viewing screen", True), ("control", "Controlling", True),
                                     ("shell", "Shell", False), ("files", "Files", False),
                                     ("processes", "Processes", False)):
            cb = QCheckBox(label, checked=default)
            cb.toggled.connect(self.update_output)
            self.consent[feat] = cb
            bl.addWidget(cb)
        form.addRow(box)
        lay.addLayout(form)
        lay.addWidget(QLabel("Untick everything for unattended access (servers, your own machines)."))

        mono = QFontDatabase.systemFont(QFontDatabase.FixedFont)
        self.tabs = QTabWidget()
        self.code = QPlainTextEdit(readOnly=True)
        self.code.setFont(mono)
        self.cmd_win = QPlainTextEdit(readOnly=True)
        self.cmd_unix = QPlainTextEdit(readOnly=True)
        self.cfg = QPlainTextEdit(readOnly=True)
        for w in (self.cmd_win, self.cmd_unix, self.cfg):
            w.setFont(mono)
        self.tabs.addTab(self.code, "Enrollment code (mobile / any agent)")
        self.tabs.addTab(self.cmd_win, "Windows")
        self.tabs.addTab(self.cmd_unix, "macOS / Linux")
        self.tabs.addTab(self.cfg, "agent.json")
        lay.addWidget(self.tabs)
        fp = QLabel(f"Console certificate fingerprint (agents pin it):\n{server.fingerprint}")
        fp.setFont(mono)
        fp.setWordWrap(True)
        lay.addWidget(fp)
        btns = QHBoxLayout()
        b_local = QPushButton("Add THIS computer now")
        b_local.setToolTip("Starts an agent for this computer in the background (stopped when the console closes)")
        b_local.clicked.connect(self.add_local)
        b_copy = QPushButton("Copy")
        b_copy.clicked.connect(self.copy)
        b_save = QPushButton("Save agent.json...")
        b_save.clicked.connect(self.save_cfg)
        b_close = QPushButton("Close")
        b_close.clicked.connect(self.accept)
        btns.addWidget(b_local)
        btns.addWidget(b_copy)
        btns.addWidget(b_save)
        btns.addStretch(1)
        btns.addWidget(b_close)
        lay.addLayout(btns)
        self.resize(860, 600)
        self.update_output()

    def _values(self):
        addr = self.addr.currentText().strip() or "127.0.0.1"
        server = addr if ":" in addr and not addr.count(":") > 1 else f"{addr}:{self.server.port}"
        consent = [k for k, cb in self.consent.items() if cb.isChecked()]
        return server, consent

    def update_output(self, *_):
        server, consent = self._values()
        s = self.server
        code = make_code(server, s.fingerprint, s.settings.secret, consent, self.group.text().strip())
        self.code_text = code
        self.code.setPlainText(code + "\n\nAndroid: open the RemoteCare Agent app and paste this code.\n"
                                      "Desktop: remotecare-agent --enroll " + code)
        self.cmd_win.setPlainText(
            "REM Run in a normal (non-elevated is fine) Command Prompt on the remote PC:\n"
            f"remotecare-agent.exe --enroll {code} --save \"%LOCALAPPDATA%\\RemoteCare\\agent\\agent.json\"\n\n"
            "REM Start automatically at logon (needed to see/control the desktop):\n"
            "powershell -ExecutionPolicy Bypass -File install-agent-windows.ps1\n")
        self.cmd_unix.setPlainText(
            "# macOS / Linux (grant Screen Recording + Accessibility permissions on macOS):\n"
            f"remotecare-agent --enroll {code} \\\n  --save ~/.config/remotecare-agent/agent.json\n\n"
            "# from source:\n"
            f"python3 -m remotecare.agent --enroll {code}\n\n"
            "# autostart: packaging/linux/install-agent-linux.sh or packaging/macos/install-agent-macos.sh\n")
        cfg = {"server": server, "fingerprint": s.fingerprint, "secret": s.settings.secret,
               "group": self.group.text().strip(),
               "policy": {"consent_for": consent, "allow_processes": True, "allow_files": True,
                          "allow_shell": True, "allow_view": True, "allow_control": True}}
        self.cfg.setPlainText(json.dumps(cfg, indent=2))

    def copy(self):
        text = self.code_text if self.tabs.currentIndex() == 0 else self.tabs.currentWidget().toPlainText()
        QGuiApplication.clipboard().setText(text)
        self.setWindowTitle("Add a computer - copied to clipboard")

    def add_local(self):
        main = self.main
        proc = getattr(main, "local_agent", None)
        if proc is not None and proc.poll() is None:
            QMessageBox.information(self, "This computer", "The agent for this computer is already running.")
            return
        _, consent = self._values()
        code = make_code(f"127.0.0.1:{self.server.port}", self.server.fingerprint, self.server.settings.secret,
                         consent, self.group.text().strip())
        log_file = self.server.data_dir / "local-agent.log"
        try:
            proc = start_local_agent(code, socket.gethostname(), log_file)
        except Exception as e:  # noqa: BLE001
            QMessageBox.warning(self, "This computer", f"Cannot start the local agent:\n{e}")
            return
        if main is not None:
            main.local_agent = proc       # remembered so a second click does not start another agent
        self.setWindowTitle("Add a computer - starting the agent for this computer...")

        def check():
            if proc.poll() is not None:
                try:
                    tail = "\n".join(log_file.read_text(encoding="utf-8", errors="replace").splitlines()[-15:])
                except OSError:
                    tail = "(no log)"
                QMessageBox.warning(self, "This computer", f"The local agent stopped (exit code {proc.returncode}).\n\n"
                                                           f"Log {log_file}:\n{tail}")
            elif socket.gethostname() in {c.name for c in self.server.agents.values()}:
                self.accept()
            else:
                QTimer.singleShot(500, check)
        QTimer.singleShot(500, check)

    def save_cfg(self):
        fn, _ = QFileDialog.getSaveFileName(self, "Save agent configuration", "agent.json", "JSON (*.json)")
        if fn:
            with open(fn, "w", encoding="utf-8") as f:
                f.write(self.cfg.toPlainText())


class SettingsDialog(QDialog):
    def __init__(self, bridge, parent=None):
        super().__init__(parent)
        self.bridge = bridge
        s = bridge.server.settings
        self.setWindowTitle("Console settings")
        form = QFormLayout(self)
        self.operator = QLineEdit(s.operator)
        form.addRow("Operator name (shown to remote users):", self.operator)
        self.bind = QLineEdit(s.bind)
        form.addRow("Listen address:", self.bind)
        self.port = QSpinBox(minimum=1, maximum=65535, value=s.port)
        form.addRow("Listen port:", self.port)
        self.public = QLineEdit(s.public_address, placeholderText="e.g. support.mycompany.com:47900")
        form.addRow("Public address for agents:", self.public)
        secret_row = QHBoxLayout()
        self.secret = QLineEdit(s.secret, readOnly=True)
        b = QPushButton("Regenerate")
        b.clicked.connect(self.regen_secret)
        secret_row.addWidget(self.secret)
        secret_row.addWidget(b)
        form.addRow("Enrollment secret:", secret_row)
        form.addRow(QLabel("Changing the secret invalidates old enrollment codes. Already enrolled computers "
                           "keep working (they use their own identity token)."))
        bb = QDialogButtonBox(QDialogButtonBox.Save | QDialogButtonBox.Cancel)
        bb.accepted.connect(self.save)
        bb.rejected.connect(self.reject)
        form.addRow(bb)
        self.resize(560, 0)

    def regen_secret(self):
        if QMessageBox.warning(self, "Regenerate secret", "Old enrollment codes will stop working for NEW "
                               "computers. Enrolled computers are not affected. Continue?",
                               QMessageBox.Yes | QMessageBox.No) == QMessageBox.Yes:
            self.secret.setText(security.new_secret())

    def save(self):
        s = self.bridge.server.settings
        restart = (s.bind, s.port) != (self.bind.text().strip(), self.port.value())
        s.operator = self.operator.text().strip() or s.operator
        s.bind = self.bind.text().strip() or "0.0.0.0"
        s.port = self.port.value()
        s.public_address = self.public.text().strip()
        s.secret = self.secret.text()
        s.save(self.bridge.data_dir)
        if restart:
            self.bridge.restart_server()
        self.accept()


class AuditDialog(QDialog):
    def __init__(self, path, parent=None):
        super().__init__(parent)
        self.setWindowTitle("Audit log")
        lay = QVBoxLayout(self)
        lay.addWidget(QLabel(str(path)))
        text = QPlainTextEdit(readOnly=True)
        text.setFont(QFontDatabase.systemFont(QFontDatabase.FixedFont))
        try:
            lines = path.read_text(encoding="utf-8").splitlines()[-5000:]
        except OSError:
            lines = ["(empty)"]
        text.setPlainText("\n".join(lines))
        text.moveCursor(text.textCursor().MoveOperation.End)
        lay.addWidget(text)
        self.resize(1000, 600)
'@

W 'tests\gui_smoke.py' @'
"""Drive the real console GUI against a real agent and save screenshots.

    python tests/gui_smoke.py OUTDIR          (Windows / macOS / Linux desktop)
    QT_QPA_PLATFORM=offscreen python tests/gui_smoke.py OUTDIR   (headless Linux, agent uses $DISPLAY)
Note: it really moves your mouse (that is the point of the test).
"""
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from PySide6.QtCore import QPoint, Qt
from PySide6.QtTest import QTest
from PySide6.QtWidgets import QApplication

from remotecare.common.enroll import make_code
from remotecare.console.bridge import Bridge
from remotecare.console.settings import ConsoleSettings
from remotecare.console.ui.main_window import MainWindow
from remotecare.console.ui.dialogs import EnrollDialog
from remotecare.console.ui.remote_desktop import RemoteDesktopWindow

out = Path(sys.argv[1] if len(sys.argv) > 1 else "/tmp/shots")
out.mkdir(parents=True, exist_ok=True)
app = QApplication([])
app.setStyle("Fusion")
data = Path(tempfile.mkdtemp())
settings = ConsoleSettings.load_or_create(data)
settings.port = 47911
settings.bind = "127.0.0.1"
settings.save(data)
bridge = Bridge(data)
win = MainWindow(bridge)
win.show()
bridge.start()


def wait(cond, timeout=20.0):
    t0 = time.time()
    while time.time() - t0 < timeout:
        app.processEvents()
        if cond():
            return True
        time.sleep(0.02)
    raise TimeoutError(str(cond))


def pump(sec):
    t0 = time.time()
    while time.time() - t0 < sec:
        app.processEvents()
        time.sleep(0.02)


def shot(widget, name):
    widget.grab().save(str(out / f"{name}.png"))
    print("saved", name)


wait(lambda: bridge.server._server is not None)
code = make_code("127.0.0.1:47911", bridge.server.fingerprint, settings.secret, [], "Lab")
env = dict(os.environ, PYTHONPATH=str(Path(__file__).resolve().parents[1]))
agent = subprocess.Popen([sys.executable, "-m", "remotecare.agent", "--enroll", code, "--name", "test-pc"], env=env)
try:
    wait(lambda: len(bridge.server.agents) == 1)
    pump(6)     # let a status event arrive
    win.view.selectRow(0)
    pump(0.3)
    shot(win, "01_main")

    aw = win.open_agent()
    wait(lambda: "Usage" in aw.overview.view.toPlainText())
    shot(aw, "02_overview")

    aw.open_tab("processes")
    wait(lambda: aw.processes.model.rowCount() > 5)
    pump(3.5)
    shot(aw, "03_processes")

    aw.open_tab("files")
    wait(lambda: aw.files.model.rowCount() > 0)
    # upload a file and download it back through the GUI code paths
    src = data / "hello.txt"
    src.write_text("hello from the console\n" * 1000)
    aw.files.upload_paths([str(src)])
    wait(lambda: any(e["name"] == "hello.txt" for e in aw.files.model.rows))
    pump(0.5)
    shot(aw, "04_files")
    remote_copy = Path(aw.files.path) / "hello.txt"
    assert remote_copy.read_text() == src.read_text()
    remote_copy.unlink()

    aw.open_tab("terminal")
    wait(lambda: aw.terminal.sid)
    aw.terminal.input.setText("echo TERMINAL_OK&ver" if sys.platform == "win32" else "echo TERMINAL_OK; uname -a")
    aw.terminal.send_line()
    wait(lambda: "TERMINAL_OK\n" in aw.terminal.out.toPlainText().replace("echo TERMINAL_OK", ""))
    pump(0.5)
    shot(aw, "05_terminal")

    conn = bridge.server.agents[aw.agent_id]
    rd = RemoteDesktopWindow(bridge, conn, control=True)
    rd.show()
    wait(lambda: rd.canvas.fb is not None)
    pump(2)
    shot(rd, "06_remote_desktop")
    # click in the middle of the remote screen -> remote mouse must move there
    c = rd.canvas
    r = c.target_rect()
    QTest.mouseMove(c, QPoint(int(r.x() + r.width() * 0.3), int(r.y() + r.height() * 0.6)))
    QTest.mouseClick(c, Qt.LeftButton, Qt.NoModifier, QPoint(int(r.x() + r.width() * 0.3),
                                                              int(r.y() + r.height() * 0.6)))
    pump(1.0)
    from pynput.mouse import Controller
    import mss
    with mss.mss() as s:
        m = s.monitors[1]
    pos = Controller().position
    exp = (m["left"] + 0.3 * m["width"], m["top"] + 0.6 * m["height"])
    print("remote mouse", pos, "expected ~", exp)
    assert abs(pos[0] - exp[0]) < 6 and abs(pos[1] - exp[1]) < 6
    if os.environ.get("DEMO_TERMINAL_ICON"):
        # Real-desktop demo: click a taskbar icon, type in the app that opens, screenshot it.
        ix, iy = (float(v) for v in os.environ["DEMO_TERMINAL_ICON"].split(","))
        p = QPoint(int(r.x() + r.width() * ix), int(r.y() + r.height() * iy))
        QTest.mouseMove(c, p)
        QTest.mouseClick(c, Qt.LeftButton, Qt.NoModifier, p)
        pump(4)
        c.setFocus()
        QTest.keyClicks(c, "echo Typed remotely: $((6*7)) ABC xyz")
        QTest.keyClick(c, Qt.Key_Return)
        pump(2.5)
        shot(rd, "06b_remote_control_typing")
    rd.act_control.setChecked(False)
    pump(1.0)
    assert not rd.canvas.control
    shot(rd, "07_remote_desktop_view_only")
    rd.close()

    dlg = EnrollDialog(bridge.server, win)
    dlg.show()
    pump(0.3)
    shot(dlg, "08_enroll")
    dlg.copy()                                   # the Copy button
    assert QApplication.clipboard().text() == dlg.code_text, "Copy button must put the code on the clipboard"
    dlg.close()
    aw.close()
    pump(0.5)

    # "Add THIS computer now": stop the test agent, let the console start its own local agent
    agent.terminate()
    agent.wait(5)
    wait(lambda: len(bridge.server.agents) == 0)
    dlg = EnrollDialog(bridge.server, win)
    dlg.show()
    dlg.add_local()
    wait(lambda: len(bridge.server.agents) == 1, timeout=30)
    print("local agent connected:", [c.name for c in bridge.server.agents.values()])
    pump(1.0)
    print("GUI SMOKE TEST PASSED")
finally:
    agent.terminate()
    agent.wait(5)
    win.close()
    bridge.stop()
'@

Write-Host "FIX 1: Copy button + Add THIS computer now - done" -ForegroundColor Green
