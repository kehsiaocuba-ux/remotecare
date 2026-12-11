"""Remote desktop window (view / control)."""
from __future__ import annotations

import time

from PySide6.QtCore import QPointF, QRectF, QSize, Qt, QTimer, Signal
from PySide6.QtGui import QAction, QColor, QGuiApplication, QImage, QKeySequence, QPainter, QPen, QPolygonF
from PySide6.QtWidgets import (QComboBox, QFileDialog, QLabel, QMainWindow, QMenu, QMessageBox, QScrollArea,
                               QToolBar, QToolButton, QWidget)

from . import keymap
from .util import std_icon


class DesktopCanvas(QWidget):
    """Displays the remote framebuffer and turns local input into protocol events."""

    mouse_event = Signal(dict)
    key_event = Signal(str, dict)     # kind ("key"/"text"), params

    def __init__(self, parent=None):
        super().__init__(parent)
        self.fb: QImage | None = None
        self.cursor = None
        self.control = False
        self.fit = True
        self.message = "Connecting..."
        self._pending_move = None
        self._pressed = set()
        self._move_timer = QTimer(self, singleShot=True, interval=15, timeout=self._flush_move)
        self.setFocusPolicy(Qt.StrongFocus)
        self.setMouseTracking(True)
        self.setAttribute(Qt.WA_OpaquePaintEvent)
        self.setMinimumSize(320, 200)

    # ------------------------------------------------------------ drawing
    def apply_frame(self, data: dict, payload: bytes) -> None:
        w, h = data.get("w"), data.get("h")
        if w and h and (self.fb is None or self.fb.width() != w or self.fb.height() != h):
            self.fb = QImage(w, h, QImage.Format_RGB32)
            self.fb.fill(Qt.black)
            self.message = ""
            if not self.fit:
                self.setFixedSize(w, h)
        if self.fb is not None and data.get("rects"):
            p = QPainter(self.fb)
            off = 0
            for x, y, rw, rh, n in data["rects"]:
                img = QImage.fromData(payload[off:off + n], "JPG")
                off += n
                if not img.isNull():
                    p.drawImage(x, y, img)
            p.end()
        if "cursor" in data:
            self.cursor = data.get("cursor")
        self.update()

    def target_rect(self) -> QRectF:
        if self.fb is None:
            return QRectF()
        fw, fh = self.fb.width(), self.fb.height()
        if not self.fit:
            return QRectF(0, 0, fw, fh)
        s = min(self.width() / fw, self.height() / fh)
        tw, th = fw * s, fh * s
        return QRectF((self.width() - tw) / 2, (self.height() - th) / 2, tw, th)

    def paintEvent(self, ev):
        p = QPainter(self)
        p.fillRect(self.rect(), QColor(32, 32, 36))
        if self.fb is None:
            p.setPen(Qt.white)
            p.drawText(self.rect(), Qt.AlignCenter, self.message)
            return
        r = self.target_rect()
        p.setRenderHint(QPainter.SmoothPixmapTransform, r.width() != self.fb.width())
        p.drawImage(r, self.fb)
        if self.cursor and not self.control:   # in control mode the local cursor is shown
            cx = r.x() + self.cursor[0] * r.width()
            cy = r.y() + self.cursor[1] * r.height()
            arrow = QPolygonF([QPointF(cx, cy), QPointF(cx, cy + 16), QPointF(cx + 4, cy + 12),
                               QPointF(cx + 7, cy + 18), QPointF(cx + 9, cy + 17), QPointF(cx + 6, cy + 11),
                               QPointF(cx + 11, cy + 11)])
            p.setRenderHint(QPainter.Antialiasing)
            p.setPen(QPen(Qt.black, 1))
            p.setBrush(Qt.white)
            p.drawPolygon(arrow)
        if self.message:
            p.fillRect(QRectF(0, 0, self.width(), 28), QColor(180, 40, 40, 220))
            p.setPen(Qt.white)
            p.drawText(QRectF(0, 0, self.width(), 28), Qt.AlignCenter, self.message)

    def set_fit(self, fit: bool) -> None:
        self.fit = fit
        if fit:
            self.setMinimumSize(320, 200)
            self.setMaximumSize(QSize(16777215, 16777215))
        elif self.fb is not None:
            self.setFixedSize(self.fb.width(), self.fb.height())
        self.update()

    def sizeHint(self):
        return QSize(1280, 760)

    # -------------------------------------------------------------- input
    def _norm(self, pos):
        r = self.target_rect()
        if r.isEmpty():
            return None
        nx = (pos.x() - r.x()) / r.width()
        ny = (pos.y() - r.y()) / r.height()
        if not (0 <= nx <= 1 and 0 <= ny <= 1):
            return None
        return round(nx, 5), round(ny, 5)

    @staticmethod
    def _button(b) -> str | None:
        return {Qt.LeftButton: "left", Qt.RightButton: "right", Qt.MiddleButton: "middle"}.get(b)

    def _flush_move(self):
        if self._pending_move:
            self.mouse_event.emit({"action": "move", "x": self._pending_move[0], "y": self._pending_move[1]})
            self._pending_move = None

    def mouseMoveEvent(self, ev):
        if not self.control:
            return
        n = self._norm(ev.position())
        if n:
            self._pending_move = n
            if not self._move_timer.isActive():
                self._move_timer.start()

    def mousePressEvent(self, ev):
        self.setFocus()
        if not self.control:
            return
        n, b = self._norm(ev.position()), self._button(ev.button())
        if n and b:
            self._flush_move()
            self.mouse_event.emit({"action": "down", "x": n[0], "y": n[1], "button": b})

    def mouseDoubleClickEvent(self, ev):
        self.mousePressEvent(ev)

    def mouseReleaseEvent(self, ev):
        if not self.control:
            return
        n, b = self._norm(ev.position()), self._button(ev.button())
        if b:
            self._flush_move()
            params = {"action": "up", "button": b}
            if n:
                params.update(x=n[0], y=n[1])
            self.mouse_event.emit(params)

    def wheelEvent(self, ev):
        if not self.control:
            return
        d = ev.angleDelta()
        dy, dx = round(d.y() / 120), round(d.x() / 120)
        if dx or dy:
            self.mouse_event.emit({"action": "scroll", "dx": dx, "dy": dy})

    def focusNextPrevChild(self, nxt):
        return False          # keep Tab for the remote computer

    def keyPressEvent(self, ev):
        if not self.control:
            return super().keyPressEvent(ev)
        kind, val = keymap.translate(ev)
        if kind == "text":
            self.key_event.emit("text", {"text": val})
        elif kind == "key":
            self._pressed.add(val)
            self.key_event.emit("key", {"key": val, "down": True})

    def keyReleaseEvent(self, ev):
        if not self.control or ev.isAutoRepeat():
            return
        kind, val = keymap.translate(ev)
        if kind == "key":
            self._pressed.discard(val)
            self.key_event.emit("key", {"key": val, "down": False})

    def release_all(self):
        for k in list(self._pressed):
            self.key_event.emit("key", {"key": k, "down": False})
        self._pressed.clear()

    def focusOutEvent(self, ev):
        self.release_all()       # never leave modifiers stuck on the remote side
        super().focusOutEvent(ev)


