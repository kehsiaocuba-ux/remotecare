# ===== PART 3 of 6: console tabs + packaging + tests =====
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

W 'remotecare\console\ui\agent_window.py' @'
"""Per-computer management window (overview, processes, files, terminal)."""
from __future__ import annotations

from PySide6.QtCore import Qt
from PySide6.QtWidgets import QLabel, QMainWindow, QTabWidget, QToolBar, QVBoxLayout, QWidget

from .files_tab import FilesTab
from .overview_tab import OverviewTab
from .processes_tab import ProcessesTab
from .terminal_tab import TerminalTab
from .util import std_icon


class AgentWindow(QMainWindow):
    def __init__(self, main, bridge, agent_id: str, conn=None, info=None):
        super().__init__()
        self.setAttribute(Qt.WA_DeleteOnClose)
        self.main = main
        self.bridge = bridge
        self.agent_id = agent_id
        self.conn = conn
        self.info = conn.info if conn else (info or {})
        self.setWindowTitle(f"{self.info.get('name', agent_id)} - RemoteCare")

        tb = QToolBar("Actions")
        tb.setMovable(False)
        tb.setToolButtonStyle(Qt.ToolButtonTextBesideIcon)
        self.addToolBar(tb)
        self.act_view = tb.addAction(std_icon("SP_DesktopIcon"), "View screen",
                                     lambda: main.open_desktop(self.agent_id, control=False))
        self.act_control = tb.addAction(std_icon("SP_ComputerIcon"), "Control screen",
                                        lambda: main.open_desktop(self.agent_id, control=True))

        central = QWidget()
        lay = QVBoxLayout(central)
        lay.setContentsMargins(4, 4, 4, 4)
        self.banner = QLabel()
        self.banner.setStyleSheet("background:#b33; color:white; padding:6px; font-weight:bold")
        self.banner.hide()
        lay.addWidget(self.banner)
        self.tabs = QTabWidget()
        self.overview = OverviewTab(self)
        self.processes = ProcessesTab(self)
        self.files = FilesTab(self)
        self.terminal = TerminalTab(self)
        self.tabs.addTab(self.overview, std_icon("SP_MessageBoxInformation"), "Overview")
        self.tabs.addTab(self.processes, std_icon("SP_FileDialogListView"), "Processes")
        self.tabs.addTab(self.files, std_icon("SP_DirIcon"), "Files")
        self.tabs.addTab(self.terminal, std_icon("SP_CommandLink"), "Terminal")
        self.tabs.currentChanged.connect(self._tab_changed)
        self._current = None
        lay.addWidget(self.tabs)
        self.setCentralWidget(central)
        bridge.agent_connected.connect(self._on_connect)
        bridge.agent_disconnected.connect(self._on_disconnect)
        self._apply_capabilities()
        self.resize(1150, 760)
        self._tab_changed(0)

    @property
    def online(self) -> bool:
        return self.conn is not None and not self.conn.closed

    def _apply_capabilities(self):
        caps = set(self.info.get("capabilities", []))
        pol = self.info.get("policy", {})
        self.tabs.setTabEnabled(1, self.online and "processes" in caps and pol.get("processes", True))
        self.tabs.setTabEnabled(2, self.online and "files" in caps and pol.get("files", True))
        self.tabs.setTabEnabled(3, self.online and "shell" in caps and pol.get("shell", True))
        self.act_view.setEnabled(self.online and "screen" in caps and pol.get("view", True))
        self.act_control.setEnabled(self.online and "screen" in caps and pol.get("control", True))
        if self.online:
            self.banner.hide()
        else:
            self.banner.setText("This computer is offline. Waiting for the agent to reconnect...")
            self.banner.show()

    def open_tab(self, name: str):
        tab = {"overview": self.overview, "processes": self.processes, "files": self.files,
               "terminal": self.terminal}[name]
        if self.tabs.isTabEnabled(self.tabs.indexOf(tab)):
            self.tabs.setCurrentWidget(tab)

    def show_in_files(self, path):
        self.tabs.setCurrentWidget(self.files)
        self.files.show_path(path)

    def _tab_changed(self, idx):
        if self._current is not None:
            self._current.deactivate()
        self._current = self.tabs.widget(idx)
        if self.online or self._current is self.overview:
            self._current.activate()

    def _on_connect(self, conn):
        if conn.id == self.agent_id:
            self.conn = conn
            self.info = conn.info
            self._apply_capabilities()
            self.files._started = False
            self._tab_changed(self.tabs.currentIndex())

    def _on_disconnect(self, conn):
        if conn.id == self.agent_id and conn is self.conn:
            self.terminal.on_disconnect()
            self.processes.deactivate()
            self._apply_capabilities()

    def closeEvent(self, ev):
        self.processes.deactivate()
        self.terminal.close_session()
        for sig, slot in ((self.bridge.agent_connected, self._on_connect),
                          (self.bridge.agent_disconnected, self._on_disconnect)):
            try:
                sig.disconnect(slot)
            except (RuntimeError, TypeError):
                pass
        self.main.agent_window_closed(self.agent_id)
        super().closeEvent(ev)
'@

W 'remotecare\console\ui\overview_tab.py' @'
"""System information overview."""
from __future__ import annotations

import html
import time

from PySide6.QtWidgets import QHBoxLayout, QPushButton, QTextBrowser, QVBoxLayout, QWidget

from .util import fmt_time, human_bytes, human_duration


def _bar(pct: float) -> str:
    pct = max(0.0, min(100.0, float(pct or 0)))
    color = "#3c9" if pct < 70 else ("#e90" if pct < 90 else "#d33")
    return (f'<table width="200" cellspacing="0" cellpadding="0" style="border:1px solid #888"><tr>'
            f'<td width="{max(1, int(pct * 2))}" bgcolor="{color}">&nbsp;</td><td></td></tr></table>')


