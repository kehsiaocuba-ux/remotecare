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
