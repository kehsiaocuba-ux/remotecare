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