class OverviewTab(QWidget):
    def __init__(self, win):
        super().__init__()
        self.win = win
        lay = QVBoxLayout(self)
        top = QHBoxLayout()
        b = QPushButton("Refresh")
        b.clicked.connect(self.refresh)
        top.addStretch(1)
        top.addWidget(b)
        lay.addLayout(top)
        self.view = QTextBrowser()
        lay.addWidget(self.view)

    def activate(self):
        self.refresh()

    def deactivate(self):
        pass

    def refresh(self):
        if not self.win.online:
            self.render_offline()
            return
        self.win.bridge.request(self.win.conn, "sys.info", ok=self.render,
                                err=lambda e: self.view.setHtml(f"<p>Error: {html.escape(str(e))}</p>"))

    def render_offline(self):
        info = self.win.info
        self.view.setHtml(f"<h2>{html.escape(info.get('name', ''))}</h2><p><b>Offline.</b> "
                          f"{html.escape(info.get('os_version', ''))}</p>")

    def render(self, d: dict):
        e = html.escape
        info = self.win.conn.info
        rows = [
            ("Computer", d.get("hostname")), ("Operating system", d.get("platform")),
            ("OS version", d.get("version")), ("Architecture", d.get("machine")),
            ("Processor", f"{d.get('processor')} - {d.get('cpu_physical')} cores / {d.get('cpu_logical')} threads"
             + (f" @ {d['cpu_freq_mhz']:.0f} MHz" if d.get("cpu_freq_mhz") else "")),
            ("Boot time", f"{fmt_time(d.get('boot_time'))} (up {human_duration(time.time() - d.get('boot_time', time.time()))})"),
            ("Agent", f"{info.get('agent_version')} ({info.get('agent_platform')}), PID {d.get('agent_pid')}, "
                      f"user {info.get('user')}"),
            ("Connected from", self.win.conn.address),
        ]
        if d.get("battery"):
            rows.append(("Battery", f"{d['battery']['percent']:.0f}% {'(charging)' if d['battery']['plugged'] else ''}"))
        h = [f"<h2>{e(info.get('name', ''))}</h2><table cellpadding='3'>"]
        h += [f"<tr><td><b>{e(k)}</b></td><td>{e(str(v))}</td></tr>" for k, v in rows]
        h.append("</table><h3>Usage</h3><table cellpadding='3'>")
        h.append(f"<tr><td><b>CPU</b></td><td>{_bar(d.get('cpu_percent'))}</td><td>{d.get('cpu_percent')}%</td></tr>")
        h.append(f"<tr><td><b>Memory</b></td><td>{_bar(d.get('mem_percent'))}</td>"
                 f"<td>{human_bytes(d.get('mem_used'))} / {human_bytes(d.get('mem_total'))}</td></tr>")
        if d.get("swap_total"):
            pct = 100 * d["swap_used"] / d["swap_total"]
            h.append(f"<tr><td><b>Swap</b></td><td>{_bar(pct)}</td>"
                     f"<td>{human_bytes(d['swap_used'])} / {human_bytes(d['swap_total'])}</td></tr>")
        h.append("</table><h3>Disks</h3><table cellpadding='3'>")
        for dk in d.get("disks", []):
            h.append(f"<tr><td><b>{e(dk['mount'])}</b> <small>{e(dk['device'])} {e(dk['fstype'])}</small></td>"
                     f"<td>{_bar(dk['percent'])}</td><td>{human_bytes(dk['free'])} free of "
                     f"{human_bytes(dk['total'])}</td></tr>")
        h.append("</table><h3>Network</h3><table cellpadding='3'>")
        for n in d.get("network", []):
            h.append(f"<tr><td><b>{e(n['name'])}</b></td><td>{'up' if n.get('up') else 'down'}</td>"
                     f"<td>{e(', '.join(n.get('addresses', [])))}</td><td>{e(n.get('mac', ''))}</td></tr>")
        h.append("</table><h3>Logged-in users</h3><ul>")
        for u in d.get("users", []):
            h.append(f"<li>{e(u['name'])} {e(u.get('terminal') or '')} {e(u.get('host') or '')} "
                     f"since {fmt_time(u.get('started'))}</li>")
        h.append("</ul>")
        self.view.setHtml("".join(h))
'@

W 'remotecare\console\ui\processes_tab.py' @'
"""Remote process manager (task-manager-like)."""
from __future__ import annotations

from PySide6.QtCore import QAbstractTableModel, QModelIndex, QSortFilterProxyModel, Qt, QTimer
from PySide6.QtGui import QGuiApplication
from PySide6.QtWidgets import (QAbstractItemView, QCheckBox, QDialog, QDialogButtonBox, QFormLayout, QHBoxLayout,
                               QHeaderView, QLabel, QLineEdit, QMenu, QMessageBox, QPushButton,
                               QTableView, QTreeWidget, QTreeWidgetItem, QVBoxLayout, QWidget)

from .util import fmt_time, human_bytes

PRIORITIES = [("Idle / lowest", "idle"), ("Below normal", "below_normal"), ("Normal", "normal"),
              ("Above normal", "above_normal"), ("High", "high"), ("Realtime", "realtime")]


class ProcessModel(QAbstractTableModel):
    COLS = [("PID", "pid"), ("Name", "name"), ("User", "user"), ("CPU %", "cpu"), ("Memory", "rss"),
            ("Threads", "threads"), ("Status", "status"), ("Started", "started"), ("Command line", "cmdline")]

    def __init__(self):
        super().__init__()
        self.rows: list = []

    def set_rows(self, rows):
        self.beginResetModel()
        self.rows = rows
        self.endResetModel()

    def rowCount(self, parent=QModelIndex()):
        return 0 if parent.isValid() else len(self.rows)

    def columnCount(self, parent=QModelIndex()):
        return len(self.COLS)

    def headerData(self, section, orientation, role=Qt.DisplayRole):
        if orientation == Qt.Horizontal and role == Qt.DisplayRole:
            return self.COLS[section][0]
        return None

    def data(self, index, role=Qt.DisplayRole):
        row = self.rows[index.row()]
        key = self.COLS[index.column()][1]
        v = row.get(key)
        if role == Qt.DisplayRole:
            if key == "rss":
                return human_bytes(v)
            if key == "started":
                return fmt_time(v)
            if key == "cpu":
                return f"{v:.1f}" if v is not None else ""
            return "" if v is None else str(v)
        if role == Qt.UserRole:
            return v if v is not None else (0 if key in ("pid", "cpu", "rss", "threads", "started") else "")
        if role == Qt.TextAlignmentRole and key in ("pid", "cpu", "rss", "threads"):
            return int(Qt.AlignRight | Qt.AlignVCenter)
        if role == Qt.ToolTipRole and key == "cmdline":
            return v
        return None


class ProcessFilter(QSortFilterProxyModel):
    def __init__(self):
        super().__init__()
        self.setSortRole(Qt.UserRole)
        self.text = ""

    def set_text(self, t):
        self.text = t.lower().strip()
        self.invalidateFilter()

    def filterAcceptsRow(self, r, parent):
        if not self.text:
            return True
        row = self.sourceModel().rows[r]
        return (self.text in str(row.get("pid")) or self.text in (row.get("name") or "").lower()
                or self.text in (row.get("user") or "").lower() or self.text in (row.get("cmdline") or "").lower())

    def lessThan(self, a, b):
        va, vb = a.data(Qt.UserRole), b.data(Qt.UserRole)
        try:
            return va < vb
        except TypeError:
            return str(va) < str(vb)


