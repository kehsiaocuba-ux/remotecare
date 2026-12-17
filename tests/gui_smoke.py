"""Drive the real console GUI against a real agent and save screenshots.

    python tests/gui_smoke.py OUTDIR          (Windows / macOS / Linux desktop)
    QT_QPA_PLATFORM=offscreen python tests/gui_smoke.py OUTDIR   (headless Linux, agent uses $DISPLAY)
    RC_GO_AGENT=agent-go/dist/remotecare-agent.exe python tests/gui_smoke.py OUTDIR   (test the Go agent)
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
agent_cmd = ([os.environ["RC_GO_AGENT"]] if os.environ.get("RC_GO_AGENT")
             else [sys.executable, "-m", "remotecare.agent"])
print("agent:", agent_cmd)
agent = subprocess.Popen(agent_cmd + ["--enroll", code, "--name", "test-pc"], env=env)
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
    # Console and agent share this desktop, so the agent moves the REAL mouse. If the real
    # cursor landed on the remote-desktop canvas, the console would forward that position back
    # ("hall of mirrors"). Keep the window in the bottom-right corner and target the top-left.
    from pynput.mouse import Controller
    import mss
    with (mss.MSS() if hasattr(mss, "MSS") else mss.mss()) as s:
        m = s.monitors[1]
    Controller().position = (m["left"] + 5, m["top"] + 5)
    rd = RemoteDesktopWindow(bridge, conn, control=True)
    ag = app.primaryScreen().availableGeometry()
    rd.resize(640, 420)
    rd.move(ag.right() - 680, ag.bottom() - 480)
    rd.show()
    wait(lambda: rd.canvas.fb is not None)
    pump(2)
    shot(rd, "06_remote_desktop")
    # click near the top-left of the remote screen -> the remote mouse must move there
    c = rd.canvas
    r = c.target_rect()
    fx, fy = 0.1, 0.15
    QTest.mouseMove(c, QPoint(int(r.x() + r.width() * fx), int(r.y() + r.height() * fy)))
    QTest.mouseClick(c, Qt.LeftButton, Qt.NoModifier, QPoint(int(r.x() + r.width() * fx),
                                                              int(r.y() + r.height() * fy)))
    pump(1.0)
    pos = Controller().position
    exp = (m["left"] + fx * m["width"], m["top"] + fy * m["height"])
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
