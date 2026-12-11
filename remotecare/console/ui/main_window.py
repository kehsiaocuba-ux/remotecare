"""Console main window: list of managed computers."""
from __future__ import annotations


from PySide6.QtCore import QAbstractTableModel, QModelIndex, QSortFilterProxyModel, Qt, QTimer
from PySide6.QtGui import QAction, QColor, QKeySequence
from PySide6.QtWidgets import (QAbstractItemView, QComboBox, QHeaderView, QLabel, QLineEdit, QMainWindow, QMenu,
                               QMessageBox, QTableView, QToolBar, QVBoxLayout, QWidget)

from ... import __version__
from .agent_window import AgentWindow
from .dialogs import AuditDialog, EnrollDialog, SettingsDialog
from .remote_desktop import RemoteDesktopWindow
from .util import ago, human_duration, std_icon


class AgentsModel(QAbstractTableModel):
    COLS = ["", "Name", "Group", "OS", "User", "Address", "CPU", "Memory", "Uptime", "Last seen", "Agent"]

    def __init__(self, server):
        super().__init__()
        self.server = server
        self.ids: list = []
        self.reload()

    def reload(self):
        self.beginResetModel()
        ids = set(self.server.known.data) | set(self.server.agents)
        self.ids = sorted(ids, key=lambda i: self._info(i).get("name", "").lower())
        self.endResetModel()

    def refresh_values(self):
        if self.ids:
            self.dataChanged.emit(self.index(0, 0), self.index(len(self.ids) - 1, len(self.COLS) - 1))

    def _info(self, aid):
        c = self.server.agents.get(aid)
        return c.info if c else self.server.known.data.get(aid, {}).get("info", {})

    def rowCount(self, parent=QModelIndex()):
        return 0 if parent.isValid() else len(self.ids)

    def columnCount(self, parent=QModelIndex()):
        return len(self.COLS)

    def headerData(self, s, o, role=Qt.DisplayRole):
        return self.COLS[s] if o == Qt.Horizontal and role == Qt.DisplayRole else None

    def data(self, index, role=Qt.DisplayRole):
        aid = self.ids[index.row()]
        conn = self.server.agents.get(aid)
        info = self._info(aid)
        known = self.server.known.data.get(aid, {})
        st = conn.status if conn else {}
        col = index.column()
        if role == Qt.DisplayRole:
            if col == 0:
                return "\u25cf"
            return [None, info.get("name", aid), info.get("group", ""),
                    info.get("os_version") or info.get("os", ""),
                    ", ".join(st.get("users", [])) if st.get("users") else info.get("user", ""),
                    conn.address if conn else known.get("address", ""),
                    f"{st['cpu']:.0f}%" if "cpu" in st else "", f"{st['mem']:.0f}%" if "mem" in st else "",
                    human_duration(st["uptime"]) if "uptime" in st else "",
                    "online" if conn else ago(known.get("last_seen")),
                    info.get("agent_version", "")][col]
        if role == Qt.ForegroundRole:
            if col == 0:
                return QColor("#2a2") if conn else QColor("#999")
            if not conn:
                return QColor("#888")
        if role == Qt.ToolTipRole:
            return f"{info.get('name')} - {info.get('hostname')} - id {aid}"
        if role == Qt.UserRole:
            return aid
        if role == Qt.UserRole + 1:     # sort key
            if col == 0:
                return 0 if conn else 1
            if col in (6, 7):
                return st.get("cpu" if col == 6 else "mem", -1)
            return str(self.data(index, Qt.DisplayRole)).lower()
        return None


class AgentsFilter(QSortFilterProxyModel):
    def __init__(self):
        super().__init__()
        self.text = ""
        self.group = ""
        self.online_only = False
        self.setSortRole(Qt.UserRole + 1)

    def filterAcceptsRow(self, r, parent):
        m = self.sourceModel()
        aid = m.ids[r]
        info = m._info(aid)
        if self.online_only and aid not in m.server.agents:
            return False
        if self.group and info.get("group", "") != self.group:
            return False
        if self.text:
            hay = " ".join(str(v) for v in (info.get("name"), info.get("hostname"), info.get("group"),
                                            info.get("os_version"), info.get("user"), aid)).lower()
            return self.text in hay
        return True