class ProcessesTab(QWidget):
    def __init__(self, win):
        super().__init__()
        self.win = win
        self.loading = False
        lay = QVBoxLayout(self)
        top = QHBoxLayout()
        self.filter = QLineEdit(placeholderText="Filter by name, PID, user or command line...")
        self.filter.setClearButtonEnabled(True)
        top.addWidget(self.filter, 1)
        self.auto = QCheckBox("Auto refresh", checked=True)
        top.addWidget(self.auto)
        btn_refresh = QPushButton("Refresh")
        btn_refresh.clicked.connect(self.refresh)
        top.addWidget(btn_refresh)
        btn_run = QPushButton("Run new process...")
        btn_run.clicked.connect(self.run_new)
        top.addWidget(btn_run)
        self.btn_end = QPushButton("End process")
        self.btn_end.clicked.connect(lambda: self.kill(force=False))
        top.addWidget(self.btn_end)
        lay.addLayout(top)

        self.model = ProcessModel()
        self.proxy = ProcessFilter()
        self.proxy.setSourceModel(self.model)
        self.filter.textChanged.connect(self.proxy.set_text)
        self.view = QTableView()
        self.view.setModel(self.proxy)
        self.view.setSortingEnabled(True)
        self.view.sortByColumn(3, Qt.DescendingOrder)
        self.view.setSelectionBehavior(QAbstractItemView.SelectRows)
        self.view.setSelectionMode(QAbstractItemView.ExtendedSelection)
        self.view.verticalHeader().hide()
        self.view.verticalHeader().setDefaultSectionSize(22)
        self.view.setAlternatingRowColors(True)
        hh = self.view.horizontalHeader()
        hh.setStretchLastSection(True)
        for col, w in enumerate([70, 200, 140, 70, 90, 70, 80, 150]):
            self.view.setColumnWidth(col, w)
        hh.setSectionResizeMode(QHeaderView.Interactive)
        self.view.setContextMenuPolicy(Qt.CustomContextMenu)
        self.view.customContextMenuRequested.connect(self.context_menu)
        self.view.doubleClicked.connect(lambda _i: self.details())
        lay.addWidget(self.view)
        self.summary = QLabel()
        lay.addWidget(self.summary)
        self.timer = QTimer(self, interval=3000, timeout=self._tick)

    # ---------------------------------------------------------- data
    def activate(self):
        self.refresh()
        self.timer.start()

    def deactivate(self):
        self.timer.stop()

    def _tick(self):
        if self.auto.isChecked() and self.isVisible():
            self.refresh()

    def refresh(self):
        if self.loading or not self.win.online:
            return
        self.loading = True
        self.win.bridge.request(self.win.conn, "proc.list", ok=self._loaded, err=self._error)

    def _loaded(self, res):
        self.loading = False
        selected = set(self.selected_pids())
        vscroll = self.view.verticalScrollBar().value()
        procs = res.get("processes", [])
        self.model.set_rows(procs)
        sel = self.view.selectionModel()
        for r in range(self.proxy.rowCount()):
            idx = self.proxy.index(r, 0)
            if idx.data(Qt.UserRole) in selected:
                sel.select(idx, sel.SelectionFlag.Select | sel.SelectionFlag.Rows)
        self.view.verticalScrollBar().setValue(vscroll)
        total_cpu = sum(p.get("cpu") or 0 for p in procs)
        total_mem = sum(p.get("rss") or 0 for p in procs)
        self.summary.setText(f"{len(procs)} processes  |  CPU {min(total_cpu, 100):.0f}%  |  "
                             f"Resident memory {human_bytes(total_mem)}")

    def _error(self, exc):
        self.loading = False
        self.auto.setChecked(False)
        self.summary.setText(f"Error: {exc}")

    def selected_rows(self):
        rows = {i.row() for i in self.view.selectionModel().selectedRows()}
        return [self.model.rows[self.proxy.mapToSource(self.proxy.index(r, 0)).row()] for r in sorted(rows)]

    def selected_pids(self):
        return [r["pid"] for r in self.selected_rows()]

    # ------------------------------------------------------- actions
    def context_menu(self, pos):
        rows = self.selected_rows()
        if not rows:
            return
        m = QMenu(self)
        m.addAction("Details...", self.details)
        m.addSeparator()
        m.addAction("End process (graceful)", lambda: self.kill(False))
        m.addAction("Kill process (force)", lambda: self.kill(True))
        m.addAction("Kill process tree", lambda: self.kill(True, tree=True))
        m.addSeparator()
        m.addAction("Suspend", lambda: self._each("proc.suspend"))
        m.addAction("Resume", lambda: self._each("proc.resume"))
        pm = m.addMenu("Set priority")
        for label, level in PRIORITIES:
            pm.addAction(label, lambda lv=level: self._each("proc.priority", level=lv))
        m.addSeparator()
        m.addAction("Copy command line", lambda: QGuiApplication.clipboard().setText(
            "\n".join(r.get("cmdline") or r.get("exe") or "" for r in rows)))
        m.addAction("Open containing folder in Files tab", lambda: self.win.show_in_files(rows[0].get("exe")))
        m.exec(self.view.viewport().mapToGlobal(pos))

    def _each(self, method, **extra):
        for pid in self.selected_pids():
            self.win.bridge.request(self.win.conn, method, dict(extra, pid=pid), ok=lambda _r: self.refresh(),
                                    err=lambda e: QMessageBox.warning(self, "Process", str(e)))

    def kill(self, force: bool, tree: bool = False):
        rows = self.selected_rows()
        if not rows:
            return
        names = ", ".join(f"{r['name']} ({r['pid']})" for r in rows[:8])
        verb = "Kill" if force else "End"
        if QMessageBox.question(self, f"{verb} process", f"{verb} {names}{' and children' if tree else ''}?") \
                != QMessageBox.Yes:
            return
        for r in rows:
            self.win.bridge.request(self.win.conn, "proc.kill", {"pid": r["pid"], "force": force, "tree": tree},
                                    ok=self._killed, err=lambda e: QMessageBox.warning(self, "Process", str(e)))

    def _killed(self, res):
        if res.get("alive"):
            QMessageBox.information(self, "Process", f"Still running: {res['alive']}. Try 'Kill (force)'.")
        self.refresh()

    def run_new(self):
        dlg = QDialog(self)
        dlg.setWindowTitle("Run new process")
        form = QFormLayout(dlg)
        cmd = QLineEdit(placeholderText="e.g. notepad.exe, open -a Safari, systemctl restart nginx")
        cwd = QLineEdit(placeholderText="(optional) working directory")
        hidden = QCheckBox("Hidden window (Windows)")
        form.addRow("Command:", cmd)
        form.addRow("Directory:", cwd)
        form.addRow(hidden)
        bb = QDialogButtonBox(QDialogButtonBox.Ok | QDialogButtonBox.Cancel)
        bb.accepted.connect(dlg.accept)
        bb.rejected.connect(dlg.reject)
        form.addRow(bb)
        dlg.resize(520, 0)
        if dlg.exec() != QDialog.Accepted or not cmd.text().strip():
            return
        self.win.bridge.request(
            self.win.conn, "proc.start",
            {"command": cmd.text().strip(), "cwd": cwd.text().strip() or None, "hidden": hidden.isChecked()},
            ok=lambda r: (self.summary.setText(f"Started PID {r.get('pid')}"), self.refresh()),
            err=lambda e: QMessageBox.warning(self, "Run", str(e)))

    def details(self):
        pids = self.selected_pids()
        if not pids:
            return
        self.win.bridge.request(self.win.conn, "proc.details", {"pid": pids[0]}, ok=self._show_details,
                                err=lambda e: QMessageBox.warning(self, "Details", str(e)))

    def _show_details(self, d):
        dlg = QDialog(self)
        dlg.setWindowTitle(f"Process {d.get('pid')} - {d.get('name')}")
        lay = QVBoxLayout(dlg)
        tree = QTreeWidget()
        tree.setHeaderLabels(["Property", "Value"])
        tree.setColumnWidth(0, 200)

        def add(parent, key, val):
            item = QTreeWidgetItem([str(key), ""])
            if isinstance(val, dict):
                for k, v in val.items():
                    add(item, k, v)
                item.setText(1, f"{len(val)} items")
            elif isinstance(val, list):
                for i, v in enumerate(val):
                    add(item, i, v)
                item.setText(1, " ".join(map(str, val)) if key == "cmdline" else f"{len(val)} items")
            else:
                item.setText(1, fmt_time(val) if key == "started" else str(val))
            (parent.addChild if isinstance(parent, QTreeWidgetItem) else parent.addTopLevelItem)(item)
        for k, v in d.items():
            add(tree, k, v)
        lay.addWidget(tree)
        dlg.resize(800, 600)
        dlg.exec()
'@

W 'remotecare\console\ui\files_tab.py' @'
"""Remote file manager with upload/download queue (files and folders, drag & drop)."""
from __future__ import annotations

import os
import time
from pathlib import Path

from PySide6.QtCore import QAbstractTableModel, QModelIndex, QSortFilterProxyModel, Qt
from PySide6.QtWidgets import (QAbstractItemView, QCheckBox, QComboBox, QFileDialog, QHBoxLayout, QHeaderView,
                               QInputDialog, QLabel, QLineEdit, QMenu, QMessageBox, QProgressBar, QPushButton,
                               QSplitter, QTableView, QTableWidget, QTableWidgetItem, QVBoxLayout, QWidget)

from .. import transfers
from .util import fmt_time, human_bytes, std_icon


