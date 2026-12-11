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
