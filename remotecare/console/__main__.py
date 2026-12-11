"""RemoteCare console (administrator GUI).

    python -m remotecare.console [--data-dir DIR] [--port N]
"""
from __future__ import annotations

import argparse
import logging
import sys
from pathlib import Path


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(prog="remotecare-console")
    ap.add_argument("--data-dir", type=Path, help="where certificates, settings and logs are stored")
    ap.add_argument("--port", type=int, help="override the listening port")
    ap.add_argument("-v", "--verbose", action="store_true")
    args, qt_args = ap.parse_known_args(argv)
    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO,
                        format="%(asctime)s %(levelname)s %(name)s: %(message)s")

    from PySide6.QtWidgets import QApplication

    from .bridge import Bridge
    from .settings import ConsoleSettings, default_data_dir
    from .ui.main_window import MainWindow

    app = QApplication([sys.argv[0]] + qt_args)
    app.setApplicationName("RemoteCare Console")
    app.setStyle("Fusion")
    data_dir = args.data_dir or default_data_dir()
    settings = ConsoleSettings.load_or_create(data_dir)
    if args.port:
        settings.port = args.port
    bridge = Bridge(data_dir)
    bridge.server.settings = settings
    win = MainWindow(bridge)
    win.show()
    bridge.start()
    rc = app.exec()
    bridge.stop()
    return rc


if __name__ == "__main__":
    sys.exit(main())