class FileModel(QAbstractTableModel):
    COLS = ["Name", "Size", "Modified", "Permissions"]

    def __init__(self):
        super().__init__()
        self.rows: list = []
        self.dir_icon = std_icon("SP_DirIcon")
        self.file_icon = std_icon("SP_FileIcon")
        self.link_icon = std_icon("SP_FileLinkIcon")

    def set_rows(self, rows):
        self.beginResetModel()
        self.rows = rows
        self.endResetModel()

    def rowCount(self, parent=QModelIndex()):
        return 0 if parent.isValid() else len(self.rows)

    def columnCount(self, parent=QModelIndex()):
        return 4

    def headerData(self, s, o, role=Qt.DisplayRole):
        return self.COLS[s] if o == Qt.Horizontal and role == Qt.DisplayRole else None

    def data(self, index, role=Qt.DisplayRole):
        e = self.rows[index.row()]
        c = index.column()
        if role == Qt.DisplayRole:
            return [e["name"], "" if e["dir"] else human_bytes(e["size"]), fmt_time(e["mtime"]), e["mode"]][c]
        if role == Qt.DecorationRole and c == 0:
            return self.dir_icon if e["dir"] else (self.link_icon if e.get("link") else self.file_icon)
        if role == Qt.UserRole:   # sort key: folders first
            key = [e["name"].lower(), e["size"], e["mtime"], e["mode"]][c]
            return (0 if e["dir"] else 1, key)
        if role == Qt.ForegroundRole and e.get("hidden"):
            return Qt.gray
        if role == Qt.TextAlignmentRole and c == 1:
            return int(Qt.AlignRight | Qt.AlignVCenter)
        if role == Qt.ToolTipRole and e.get("error"):
            return e["error"]
        return None


class FileFilter(QSortFilterProxyModel):
    def __init__(self):
        super().__init__()
        self.show_hidden = False
        self.setSortRole(Qt.UserRole)

    def filterAcceptsRow(self, r, parent):
        return self.show_hidden or not self.sourceModel().rows[r].get("hidden")

    def lessThan(self, a, b):
        return a.data(Qt.UserRole) < b.data(Qt.UserRole)


class DropTable(QTableView):
    """Table that accepts files/folders dragged from the local desktop."""

    def __init__(self, on_drop):
        super().__init__()
        self.on_drop = on_drop
        self.setAcceptDrops(True)

    def dragEnterEvent(self, e):
        if e.mimeData().hasUrls():
            e.acceptProposedAction()

    dragMoveEvent = dragEnterEvent

    def dropEvent(self, e):
        paths = [u.toLocalFile() for u in e.mimeData().urls() if u.isLocalFile()]
        if paths:
            self.on_drop(paths)
            e.acceptProposedAction()


