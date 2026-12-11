"""Remote command shell."""
from __future__ import annotations

import re

from PySide6.QtCore import Qt
from PySide6.QtGui import QFontDatabase, QTextCursor
from PySide6.QtWidgets import QHBoxLayout, QLabel, QLineEdit, QPlainTextEdit, QPushButton, QVBoxLayout, QWidget

ANSI = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(\x07|\x1b\\)|\x1b[()][A-Z0-9]|\x1b[=>]")
MAX_BLOCKS = 5000


class HistoryLine(QLineEdit):
    def __init__(self):
        super().__init__()
        self.history: list = []
        self.pos = 0

    def keyPressEvent(self, e):
        if e.key() == Qt.Key_Up and self.history:
            self.pos = max(0, self.pos - 1)
            self.setText(self.history[self.pos])
        elif e.key() == Qt.Key_Down and self.history:
            self.pos = min(len(self.history), self.pos + 1)
            self.setText(self.history[self.pos] if self.pos < len(self.history) else "")
        else:
            super().keyPressEvent(e)

    def push(self, text):
        if text and (not self.history or self.history[-1] != text):
            self.history.append(text)
        self.pos = len(self.history)


class TerminalTab(QWidget):
    def __init__(self, win):
        super().__init__()
        self.win = win
        self.sid = None
        lay = QVBoxLayout(self)
        self.out = QPlainTextEdit(readOnly=True)
        f = QFontDatabase.systemFont(QFontDatabase.FixedFont)
        f.setPointSize(10)
        self.out.setFont(f)
        self.out.setMaximumBlockCount(MAX_BLOCKS)
        self.out.setStyleSheet("QPlainTextEdit { background: #1e1e1e; color: #dcdcdc; }")
        self.out.setLineWrapMode(QPlainTextEdit.WidgetWidth)
        lay.addWidget(self.out, 1)
        row = QHBoxLayout()
        row.addWidget(QLabel("Command:"))
        self.input = HistoryLine()
        self.input.setFont(f)
        self.input.returnPressed.connect(self.send_line)
        row.addWidget(self.input, 1)
        for text, fn in (("Send", self.send_line), ("Ctrl+C", self.interrupt), ("Clear", self.out.clear),
                         ("Restart shell", self.restart)):
            b = QPushButton(text)
            b.clicked.connect(fn)
            row.addWidget(b)
        lay.addLayout(row)
        self.hint = QLabel("Commands run on the remote computer as the user running the agent. "
                           "Full-screen programs (vim, top) are not supported - use non-interactive options.")
        self.hint.setStyleSheet("color: gray")
        lay.addWidget(self.hint)
        win.bridge.agent_event.connect(self._on_event)
        self._pending_cr = False

    def activate(self):
        if self.sid is None and self.win.online:
            self.open()
        self.input.setFocus()

    def deactivate(self):
        pass

    def open(self):
        self.sid = ""
        self._append("[connecting shell...]\n")
        self.win.bridge.request(self.win.conn, "shell.open", {"cols": 120, "rows": 40}, ok=self._opened,
                                err=self._failed, timeout=120)

    def _opened(self, res):
        self.sid = res["session"]
        self._append(f"[shell started, pid {res.get('pid')}]\n")

    def _failed(self, exc):
        self.sid = None
        self._append(f"[cannot open shell: {exc}]\n")

    def restart(self):
        if self.sid:
            self.win.bridge.request(self.win.conn, "shell.close", {"session": self.sid})
        self.sid = None
        self.open()

    def send_line(self):
        text = self.input.text()
        self.input.push(text)
        self.input.clear()
        if self.sid:
            self.win.bridge.notify(self.win.conn, "shell.input", {"session": self.sid}, (text + "\n").encode())
        elif self.sid is None:
            self._append("[no shell - click 'Restart shell']\n")

    def interrupt(self):
        if self.sid:
            self.win.bridge.notify(self.win.conn, "shell.interrupt", {"session": self.sid})

    def _on_event(self, conn, event, data, payload):
        if conn.id != self.win.agent_id or not self.sid or data.get("session") != self.sid:
            return
        if event == "shell.output":
            self._append(payload.decode("utf-8", "replace"))
        elif event == "shell.exit":
            self._append(f"\n[shell exited with code {data.get('code')}]\n")
            self.sid = None

    def _append(self, text: str):
        text = ANSI.sub("", text).replace("\r\n", "\n")
        text = re.sub(r"[^\n]*\r(?!\n)", "", text)           # carriage-return overwrites
        text = text.replace("\x07", "")
        cur = self.out.textCursor()
        cur.movePosition(QTextCursor.End)
        while "\x08" in text:                                 # backspaces
            i = text.index("\x08")
            if i == 0:
                cur.deletePreviousChar()
                text = text[1:]
            else:
                text = text[:i - 1] + text[i + 1:]
        cur.insertText(text)
        self.out.setTextCursor(cur)
        self.out.ensureCursorVisible()

    def on_disconnect(self):
        if self.sid:
            self._append("\n[agent disconnected]\n")
        self.sid = None

    def close_session(self):
        if self.sid and self.win.online:
            self.win.bridge.request(self.win.conn, "shell.close", {"session": self.sid})
        self.sid = None
        try:
            self.win.bridge.agent_event.disconnect(self._on_event)
        except (RuntimeError, TypeError):
            pass
