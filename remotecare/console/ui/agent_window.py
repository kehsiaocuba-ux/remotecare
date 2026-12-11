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