class FilesTab(QWidget):
    def __init__(self, win):
        super().__init__()
        self.win = win
        self.path = ""
        self.sep = "/"
        self.history: list = []
        self.transfers: dict = {}
        self._started = False

        lay = QVBoxLayout(self)
        nav = QHBoxLayout()
        self.roots = QComboBox()
        self.roots.setMinimumWidth(160)
        self.roots.activated.connect(lambda i: self.navigate(self.roots.itemData(i)))
        nav.addWidget(self.roots)
        b_back = QPushButton(std_icon("SP_ArrowBack"), "")
        b_back.setToolTip("Back")
        b_back.clicked.connect(self.back)
        nav.addWidget(b_back)
        b_up = QPushButton(std_icon("SP_FileDialogToParent"), "")
        b_up.setToolTip("Parent folder")
        b_up.clicked.connect(self.up)
        nav.addWidget(b_up)
        self.path_edit = QLineEdit()
        self.path_edit.returnPressed.connect(lambda: self.navigate(self.path_edit.text().strip()))
        nav.addWidget(self.path_edit, 1)
        b_ref = QPushButton(std_icon("SP_BrowserReload"), "")
        b_ref.setToolTip("Refresh")
        b_ref.clicked.connect(lambda: self.navigate(self.path, record=False))
        nav.addWidget(b_ref)
        self.hidden = QCheckBox("Show hidden")
        nav.addWidget(self.hidden)
        lay.addLayout(nav)

        actions = QHBoxLayout()
        for text, icon, fn in [("Download", "SP_ArrowDown", self.download),
                               ("Upload files", "SP_ArrowUp", self.upload_files),
                               ("Upload folder", "SP_ArrowUp", self.upload_folder),
                               ("New folder", "SP_FileDialogNewFolder", self.mkdir),
                               ("Rename", "SP_FileDialogDetailedView", self.rename),
                               ("Delete", "SP_TrashIcon", self.delete)]:
            b = QPushButton(std_icon(icon), text)
            b.clicked.connect(fn)
            actions.addWidget(b)
        actions.addStretch(1)
        lay.addLayout(actions)

        split = QSplitter(Qt.Vertical)
        self.model = FileModel()
        self.proxy = FileFilter()
        self.proxy.setSourceModel(self.model)
        self.hidden.toggled.connect(self._toggle_hidden)
        self.view = DropTable(self.upload_paths)
        self.view.setModel(self.proxy)
        self.view.setSortingEnabled(True)
        self.view.sortByColumn(0, Qt.AscendingOrder)
        self.view.setSelectionBehavior(QAbstractItemView.SelectRows)
        self.view.setSelectionMode(QAbstractItemView.ExtendedSelection)
        self.view.verticalHeader().hide()
        self.view.verticalHeader().setDefaultSectionSize(22)
        self.view.horizontalHeader().setSectionResizeMode(0, QHeaderView.Stretch)
        for c, w in ((1, 100), (2, 160), (3, 110)):
            self.view.setColumnWidth(c, w)
        self.view.doubleClicked.connect(self._activated)
        self.view.setContextMenuPolicy(Qt.CustomContextMenu)
        self.view.customContextMenuRequested.connect(self._menu)
        split.addWidget(self.view)

        self.queue = QTableWidget(0, 5)
        self.queue.setHorizontalHeaderLabels(["Transfer", "Direction", "Progress", "Status", ""])
        self.queue.horizontalHeader().setSectionResizeMode(0, QHeaderView.Stretch)
        self.queue.setColumnWidth(2, 200)
        self.queue.setColumnWidth(3, 180)
        self.queue.setColumnWidth(4, 80)
        self.queue.verticalHeader().hide()
        split.addWidget(self.queue)
        split.setSizes([500, 140])
        lay.addWidget(split)
        self.status = QLabel("Tip: drag files or folders from your desktop into the list to upload them.")
        lay.addWidget(self.status)

    # ------------------------------------------------------------ browsing
    def activate(self):
        if self._started or not self.win.online:
            return
        self._started = True
        self.win.bridge.request(self.win.conn, "fs.roots", ok=self._got_roots, err=self._error)

    def deactivate(self):
        pass

    def _got_roots(self, res):
        self.sep = res.get("sep", "/")
        self.roots.clear()
        for r in res.get("roots", []):
            self.roots.addItem(r["label"], r["path"])
        self.navigate(res.get("home") or "/")

    def _error(self, exc):
        self._started = False
        self.status.setText(f"Error: {exc}")
        QMessageBox.warning(self, "Files", str(exc))

    def navigate(self, path: str, record: bool = True):
        if not path:
            return

        def ok(res):
            if record and self.path and self.path != res["path"]:
                self.history.append(self.path)
            self.path = res["path"]
            self.parent_path = res.get("parent", self.path)
            self.path_edit.setText(self.path)
            self.model.set_rows(res.get("entries", []))
            n_dirs = sum(1 for e in res["entries"] if e["dir"])
            n_hidden = sum(1 for e in res["entries"] if e.get("hidden"))
            self.status.setText(f"{n_dirs} folders, {len(res['entries']) - n_dirs} files"
                                + (f" ({n_hidden} hidden)" if n_hidden else ""))
        self.win.bridge.request(self.win.conn, "fs.list", {"path": path}, ok=ok,
                                err=lambda e: QMessageBox.warning(self, "Open folder", str(e)))

    def back(self):
        if self.history:
            self.navigate(self.history.pop(), record=False)

    def up(self):
        if self.path:
            self.navigate(getattr(self, "parent_path", self.path))

    def _toggle_hidden(self, on):
        self.proxy.show_hidden = on
        self.proxy.invalidateFilter()

    def selected(self):
        rows = sorted({i.row() for i in self.view.selectionModel().selectedRows()})
        return [self.model.rows[self.proxy.mapToSource(self.proxy.index(r, 0)).row()] for r in rows]

    def full(self, name: str) -> str:
        return transfers.remote_join(self.path, name, self.sep)

    def _activated(self, index):
        e = self.model.rows[self.proxy.mapToSource(index).row()]
        if e["dir"]:
            self.navigate(self.full(e["name"]))
        else:
            self.download()

    def _menu(self, pos):
        m = QMenu(self)
        sel = self.selected()
        if sel:
            m.addAction("Download...", self.download)
            m.addAction("Rename...", self.rename)
            m.addAction("Delete", self.delete)
            if not sel[0]["dir"]:
                m.addAction("SHA-256 checksum", lambda: self._hash(sel[0]))
            m.addSeparator()
        m.addAction("Upload files here...", self.upload_files)
        m.addAction("New folder...", self.mkdir)
        m.addAction("Refresh", lambda: self.navigate(self.path, record=False))
        m.exec(self.view.viewport().mapToGlobal(pos))

    def show_path(self, file_path: str):
        """Navigate to the folder containing file_path (used by the processes tab)."""
        if not file_path:
            return
        sep_pos = max(file_path.rfind("/"), file_path.rfind("\\"))
        if sep_pos > 0:
            self._started = True
            self.navigate(file_path[:sep_pos] or "/")

    # ------------------------------------------------------------ operations
    def mkdir(self):
        name, ok = QInputDialog.getText(self, "New folder", "Folder name:")
        if ok and name:
            self.win.bridge.request(self.win.conn, "fs.mkdir", {"path": self.full(name)},
                                    ok=lambda _r: self.navigate(self.path, record=False),
                                    err=lambda e: QMessageBox.warning(self, "New folder", str(e)))

    def rename(self):
        sel = self.selected()
        if len(sel) != 1:
            return
        name, ok = QInputDialog.getText(self, "Rename", "New name:", text=sel[0]["name"])
        if ok and name and name != sel[0]["name"]:
            self.win.bridge.request(self.win.conn, "fs.rename", {"src": self.full(sel[0]["name"]),
                                                                 "dst": self.full(name)},
                                    ok=lambda _r: self.navigate(self.path, record=False),
                                    err=lambda e: QMessageBox.warning(self, "Rename", str(e)))

    def delete(self):
        sel = self.selected()
        if not sel:
            return
        names = "\n".join(e["name"] + ("/" if e["dir"] else "") for e in sel[:15])
        more = f"\n... and {len(sel) - 15} more" if len(sel) > 15 else ""
        if QMessageBox.warning(self, "Delete", f"Permanently delete on the remote computer?\n\n{names}{more}",
                               QMessageBox.Yes | QMessageBox.No, QMessageBox.No) != QMessageBox.Yes:
            return
        for e in sel:
            self.win.bridge.request(self.win.conn, "fs.delete", {"path": self.full(e["name"]), "recursive": True},
                                    ok=lambda _r: self.navigate(self.path, record=False),
                                    err=lambda ex: QMessageBox.warning(self, "Delete", str(ex)))

    def _hash(self, e):
        self.status.setText("Computing checksum...")
        self.win.bridge.request(self.win.conn, "fs.hash", {"path": self.full(e["name"])}, timeout=3600,
                                ok=lambda r: QInputDialog.getText(self, "SHA-256", e["name"], text=r["sha256"]),
                                err=lambda ex: QMessageBox.warning(self, "Checksum", str(ex)))

    # ------------------------------------------------------------ transfers
    def download(self):
        sel = self.selected()
        if not sel:
            return
        if len(sel) == 1 and not sel[0]["dir"]:
            fn, _ = QFileDialog.getSaveFileName(self, "Save as", str(Path.home() / "Downloads" / sel[0]["name"]))
            if fn:
                self._start_transfer("down", sel[0]["name"], self.full(sel[0]["name"]), Path(fn), False)
            return
        target = QFileDialog.getExistingDirectory(self, "Download into folder", str(Path.home() / "Downloads"))
        if not target:
            return
        for e in sel:
            self._start_transfer("down", e["name"], self.full(e["name"]), Path(target) / e["name"], e["dir"])

    def upload_files(self):
        files, _ = QFileDialog.getOpenFileNames(self, "Upload files")
        self.upload_paths(files)

    def upload_folder(self):
        d = QFileDialog.getExistingDirectory(self, "Upload folder")
        if d:
            self.upload_paths([d])

    def upload_paths(self, paths):
        if not self.path:
            return
        existing = {e["name"] for e in self.model.rows}
        clash = [os.path.basename(p.rstrip("/\\")) for p in paths if os.path.basename(p.rstrip("/\\")) in existing]
        if clash and QMessageBox.question(self, "Overwrite?", "These already exist and will be overwritten:\n"
                                          + "\n".join(clash[:15])) != QMessageBox.Yes:
            return
        for p in paths:
            name = os.path.basename(p.rstrip("/\\"))
            self._start_transfer("up", name, self.full(name), Path(p), os.path.isdir(p))

    def _start_transfer(self, direction: str, name: str, remote: str, local: Path, is_dir: bool):
        row = self.queue.rowCount()
        self.queue.insertRow(row)
        self.queue.setItem(row, 0, QTableWidgetItem(f"{name}{'/' if is_dir else ''}  ({remote})"))
        self.queue.setItem(row, 1, QTableWidgetItem("Download" if direction == "down" else "Upload"))
        bar = QProgressBar()
        bar.setRange(0, 1000)
        self.queue.setCellWidget(row, 2, bar)
        status = QTableWidgetItem("Starting...")
        self.queue.setItem(row, 3, status)
        cancel = self.win.bridge.threadsafe_event()
        btn = QPushButton("Cancel")
        btn.clicked.connect(lambda: (self.win.bridge.set_event(cancel), btn.setEnabled(False)))
        self.queue.setCellWidget(row, 4, btn)
        self.queue.scrollToBottom()
        t0 = time.monotonic()
        last = [0.0]

        def progress(done, total):      # called in the network thread
            now = time.monotonic()
            if now - last[0] < 0.2 and done < total:
                return
            last[0] = now

            def upd():
                bar.setValue(int(1000 * done / max(total, 1)))
                rate = done / max(now - t0, 0.001)
                status.setText(f"{human_bytes(done)} / {human_bytes(total)}  ({human_bytes(rate)}/s)")
            self.win.bridge.in_gui(upd)

        def on_file(rel):
            self.win.bridge.in_gui(lambda: status.setText(rel))

        conn = self.win.conn
        if direction == "down":
            coro = (transfers.download_tree(conn, remote, local, self.sep, progress, cancel, on_file) if is_dir
                    else transfers.download_file(conn, remote, local, progress, cancel))
        else:
            coro = (transfers.upload_tree(conn, local, remote, self.sep, progress, cancel, on_file) if is_dir
                    else transfers.upload_file(conn, local, remote, progress, cancel))

        def ok(n):
            bar.setValue(1000)
            dt = time.monotonic() - t0
            status.setText(f"Done: {human_bytes(n)} in {dt:.1f}s")
            btn.setEnabled(False)
            if direction == "up":
                self.navigate(self.path, record=False)

        def err(exc):
            status.setText("Cancelled" if isinstance(exc, transfers.Cancelled) else f"Failed: {exc}")
            btn.setEnabled(False)
        self.win.bridge.call(coro, ok, err)
'@

W 'remotecare\console\ui\terminal_tab.py' @'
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
'@

W 'packaging\agent_entry.py' @'
from remotecare.agent.__main__ import main

if __name__ == "__main__":
    main()
'@

W 'packaging\console_entry.py' @'
import sys

from remotecare.console.__main__ import main

if __name__ == "__main__":
    sys.exit(main())
'@

W 'packaging\build.py' @'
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
'@