class RemoteDesktopWindow(QMainWindow):
    QUALITIES = [("Low (fast)", 40), ("Medium", 65), ("High", 80), ("Best", 92)]
    FPS = [5, 10, 15, 20, 30]
    SCALES = [("100%", 1.0), ("75%", 0.75), ("50%", 0.5), ("33%", 0.33)]

    def __init__(self, bridge, conn, control: bool, parent=None):
        super().__init__(parent)
        self.setAttribute(Qt.WA_DeleteOnClose)
        self.bridge, self.conn = bridge, conn
        self.sid = None
        self.closing = False
        self._frames = 0
        self._bytes = 0
        self._fps_txt = ""
        self.setWindowTitle(f"Remote desktop - {conn.name}")
        self.canvas = DesktopCanvas()
        self.scroll = QScrollArea()
        self.scroll.setWidget(self.canvas)
        self.scroll.setWidgetResizable(True)
        self.scroll.setAlignment(Qt.AlignCenter)
        self.setCentralWidget(self.scroll)
        self.canvas.mouse_event.connect(lambda p: self._input("mouse", p))
        self.canvas.key_event.connect(self._input)
        self._build_toolbar(control)
        self.status = QLabel()
        self.statusBar().addPermanentWidget(self.status)
        self._stats_timer = QTimer(self, interval=1000, timeout=self._update_stats)
        self._stats_timer.start()
        bridge.agent_event.connect(self._on_event)
        bridge.agent_disconnected.connect(self._on_disconnect)
        self.resize(1300, 820)
        bridge.request(conn, "screen.monitors", ok=self._got_monitors, err=self._failed)

    # ---------------------------------------------------------------- UI
    def _build_toolbar(self, control: bool):
        tb = QToolBar("Remote desktop")
        tb.setMovable(False)
        self.addToolBar(tb)
        self.act_control = QAction("Control", self, checkable=True, checked=control)
        self.act_control.setToolTip("Toggle between view-only and full control")
        self.act_control.toggled.connect(self._toggle_control)
        tb.addAction(self.act_control)
        tb.addSeparator()
        tb.addWidget(QLabel(" Screen: "))
        self.cb_monitor = QComboBox()
        self.cb_monitor.setSizeAdjustPolicy(QComboBox.AdjustToContents)
        self.cb_monitor.currentIndexChanged.connect(self._config_changed)
        tb.addWidget(self.cb_monitor)
        tb.addWidget(QLabel(" Quality: "))
        self.cb_quality = QComboBox()
        for label, q in self.QUALITIES:
            self.cb_quality.addItem(label, q)
        self.cb_quality.setCurrentIndex(1)
        self.cb_quality.currentIndexChanged.connect(self._config_changed)
        tb.addWidget(self.cb_quality)
        tb.addWidget(QLabel(" FPS: "))
        self.cb_fps = QComboBox()
        for f in self.FPS:
            self.cb_fps.addItem(str(f), f)
        self.cb_fps.setCurrentIndex(2)
        self.cb_fps.currentIndexChanged.connect(self._config_changed)
        tb.addWidget(self.cb_fps)
        tb.addWidget(QLabel(" Resolution: "))
        self.cb_scale = QComboBox()
        for label, s in self.SCALES:
            self.cb_scale.addItem(label, s)
        self.cb_scale.currentIndexChanged.connect(self._config_changed)
        tb.addWidget(self.cb_scale)
        tb.addSeparator()
        self.act_fit = QAction("Fit to window", self, checkable=True, checked=True)
        self.act_fit.toggled.connect(self._toggle_fit)
        tb.addAction(self.act_fit)

        keys_btn = QToolButton(text="Send keys", popupMode=QToolButton.InstantPopup)
        keys_menu = QMenu(keys_btn)
        for label, keys in keymap.COMBOS:
            keys_menu.addAction(label, lambda k=keys: self._input("combo", {"keys": k}))
        keys_btn.setMenu(keys_menu)
        tb.addWidget(keys_btn)
        self.keys_btn = keys_btn

        self.is_android = self.conn.info.get("agent_platform") == "android"
        self.android_btn = None
        if self.is_android:
            ab = QToolButton(text="Android", popupMode=QToolButton.InstantPopup)
            am = QMenu(ab)
            for label, action in (("Back", "back"), ("Home", "home"), ("Recent apps", "recents"),
                                  ("Notifications", "notifications"), ("Quick settings", "quick_settings"),
                                  ("Power menu", "power_dialog"), ("Lock screen", "lock_screen"),
                                  ("Take screenshot", "screenshot")):
                am.addAction(label, lambda a=action: self._input("action", {"action": a}))
            ab.setMenu(am)
            tb.addWidget(ab)
            self.android_btn = ab

        clip_btn = QToolButton(text="Clipboard", popupMode=QToolButton.InstantPopup)
        clip_menu = QMenu(clip_btn)
        clip_menu.addAction("Send my clipboard to remote", self._clip_send)
        clip_menu.addAction("Get remote clipboard", self._clip_get)
        clip_menu.addAction("Type my clipboard text (for login screens)", self._clip_type)
        clip_btn.setMenu(clip_menu)
        tb.addWidget(clip_btn)
        self.clip_btn = clip_btn

        tb.addSeparator()
        tb.addAction(std_icon("SP_BrowserReload"), "Refresh", self._refresh)
        tb.addAction(std_icon("SP_DialogSaveButton"), "Save screenshot", self._screenshot)
        fs = QAction("Full screen", self, shortcut=QKeySequence("Ctrl+Alt+F"), checkable=True)
        fs.toggled.connect(lambda on: self.showFullScreen() if on else self.showNormal())
        tb.addAction(fs)
        self._apply_control_ui(control)

    def _apply_control_ui(self, control: bool):
        self.canvas.control = control
        self.keys_btn.setEnabled(control)
        self.clip_btn.setEnabled(control)
        if self.android_btn is not None:
            self.android_btn.setEnabled(control)
            if control:
                self.statusBar().showMessage("Android: click = tap, drag = swipe, hold = long press, "
                                             "right click = Back, wheel = scroll, type to enter text", 15000)
        self.canvas.update()
        mode = "CONTROL" if control else "VIEW ONLY"
        self.setWindowTitle(f"Remote desktop - {self.conn.name} [{mode}]")
        if control:
            self.canvas.setFocus()

    # ---------------------------------------------------------- protocol
    def _got_monitors(self, res):
        mons = res.get("monitors", [])
        self.cb_monitor.blockSignals(True)
        for m in mons:
            self.cb_monitor.addItem(m["label"], m["index"])
        self.cb_monitor.setCurrentIndex(1 if len(mons) > 1 else 0)
        self.cb_monitor.blockSignals(False)
        if res.get("warning"):
            self.statusBar().showMessage(res["warning"], 20000)
        self.canvas.message = ("Waiting for the remote user to accept..."
                               if self._needs_consent() else "Starting...")
        self.canvas.update()
        params = self._params()
        params["control"] = self.act_control.isChecked()
        self.bridge.request(self.conn, "screen.start", params, ok=self._started, err=self._failed, timeout=180)

    def _needs_consent(self) -> bool:
        if self.conn.info.get("agent_platform") == "android":
            return True        # Android always shows its own screen-capture approval dialog
        c = self.conn.info.get("policy", {}).get("consent_for", [])
        return ("control" if self.act_control.isChecked() else "view") in c

    def _params(self) -> dict:
        return {"monitor": self.cb_monitor.currentData() if self.cb_monitor.count() else 1,
                "quality": self.cb_quality.currentData(), "fps": self.cb_fps.currentData(),
                "scale": self.cb_scale.currentData()}

    def _started(self, res):
        if self.closing:
            self.bridge.request(self.conn, "screen.stop", {"session": res["session"]})
            return
        self.sid = res["session"]
        self.canvas.message = ""
        if res.get("warning"):
            self.statusBar().showMessage(res["warning"], 20000)

    def _failed(self, exc):
        self.canvas.message = f"Remote desktop unavailable: {exc}"
        self.canvas.update()
        QMessageBox.warning(self, "Remote desktop", str(exc))

    def _on_event(self, conn, event, data, payload):
        if conn.id != self.conn.id or data.get("session") != self.sid or self.sid is None:
            return
        if event == "screen.frame":
            self.canvas.apply_frame(data, payload)
            if payload:
                self._frames += 1
                self._bytes += len(payload)
                self.bridge.notify(self.conn, "screen.ack", {"session": self.sid, "seq": data.get("seq")})
        elif event == "screen.stopped":
            self.canvas.message = f"Session ended: {data.get('reason', '')}"
            self.sid = None
            self.canvas.update()

    def _on_disconnect(self, conn):
        if conn.id == self.conn.id:
            self.sid = None
            self.canvas.message = "Agent disconnected"
            self.canvas.update()

    def _input(self, kind: str, params: dict):
        if self.sid and self.canvas.control:
            params = dict(params, session=self.sid)
            self.bridge.notify(self.conn, f"input.{kind}", params)

    def _config_changed(self, *_):
        if self.sid:
            self.bridge.notify(self.conn, "screen.config", dict(self._params(), session=self.sid))

    def _toggle_control(self, on: bool):
        if not self.sid:
            self._apply_control_ui(on)
            return
        if on:
            self.statusBar().showMessage("Requesting control...")

        def ok(res):
            self._apply_control_ui(res.get("control", False))
            self.statusBar().clearMessage()

        def err(exc):
            self.act_control.blockSignals(True)
            self.act_control.setChecked(False)
            self.act_control.blockSignals(False)
            self._apply_control_ui(False)
            QMessageBox.warning(self, "Control", str(exc))
        if not on:
            self.canvas.release_all()
        self.bridge.request(self.conn, "screen.set_control", {"session": self.sid, "control": on},
                            ok=ok, err=err, timeout=180)

    def _toggle_fit(self, fit: bool):
        self.scroll.setWidgetResizable(fit)
        self.canvas.set_fit(fit)

    def _refresh(self):
        if self.sid:
            self.bridge.notify(self.conn, "screen.refresh", {"session": self.sid})

    def _screenshot(self):
        if self.canvas.fb is None:
            return
        fn, _ = QFileDialog.getSaveFileName(self, "Save screenshot",
                                            f"{self.conn.name}-{time.strftime('%Y%m%d-%H%M%S')}.png",
                                            "PNG image (*.png)")
        if fn:
            self.canvas.fb.save(fn, "PNG")

    def _clip_send(self):
        text = QGuiApplication.clipboard().text()
        if self.sid:
            self.bridge.request(self.conn, "clipboard.set", {"session": self.sid, "text": text},
                                ok=lambda r: self.statusBar().showMessage("Clipboard sent", 3000),
                                err=lambda e: QMessageBox.warning(self, "Clipboard", str(e)))

    def _clip_get(self):
        if self.sid:
            def ok(res):
                QGuiApplication.clipboard().setText(res.get("text", ""))
                self.statusBar().showMessage("Remote clipboard copied to your clipboard", 3000)
            self.bridge.request(self.conn, "clipboard.get", {"session": self.sid}, ok=ok,
                                err=lambda e: QMessageBox.warning(self, "Clipboard", str(e)))

    def _clip_type(self):
        text = QGuiApplication.clipboard().text()
        if text:
            self._input("text", {"text": text})

    def _update_stats(self):
        if self.canvas.fb is not None:
            mode = "control" if self.canvas.control else "view only"
            self.status.setText(f"{mode} | {self._frames} fps | {self._bytes / 1024:.0f} KB/s | "
                                f"{self.canvas.fb.width()}x{self.canvas.fb.height()}")
        self._frames = self._bytes = 0

    def closeEvent(self, ev):
        self.closing = True
        self.canvas.release_all()
        if self.sid:
            self.bridge.request(self.conn, "screen.stop", {"session": self.sid})
            self.sid = None
        try:
            self.bridge.agent_event.disconnect(self._on_event)
            self.bridge.agent_disconnected.disconnect(self._on_disconnect)
        except (RuntimeError, TypeError):
            pass
        super().closeEvent(ev)