class MainWindow(QMainWindow):
    def __init__(self, bridge):
        super().__init__()
        self.bridge = bridge
        self.server = bridge.server
        self.agent_windows: dict = {}
        self.setWindowTitle(f"RemoteCare Console {__version__}")

        self.model = AgentsModel(self.server)
        self.proxy = AgentsFilter()
        self.proxy.setSourceModel(self.model)

        tb = QToolBar("Main")
        tb.setMovable(False)
        tb.setToolButtonStyle(Qt.ToolButtonTextUnderIcon)
        self.addToolBar(tb)

        def act(text, icon, fn, shortcut=None, needs_online=True):
            a = QAction(std_icon(icon), text, self)
            a.triggered.connect(fn)
            if shortcut:
                a.setShortcut(QKeySequence(shortcut))
            a.setData(needs_online)
            tb.addAction(a)
            return a
        self.agent_actions = [
            act("Manage", "SP_FileDialogInfoView", lambda: self.open_agent(), "Return", needs_online=False),
            act("View screen", "SP_DesktopIcon", lambda: self.open_desktop(control=False), "Ctrl+Shift+V"),
            act("Control", "SP_ComputerIcon", lambda: self.open_desktop(control=True), "Ctrl+Shift+C"),
            act("Processes", "SP_FileDialogListView", lambda: self.open_agent(tab="processes")),
            act("Files", "SP_DirIcon", lambda: self.open_agent(tab="files")),
            act("Terminal", "SP_CommandLink", lambda: self.open_agent(tab="terminal")),
        ]
        tb.addSeparator()
        act("Add computer", "SP_FileDialogNewFolder", self.enroll, needs_online=False)
        act("Settings", "SP_FileDialogDetailedView", self.settings, needs_online=False)
        act("Audit log", "SP_FileDialogContentsView", self.audit, needs_online=False)

        central = QWidget()
        lay = QVBoxLayout(central)
        filt = QToolBar()
        self.search = QLineEdit(placeholderText="Search computers (name, user, OS, group)...")
        self.search.setClearButtonEnabled(True)
        self.search.textChanged.connect(self._filter_changed)
        filt.addWidget(self.search)
        self.group_cb = QComboBox()
        self.group_cb.currentIndexChanged.connect(self._filter_changed)
        filt.addWidget(QLabel("  Group: "))
        filt.addWidget(self.group_cb)
        self.show_cb = QComboBox()
        self.show_cb.addItems(["All computers", "Online only"])
        self.show_cb.currentIndexChanged.connect(self._filter_changed)
        filt.addWidget(QLabel("  Show: "))
        filt.addWidget(self.show_cb)
        lay.addWidget(filt)

        self.view = QTableView()
        self.view.setModel(self.proxy)
        self.view.setSortingEnabled(True)
        self.view.sortByColumn(0, Qt.AscendingOrder)
        self.view.setSelectionBehavior(QAbstractItemView.SelectRows)
        self.view.setSelectionMode(QAbstractItemView.SingleSelection)
        self.view.verticalHeader().hide()
        self.view.setAlternatingRowColors(True)
        self.view.setEditTriggers(QAbstractItemView.NoEditTriggers)
        hh = self.view.horizontalHeader()
        hh.setSectionResizeMode(QHeaderView.Interactive)
        hh.setStretchLastSection(True)
        for c, w in enumerate([26, 180, 110, 200, 110, 150, 55, 65, 90, 90]):
            self.view.setColumnWidth(c, w)
        self.view.doubleClicked.connect(lambda _i: self.open_agent())
        self.view.selectionModel().selectionChanged.connect(self._update_actions)
        self.view.setContextMenuPolicy(Qt.CustomContextMenu)
        self.view.customContextMenuRequested.connect(self._menu)
        lay.addWidget(self.view)
        self.setCentralWidget(central)

        self.lbl_server = QLabel()
        self.lbl_count = QLabel()
        self.statusBar().addWidget(self.lbl_server, 1)
        self.statusBar().addPermanentWidget(self.lbl_count)

        bridge.agent_connected.connect(self._agents_changed)
        bridge.agent_disconnected.connect(self._agents_changed)
        bridge.server_started.connect(self._server_started)
        bridge.server_failed.connect(self._server_failed)
        self._timer = QTimer(self, interval=2000, timeout=self._tick)
        self._timer.start()
        self._refresh_groups()
        self._update_actions()
        self.resize(1250, 650)

    # ---------------------------------------------------------- state
    def _server_started(self):
        s = self.server
        self.lbl_server.setText(f"Listening on {s.settings.bind}:{s.port}   |   certificate fingerprint "
                                f"{s.fingerprint[:23]}...   |   operator: {s.settings.operator}")

    def _server_failed(self, msg):
        self.lbl_server.setText(f"<b style='color:#c00'>Server not running: {msg}</b>")
        QMessageBox.critical(self, "Console server", f"Cannot listen on port {self.server.settings.port}:\n{msg}\n\n"
                                                     "Change the port in Settings.")

    def _tick(self):
        self.model.refresh_values()
        self.lbl_count.setText(f"{len(self.server.agents)} online / {len(self.model.ids)} computers")

    def _agents_changed(self, _conn=None):
        sel = self.current_id()
        self.model.reload()
        self._refresh_groups()
        if sel:
            for r in range(self.proxy.rowCount()):
                if self.proxy.index(r, 0).data(Qt.UserRole) == sel:
                    self.view.selectRow(r)
        self._tick()
        self._update_actions()

    def _refresh_groups(self):
        groups = sorted({self.model._info(a).get("group", "") for a in self.model.ids} - {""})
        cur = self.group_cb.currentText()
        self.group_cb.blockSignals(True)
        self.group_cb.clear()
        self.group_cb.addItem("(all)")
        self.group_cb.addItems(groups)
        i = self.group_cb.findText(cur)
        self.group_cb.setCurrentIndex(max(i, 0))
        self.group_cb.blockSignals(False)

    def _filter_changed(self, *_):
        self.proxy.text = self.search.text().lower().strip()
        self.proxy.group = "" if self.group_cb.currentIndex() <= 0 else self.group_cb.currentText()
        self.proxy.online_only = self.show_cb.currentIndex() == 1
        self.proxy.invalidateFilter()

    def current_id(self):
        rows = self.view.selectionModel().selectedRows()
        return rows[0].data(Qt.UserRole) if rows else None

    def _update_actions(self, *_):
        aid = self.current_id()
        online = aid in self.server.agents
        for a in self.agent_actions:
            a.setEnabled(bool(aid) and (online or not a.data()))

    def _menu(self, pos):
        aid = self.current_id()
        if not aid:
            return
        m = QMenu(self)
        for a in self.agent_actions:
            m.addAction(a)
        m.addSeparator()
        if aid in self.server.agents:
            m.addAction("Disconnect agent", lambda: self.bridge.call(self.server.agents[aid].close()))
        else:
            m.addAction("Remove from list", lambda: self._remove(aid))
        m.exec(self.view.viewport().mapToGlobal(pos))

    def _remove(self, aid):
        self.server.known.remove(aid)
        self._agents_changed()

    # ---------------------------------------------------------- actions
    def open_agent(self, agent_id=None, tab=None):
        aid = agent_id or self.current_id()
        if not aid:
            return None
        w = self.agent_windows.get(aid)
        if w is None:
            info = self.server.known.data.get(aid, {}).get("info", {})
            w = AgentWindow(self, self.bridge, aid, self.server.agents.get(aid), info)
            self.agent_windows[aid] = w
        w.show()
        w.raise_()
        w.activateWindow()
        if tab:
            w.open_tab(tab)
        return w

    def agent_window_closed(self, aid):
        self.agent_windows.pop(aid, None)

    def open_desktop(self, agent_id=None, control=False):
        aid = agent_id or self.current_id()
        conn = self.server.agents.get(aid)
        if not conn:
            QMessageBox.information(self, "Remote desktop", "This computer is offline.")
            return
        if not conn.has("screen"):
            QMessageBox.information(self, "Remote desktop", "This agent does not support screen sharing.")
            return
        w = RemoteDesktopWindow(self.bridge, conn, control)
        w.show()

    def enroll(self):
        EnrollDialog(self.server, self).exec()

    def settings(self):
        if SettingsDialog(self.bridge, self).exec():
            self._server_started()

    def audit(self):
        AuditDialog(self.server.data_dir / "audit.log", self).exec()

    def closeEvent(self, ev):
        for w in list(self.agent_windows.values()):
            w.close()
        super().closeEvent(ev)