W 'packaging\windows\install-agent-windows.ps1' @'
<#
  Installs the RemoteCare agent for the current Windows user and starts it at every logon.

  The agent must run INSIDE the user's desktop session to capture the screen and inject
  input, so we use a Scheduled Task "at logon" (a Windows *service* runs in session 0 and
  cannot see the desktop).  RunLevel Highest gives it admin rights when the user is an
  administrator, so it can also manage elevated processes and system files.

  Usage (from the folder containing remotecare-agentw.exe):
     powershell -ExecutionPolicy Bypass -File install-agent-windows.ps1 -Enroll "RC1-...."
     powershell -ExecutionPolicy Bypass -File install-agent-windows.ps1 -Uninstall
#>
param(
  [string]$Enroll = "",
  [switch]$Uninstall,
  [switch]$AllUsers     # start for whichever user logs on (requires admin)
)
$ErrorActionPreference = "Stop"
$TaskName = "RemoteCare Agent"
$InstallDir = Join-Path $env:LOCALAPPDATA "RemoteCare"
$StateDir = Join-Path $InstallDir "agent"

if ($Uninstall) {
  Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
  Get-Process remotecare-agentw -ErrorAction SilentlyContinue | Stop-Process -Force
  Remove-Item -Recurse -Force $InstallDir -ErrorAction SilentlyContinue
  Write-Host "RemoteCare agent removed."
  exit 0
}

New-Item -ItemType Directory -Force -Path $InstallDir, $StateDir | Out-Null
Copy-Item -Force (Join-Path $PSScriptRoot "remotecare-agentw.exe") $InstallDir
Copy-Item -Force (Join-Path $PSScriptRoot "remotecare-agent.exe") $InstallDir -ErrorAction SilentlyContinue
$Exe = Join-Path $InstallDir "remotecare-agentw.exe"
$Cfg = Join-Path $StateDir "agent.json"

