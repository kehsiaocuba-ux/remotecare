"""Interactive remote command shell (PTY on Unix, pipes on Windows)."""
from __future__ import annotations

import codecs
import logging
import os
import subprocess
import sys
import threading
import uuid

log = logging.getLogger("agent.shell")


def _default_shell() -> list:
    if sys.platform == "win32":
        return [os.environ.get("COMSPEC", "cmd.exe")]
    sh = os.environ.get("SHELL") or ("/bin/bash" if os.path.exists("/bin/bash") else "/bin/sh")
    return [sh, "-i"]


def _windows_encoding() -> str:
    try:
        import ctypes
        return f"cp{ctypes.windll.kernel32.GetOEMCP()}"
    except Exception:  # noqa: BLE001
        return "utf-8"


class ShellSession:
    def __init__(self, session, sid: str, shell: str | None, cols: int, rows: int):
        self.session = session
        self.sid = sid
        self.closed = False
        argv = [shell] if shell else _default_shell()
        env = dict(os.environ)
        if sys.platform == "win32":
            self.encoding = _windows_encoding()
            self.proc = subprocess.Popen(
                argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                cwd=os.path.expanduser("~"), env=env,
                creationflags=subprocess.CREATE_NO_WINDOW | subprocess.CREATE_NEW_PROCESS_GROUP)
            self._out = self.proc.stdout
            self._in = self.proc.stdin
            self.master = None
        else:
            import pty
            import struct
            import fcntl
            import termios
            self.encoding = "utf-8"
            env.update({"TERM": "dumb", "PAGER": "cat", "GIT_PAGER": "cat", "COLUMNS": str(cols), "LINES": str(rows)})
            master, slave = pty.openpty()
            try:
                fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
            except OSError:
                pass
            self.proc = subprocess.Popen(argv, stdin=slave, stdout=slave, stderr=slave,
                                         cwd=os.path.expanduser("~"), env=env, start_new_session=True,
                                         close_fds=True)
            os.close(slave)
            self.master = master
        self._decoder = codecs.getincrementaldecoder(self.encoding)(errors="replace")
        self._thread = threading.Thread(target=self._reader, daemon=True, name=f"shell-{sid}")
        self._thread.start()

    def _read(self) -> bytes:
        if self.master is not None:
            try:
                return os.read(self.master, 65536)
            except OSError:
                return b""
        return self._out.read1(65536) if hasattr(self._out, "read1") else self._out.read(1)

    def _reader(self) -> None:
        while True:
            data = self._read()
            if not data:
                break
            text = self._decoder.decode(data)
            if text:
                fut = self.session.send_event_threadsafe("shell.output", {"session": self.sid}, text.encode("utf-8"))
                if fut is None:
                    break
                try:
                    fut.result(timeout=30)     # back-pressure: don't outrun the network
                except Exception:  # noqa: BLE001
                    break
        code = self.proc.wait()
        self.session.send_event_threadsafe("shell.exit", {"session": self.sid, "code": code})
        self.session.resources.pop(f"shell:{self.sid}", None)

    def write(self, data: bytes) -> None:
        if self.master is not None:
            os.write(self.master, data)
        else:
            text = data.decode("utf-8", errors="replace").replace("\r\n", "\n").replace("\n", "\r\n")
            self._in.write(text.encode(self.encoding, errors="replace"))
            self._in.flush()

    def interrupt(self) -> None:
        if self.master is not None:
            os.write(self.master, b"\x03")
        else:
            import signal
            try:
                os.kill(self.proc.pid, signal.CTRL_BREAK_EVENT)
            except Exception:  # noqa: BLE001
                pass

    def resize(self, cols: int, rows: int) -> None:
        if self.master is not None:
            import fcntl
            import struct
            import termios
            try:
                fcntl.ioctl(self.master, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
            except OSError:
                pass

    def close(self) -> None:
        if self.closed:
            return
        self.closed = True
        try:
            if sys.platform == "win32":
                subprocess.run(["taskkill", "/F", "/T", "/PID", str(self.proc.pid)], capture_output=True)
            else:
                import signal
                try:
                    os.killpg(self.proc.pid, signal.SIGHUP)
                except ProcessLookupError:
                    pass
                try:
                    self.proc.wait(2)
                except subprocess.TimeoutExpired:
                    os.killpg(self.proc.pid, signal.SIGKILL)
        except Exception:  # noqa: BLE001
            log.debug("shell close", exc_info=True)
        if self.master is not None:
            try:
                os.close(self.master)
            except OSError:
                pass


def register(agent) -> None:
    def get(session, params) -> ShellSession:
        sh = session.resources.get(f"shell:{params.get('session')}")
        if sh is None:
            raise ValueError("no such shell session")
        return sh

    @agent.method("shell.open", capability="shell")
    async def shell_open(session, params, payload):
        await session.require("shell", params.get("operator", "administrator"))
        sid = uuid.uuid4().hex[:12]
        sh = ShellSession(session, sid, params.get("shell"), int(params.get("cols", 120)), int(params.get("rows", 40)))
        session.resources[f"shell:{sid}"] = sh
        return {"session": sid, "pid": sh.proc.pid, "encoding": sh.encoding}

    @agent.method("shell.close")
    async def shell_close(session, params, payload):
        sh = session.resources.pop(f"shell:{params.get('session')}", None)
        if sh:
            sh.close()
        return {}

    @agent.notification("shell.input")
    async def shell_input(session, params, payload):
        get(session, params).write(payload)

    @agent.notification("shell.interrupt")
    async def shell_interrupt(session, params, payload):
        get(session, params).interrupt()

    @agent.notification("shell.resize")
    async def shell_resize(session, params, payload):
        get(session, params).resize(int(params.get("cols", 120)), int(params.get("rows", 40)))