if ($Enroll -ne "") {
  $cli = Join-Path $InstallDir "remotecare-agent.exe"
  if (-not (Test-Path $cli)) { $cli = $Exe }
  # write the configuration only (--no-run), the scheduled task starts the real agent
  $p = Start-Process -FilePath $cli -ArgumentList @("--enroll", $Enroll, "--save", "`"$Cfg`"", "--no-run") -PassThru -WindowStyle Hidden -Wait
}
if (-not (Test-Path $Cfg)) { throw "No configuration at $Cfg - run again with -Enroll <code from the console>" }

$action = New-ScheduledTaskAction -Execute $Exe -Argument "--config `"$Cfg`" --log `"$StateDir\agent.log`""
if ($AllUsers) {
  $trigger = New-ScheduledTaskTrigger -AtLogOn
  $principal = New-ScheduledTaskPrincipal -GroupId "BUILTIN\Users" -RunLevel Highest
} else {
  $trigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
  $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Highest
}
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
  -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal `
  -Settings $settings -Force | Out-Null
Start-ScheduledTask -TaskName $TaskName
Write-Host "RemoteCare agent installed and started. Log: $StateDir\agent.log"
'@

W 'packaging\linux\install-agent-linux.sh' @'
#!/bin/sh
# Installs the RemoteCare agent for the current Linux user.
#   ./install-agent-linux.sh RC1-....        # enroll + autostart in the graphical session
#   ./install-agent-linux.sh --headless RC1-...  # servers without a desktop (system service, root)
#   ./install-agent-linux.sh --uninstall
# Screen sharing needs an X11 session ("Ubuntu on Xorg" etc.); on Wayland only
# processes/files/shell work.  Optional: apt install xclip (clipboard), zenity (consent dialogs).
set -e
BIN="$HOME/.local/bin/remotecare-agent"
CFG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/remotecare-agent"
HERE="$(cd "$(dirname "$0")" && pwd)"

if [ "$1" = "--uninstall" ]; then
  systemctl --user disable --now remotecare-agent.service 2>/dev/null || true
  rm -f "$HOME/.config/systemd/user/remotecare-agent.service" "$HOME/.config/autostart/remotecare-agent.desktop" "$BIN"
  echo "Removed (config kept in $CFG_DIR)."; exit 0
fi

if [ "$1" = "--headless" ]; then
  CODE="$2"
  [ "$(id -u)" = 0 ] || { echo "run as root for --headless"; exit 1; }
  install -m 755 "$HERE/remotecare-agent" /usr/local/bin/remotecare-agent
  mkdir -p /etc/remotecare
  /usr/local/bin/remotecare-agent --enroll "$CODE" --consent none --save /etc/remotecare/agent.json --no-run
  cat > /etc/systemd/system/remotecare-agent.service <<UNIT
[Unit]
Description=RemoteCare agent (headless)
After=network-online.target
Wants=network-online.target
[Service]
ExecStart=/usr/local/bin/remotecare-agent --config /etc/remotecare/agent.json
Environment=XDG_CONFIG_HOME=/var/lib
Restart=always
RestartSec=10
[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload && systemctl enable --now remotecare-agent.service
  echo "Headless agent installed (systemctl status remotecare-agent)."; exit 0
fi

CODE="$1"
mkdir -p "$(dirname "$BIN")" "$CFG_DIR" "$HOME/.config/autostart"
install -m 755 "$HERE/remotecare-agent" "$BIN"
if [ -n "$CODE" ]; then
  "$BIN" --enroll "$CODE" --save "$CFG_DIR/agent.json" --no-run
fi
[ -f "$CFG_DIR/agent.json" ] || { echo "No config: pass the enrollment code from the console"; exit 1; }
# XDG autostart: started by the desktop session, so DISPLAY/XAUTHORITY are right.
cat > "$HOME/.config/autostart/remotecare-agent.desktop" <<DESK
[Desktop Entry]
Type=Application
Name=RemoteCare Agent
Exec=$BIN --config $CFG_DIR/agent.json --log $CFG_DIR/agent.log
X-GNOME-Autostart-enabled=true
NoDisplay=true
DESK
nohup "$BIN" --config "$CFG_DIR/agent.json" --log "$CFG_DIR/agent.log" >/dev/null 2>&1 &
echo "RemoteCare agent installed and started (log: $CFG_DIR/agent.log)."
'@

W 'packaging\macos\install-agent-macos.sh' @'
#!/bin/sh
# Installs the RemoteCare agent as a per-user LaunchAgent (runs in the GUI session).
#   ./install-agent-macos.sh RC1-....     |   ./install-agent-macos.sh --uninstall
#
# IMPORTANT - macOS privacy permissions (one time, by the local user or via MDM/PPPC profile):
#   System Settings > Privacy & Security > Screen Recording  -> enable remotecare-agent
#   System Settings > Privacy & Security > Accessibility     -> enable remotecare-agent  (control)
#   System Settings > Privacy & Security > Full Disk Access  -> optional, for all files
set -e
APP_DIR="$HOME/Library/Application Support/RemoteCare"
BIN="$APP_DIR/remotecare-agent"
CFG="$APP_DIR/agent/agent.json"
PLIST="$HOME/Library/LaunchAgents/com.remotecare.agent.plist"
HERE="$(cd "$(dirname "$0")" && pwd)"

if [ "$1" = "--uninstall" ]; then
  launchctl unload "$PLIST" 2>/dev/null || true
  rm -f "$PLIST"; rm -rf "$APP_DIR"; echo "Removed."; exit 0
fi
mkdir -p "$APP_DIR/agent" "$HOME/Library/LaunchAgents"
install -m 755 "$HERE/remotecare-agent" "$BIN"
if [ -n "$1" ]; then
  "$BIN" --enroll "$1" --save "$CFG" --no-run
fi
[ -f "$CFG" ] || { echo "No config: pass the enrollment code from the console"; exit 1; }
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.remotecare.agent</string>
  <key>ProgramArguments</key><array>
    <string>$BIN</string><string>--config</string><string>$CFG</string>
    <string>--log</string><string>$APP_DIR/agent/agent.log</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
PL
launchctl unload "$PLIST" 2>/dev/null || true
launchctl load "$PLIST"
echo "Installed. Now grant Screen Recording + Accessibility to $BIN (see comments in this script)."
'@

W 'tests\conftest.py' @'
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

_xvfb = None


def pytest_configure(config):
    """Start a virtual X server (if needed) before test modules are imported,
    so screen capture / input injection can be tested on headless machines."""
    global _xvfb
    if sys.platform.startswith("linux") and not os.environ.get("DISPLAY") and shutil.which("Xvfb"):
        _xvfb = subprocess.Popen(["Xvfb", ":87", "-screen", "0", "1280x800x24", "-nolisten", "tcp"],
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        os.environ["DISPLAY"] = ":87"
        time.sleep(1.0)


def pytest_unconfigure(config):
    if _xvfb is not None:
        _xvfb.terminate()
'@

W 'tests\test_e2e.py' @'
"""End-to-end tests: real console server + real agent over TLS on localhost."""
import asyncio
import contextlib
import io
import os
import sys
from pathlib import Path

import psutil
import pytest

from remotecare.agent.config import AgentConfig, Policy
from remotecare.agent.core import Agent
from remotecare.common.protocol import RemoteError
from remotecare.console import transfers
from remotecare.console.server import ConsoleServer
from remotecare.console.settings import ConsoleSettings


@contextlib.asynccontextmanager
async def harness(tmp_path: Path, policy: Policy = None, secret=None, fingerprint=None, state="agent-state",
                  agent_id="agent-1"):
    settings = ConsoleSettings.load_or_create(tmp_path / "console")
    settings.port = 0
    settings.bind = "127.0.0.1"
    server = ConsoleServer(tmp_path / "console", settings)
    await server.start()
    connected = asyncio.Event()
    server.on_connect.append(lambda c: connected.set())
    cfg = AgentConfig(server=f"127.0.0.1:{server.port}", fingerprint=fingerprint or server.fingerprint,
                      secret=secret or settings.secret, name="test-agent", agent_id=agent_id,
                      reconnect_min=0.2, reconnect_max=0.5, policy=policy or Policy(consent_for=[]),
                      state_dir=str(tmp_path / state))
    agent = Agent(cfg)
    task = asyncio.ensure_future(agent.run_forever())
    try:
        yield server, agent, connected
    finally:
        agent.stop()
        await asyncio.wait_for(task, 10)
        await server.stop()




def run(coro):
    return asyncio.run(asyncio.wait_for(coro, 90))


def test_auth_and_sysinfo(tmp_path):
    async def main():
        async with harness(tmp_path) as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
            conn = server.agents["agent-1"]
            assert conn.name == "test-agent"
            assert {"processes", "files", "shell", "screen", "sysinfo"} <= set(conn.info["capabilities"])
            info, _ = await conn.request("sys.info")
            assert info["cpu_logical"] >= 1 and info["mem_total"] > 0
            # status events arrive
            for _ in range(50):
                if conn.status:
                    break
                await asyncio.sleep(0.1)
            assert "cpu" in conn.status
            assert (tmp_path / "console" / "audit.log").read_text().count("connected") >= 1
    run(main())


def test_bad_secret_rejected(tmp_path):
    async def main():
        async with harness(tmp_path, secret="wrong") as (server, agent, connected):
            with pytest.raises(asyncio.TimeoutError):
                await asyncio.wait_for(connected.wait(), 2)
            assert not server.agents
    run(main())


def test_wrong_fingerprint_refused(tmp_path):
    async def main():
        async with harness(tmp_path, fingerprint="AA:" * 31 + "AA") as (server, agent, connected):
            with pytest.raises(asyncio.TimeoutError):
                await asyncio.wait_for(connected.wait(), 2)
            assert not server.agents
    run(main())


def test_identity_token(tmp_path):
    async def main():
        async with harness(tmp_path) as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
            for _ in range(50):
                if (tmp_path / "agent-state" / "agent_token").exists():
                    break
                await asyncio.sleep(0.05)
            assert (tmp_path / "agent-state" / "agent_token").exists()
            assert server.known.token("agent-1")
        # same machine reconnects fine
        async with harness(tmp_path) as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
        # an impostor with the right enrollment secret but without the token is rejected
        async with harness(tmp_path, state="impostor") as (server, agent, connected):
            with pytest.raises(asyncio.TimeoutError):
                await asyncio.wait_for(connected.wait(), 2)
        assert "identity-mismatch" in (tmp_path / "console" / "audit.log").read_text()
        # rotating the enrollment secret does not lock out enrolled machines...
        s = ConsoleSettings.load_or_create(tmp_path / "console")
        old_secret = s.secret
        s.secret = "rotated-secret"
        s.save(tmp_path / "console")
        async with harness(tmp_path, secret=old_secret) as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
        # ...but an old enrollment code can no longer enroll a NEW machine
        async with harness(tmp_path, secret=old_secret, state="new-machine", agent_id="agent-2") as (server, agent, connected):
            with pytest.raises(asyncio.TimeoutError):
                await asyncio.wait_for(connected.wait(), 2)
        # while the new code can
        async with harness(tmp_path, state="new-machine-2", agent_id="agent-3") as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
    run(main())


def test_path_traversal_blocked(tmp_path):
    from remotecare.console.transfers import safe_local
    assert safe_local(tmp_path, "a/b.txt") == (tmp_path / "a" / "b.txt").resolve()
    for bad in ("../evil", "a/../../evil", "/etc/passwd", "..\\evil"):
        with pytest.raises(PermissionError):
            safe_local(tmp_path / "dl", bad)


def test_processes(tmp_path):
    async def main():
        async with harness(tmp_path) as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
            conn = server.agents["agent-1"]
            res, _ = await conn.request("proc.list")
            assert any(p["pid"] == os.getpid() for p in res["processes"])
            cmd = f'"{sys.executable}" -c "import time; time.sleep(60)"'
            started, _ = await conn.request("proc.start", {"command": cmd})
            pid = started["pid"]
            await asyncio.sleep(0.5)
            # shell=True may wrap in /bin/sh: find the python child or the pid itself
            target = pid
            kids = psutil.Process(pid).children(recursive=True)
            if kids:
                target = kids[0].pid
            await conn.request("proc.suspend", {"pid": target})
            if sys.platform != "win32":              # Windows reports suspended processes as "running"
                for _ in range(40):                  # the kernel updates the state asynchronously
                    if psutil.Process(target).status() == psutil.STATUS_STOPPED:
                        break
                    await asyncio.sleep(0.05)
                assert psutil.Process(target).status() == psutil.STATUS_STOPPED
            await conn.request("proc.resume", {"pid": target})
            await conn.request("proc.priority", {"pid": target, "level": "below_normal"})
            from remotecare.agent.handlers.processes import PRIORITIES
            assert psutil.Process(target).nice() == PRIORITIES["below_normal"]
            det, _ = await conn.request("proc.details", {"pid": target})
            assert "python" in det["name"].lower()
            res, _ = await conn.request("proc.kill", {"pid": pid, "tree": True})
            assert not res["alive"]
            with pytest.raises(RemoteError):
                await conn.request("proc.kill", {"pid": 999999999})
    run(main())


def test_files(tmp_path):
    async def main():
        async with harness(tmp_path) as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
            conn = server.agents["agent-1"]
            roots, _ = await conn.request("fs.roots")
            assert roots["roots"] and roots["sep"] == os.sep
            remote = tmp_path / "remote"
            await conn.request("fs.mkdir", {"path": str(remote / "sub")})
            big = tmp_path / "big.bin"
            big.write_bytes(os.urandom(3 * 1024 * 1024 + 12345))
            seen = []
            await transfers.upload_file(conn, big, str(remote / "sub" / "big.bin"), lambda d, t: seen.append(d))
            assert (remote / "sub" / "big.bin").read_bytes() == big.read_bytes()
            assert seen[-1] == big.stat().st_size
            back = tmp_path / "back.bin"
            await transfers.download_file(conn, str(remote / "sub" / "big.bin"), back)
            assert back.read_bytes() == big.read_bytes()
            (remote / "empty.txt").write_bytes(b"")
            await transfers.download_file(conn, str(remote / "empty.txt"), tmp_path / "e.txt")
            assert (tmp_path / "e.txt").read_bytes() == b""
            listing, _ = await conn.request("fs.list", {"path": str(remote)})
            assert [e["name"] for e in listing["entries"]] == ["sub", "empty.txt"]
            assert listing["entries"][0]["dir"]
            # folder round trip
            await transfers.download_tree(conn, str(remote), tmp_path / "tree", os.sep)
            assert (tmp_path / "tree" / "sub" / "big.bin").stat().st_size == big.stat().st_size
            await transfers.upload_tree(conn, tmp_path / "tree", str(tmp_path / "remote2"), os.sep)
            assert (tmp_path / "remote2" / "sub" / "big.bin").read_bytes() == big.read_bytes()
            await conn.request("fs.rename", {"src": str(remote / "empty.txt"), "dst": str(remote / "renamed.txt")})
            assert (remote / "renamed.txt").exists()
            await conn.request("fs.delete", {"path": str(remote), "recursive": True})
            assert not remote.exists()
            with pytest.raises(RemoteError):
                await conn.request("fs.list", {"path": str(remote)})
    run(main())


def test_shell(tmp_path):
    async def main():
        async with harness(tmp_path) as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
            conn = server.agents["agent-1"]
            out = []
            got = asyncio.Event()

            def on_evt(c, ev, data, payload):
                if ev == "shell.output":
                    out.append(payload.decode())
                    if "HELLO_42" in "".join(out):
                        got.set()
            server.on_event.append(on_evt)
            res, _ = await conn.request("shell.open", {"cols": 80, "rows": 24})
            # The typed command is echoed back, so use a command whose OUTPUT differs from its text
            cmd = b"echo HELLO_%COMPUTERNAME:~0,0%42\n" if sys.platform == "win32" else b"echo HELLO_$((40+2))\n"
            await conn.notify("shell.input", {"session": res["session"]}, cmd)
            await asyncio.wait_for(got.wait(), 10)
            await conn.request("shell.close", {"session": res["session"]})
    run(main())


def test_policy_and_consent(tmp_path):
    async def main():
        pol = Policy(allow_shell=False, consent_for=["files"])
        os.environ["REMOTECARE_CONSENT"] = "deny"
        import remotecare.agent.consent as consent
        consent._FORCED = "deny"
        try:
            async with harness(tmp_path, policy=pol) as (server, agent, connected):
                await asyncio.wait_for(connected.wait(), 10)
                conn = server.agents["agent-1"]
                with pytest.raises(RemoteError, match="disabled"):
                    await conn.request("shell.open")
                with pytest.raises(RemoteError, match="denied"):
                    await conn.request("fs.roots")
                consent._FORCED = "allow"
                await conn.request("fs.roots")
                consent._FORCED = "deny"
                await conn.request("fs.roots")   # granted once per connection
        finally:
            consent._FORCED = ""
            os.environ.pop("REMOTECARE_CONSENT", None)
    run(main())


@pytest.mark.skipif(not os.environ.get("DISPLAY") and sys.platform.startswith("linux"), reason="no display")
def test_screen_stream_and_control(tmp_path):
    from PIL import Image

    async def main():
        async with harness(tmp_path) as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
            conn = server.agents["agent-1"]
            mons, _ = await conn.request("screen.monitors")
            mon = mons["monitors"][1]
            W, H = mon["width"], mon["height"]
            assert W > 0 and H > 0
            frames = []
            first = asyncio.Event()

            def on_evt(c, ev, data, payload):
                if ev == "screen.frame" and data.get("rects"):
                    frames.append((data, payload))
                    first.set()
                    asyncio.ensure_future(c.notify("screen.ack", {"session": data["session"], "seq": data["seq"]}))
            server.on_event.append(on_evt)

            # view-only session refuses input
            res, _ = await conn.request("screen.start", {"monitor": 1, "fps": 20, "quality": 60, "control": False})
            sid = res["session"]
            await asyncio.wait_for(first.wait(), 10)
            data, payload = frames[0]
            assert data["key"] and data["w"] == W and data["h"] == H
            x, y, w, h, n = data["rects"][0]
            img = Image.open(io.BytesIO(payload[:n]))
            assert img.size == (W, H)
            # Idle screen -> (almost) no more image data: only small dirty rectangles such as a
            # blinking cursor or a clock may be sent on a real desktop, never full frames.
            await asyncio.sleep(1.0)
            count = len(frames)
            await asyncio.sleep(1.0)
            idle_bytes = sum(len(p) for _, p in frames[count:])
            assert idle_bytes < len(payload) / 2, "unchanged screen must not resend the full frame"

            # switch to control and move the mouse
            await conn.request("screen.set_control", {"session": sid, "control": True})
            await conn.notify("input.mouse", {"session": sid, "action": "move", "x": 0.5, "y": 0.25})
            await asyncio.sleep(0.5)
            from pynput.mouse import Controller
            pos = Controller().position
            ex, ey = mon["left"] + int(0.5 * (W - 1)), mon["top"] + int(0.25 * (H - 1))
            assert abs(pos[0] - ex) <= 2 and abs(pos[1] - ey) <= 2, pos
            await conn.notify("screen.config", {"session": sid, "scale": 0.5})
            for _ in range(50):
                if frames[-1][0].get("w") == W // 2:
                    break
                await asyncio.sleep(0.1)
            assert frames[-1][0]["w"] == W // 2
            await conn.request("screen.stop", {"session": sid})
            assert not agent.session.resources
    run(main())


def test_dirty_rects():
    from PIL import Image, ImageChops, ImageDraw
    from remotecare.agent.handlers.screen import ScreenSession
    a = Image.new("RGB", (400, 300), "white")
    b = a.copy()
    d = ImageDraw.Draw(b)
    d.rectangle((10, 10, 20, 20), fill="black")       # top-left change
    d.rectangle((300, 250, 310, 260), fill="black")   # bottom-right change
    rects = ScreenSession._dirty_rects(ImageChops.difference(a, b), 400, 300)
    assert len(rects) == 2
    assert rects[0][0] <= 10 and rects[0][2] >= 21 and rects[0][2] <= 32
    assert rects[1][0] <= 300 and rects[1][1] <= 250


def test_heartbeat_and_idle_timeout(tmp_path, monkeypatch):

    from remotecare.common import security
    from remotecare.common.protocol import FrameWriter, read_frame
    import remotecare.console.server as srvmod
    monkeypatch.setattr(srvmod, "PING_INTERVAL", 0.2)
    monkeypatch.setattr(srvmod, "IDLE_TIMEOUT", 1.0)

    async def main():
        async with harness(tmp_path) as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
            await asyncio.sleep(2.0)          # healthy agent answers pings -> stays connected
            assert "agent-1" in server.agents
            # a silent (half-open) client is dropped after IDLE_TIMEOUT
            ctx = security.client_ssl_context()
            r, w = await asyncio.open_connection("127.0.0.1", server.port, ssl=ctx)
            fw = FrameWriter(w)
            ch, _ = await read_frame(r)
            await fw.send({"t": "hello", "agent_id": "silent",
                           "hmac": security.auth_hmac(server.settings.secret, ch["nonce"], "silent"), "info": {}})
            await read_frame(r)
            assert "silent" in server.agents
            await asyncio.sleep(2.0)          # never answers pings
            assert "silent" not in server.agents
            assert "agent-1" in server.agents
            w.close()
    run(main())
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
    dlg.close()
    aw.close()
    pump(0.5)
    print("GUI SMOKE TEST PASSED")
finally:
    agent.terminate()
    agent.wait(5)
    win.close()
    bridge.stop()
'@

Write-Host "PART 3 of 6: console tabs + packaging + tests - done" -ForegroundColor Green
