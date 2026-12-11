"""Runs the asyncio ConsoleServer in a background thread and bridges it to Qt.

* Network callbacks are re-emitted as Qt signals (delivered in the GUI thread).
* `Bridge.call(coro, ok, err)` runs a coroutine on the network loop and calls
  `ok(result)` or `err(exception)` back in the GUI thread.
"""
from __future__ import annotations

import asyncio
import logging
import threading
from pathlib import Path
from typing import Any, Callable, Optional

from PySide6.QtCore import QObject, Qt, Signal, Slot

from .server import AgentConnection, ConsoleServer

log = logging.getLogger("console.bridge")


class _Invoker(QObject):
    invoke = Signal(object)

    def __init__(self):
        super().__init__()
        self.invoke.connect(self._run, Qt.QueuedConnection)

    @Slot(object)
    def _run(self, fn):
        try:
            fn()
        except RuntimeError as e:          # receiver widget already deleted
            if "already deleted" not in str(e):
                log.exception("GUI callback failed")
        except Exception:  # noqa: BLE001
            log.exception("GUI callback failed")


class Bridge(QObject):
    agent_connected = Signal(object)            # AgentConnection
    agent_disconnected = Signal(object)         # AgentConnection
    agent_event = Signal(object, str, object, object)   # conn, event, data, payload
    server_started = Signal()
    server_failed = Signal(str)

    def __init__(self, data_dir: Path):
        super().__init__()
        self.data_dir = data_dir
        self.loop = asyncio.new_event_loop()
        self.server = ConsoleServer(data_dir)
        self._invoker = _Invoker()
        self.server.on_connect.append(lambda c: self.agent_connected.emit(c))
        self.server.on_disconnect.append(lambda c: self.agent_disconnected.emit(c))
        self.server.on_event.append(lambda c, e, d, p: self.agent_event.emit(c, e, d, p))
        self._thread = threading.Thread(target=self._run, daemon=True, name="network")

    def start(self) -> None:
        self._thread.start()

    def _run(self) -> None:
        asyncio.set_event_loop(self.loop)
        try:
            self.loop.run_until_complete(self.server.start())
        except Exception as e:  # noqa: BLE001
            self.server_failed.emit(str(e))
        else:
            self.server_started.emit()
        self.loop.run_forever()

    def restart_server(self) -> None:
        async def _restart():
            await self.server.stop()
            await self.server.start()
        self.call(_restart(), lambda _r: self.server_started.emit(), lambda e: self.server_failed.emit(str(e)))

    def stop(self) -> None:
        if not self.loop.is_running():
            return
        fut = asyncio.run_coroutine_threadsafe(self.server.stop(), self.loop)
        try:
            fut.result(5)
        except Exception:  # noqa: BLE001
            pass
        self.loop.call_soon_threadsafe(self.loop.stop)

    def in_gui(self, fn: Callable[[], None]) -> None:
        """Schedule fn() in the GUI thread (thread-safe)."""
        self._invoker.invoke.emit(fn)

    def call(self, coro, ok: Optional[Callable[[Any], None]] = None,
             err: Optional[Callable[[BaseException], None]] = None) -> "asyncio.Future":
        fut = asyncio.run_coroutine_threadsafe(coro, self.loop)

        def done(f):
            if f.cancelled():
                return
            exc = f.exception()
            if exc is not None:
                if err:
                    self.in_gui(lambda: err(exc))
                else:
                    log.warning("background call failed: %s", exc)
            elif ok:
                res = f.result()
                self.in_gui(lambda: ok(res))
        fut.add_done_callback(done)
        return fut

    def request(self, conn: AgentConnection, method: str, params: Optional[dict] = None, payload: bytes = b"",
                ok=None, err=None, timeout: float = 60.0, with_payload: bool = False):
        """ok(result) - or ok((result, payload)) when with_payload=True."""
        async def _req():
            res, data = await conn.request(method, params, payload, timeout)
            return (res, data) if with_payload else res
        return self.call(_req(), ok, err)

    def notify(self, conn: AgentConnection, method: str, params: Optional[dict] = None, payload: bytes = b"") -> None:
        asyncio.run_coroutine_threadsafe(conn.notify(method, params, payload), self.loop)

    def threadsafe_event(self) -> asyncio.Event:
        """Create an asyncio.Event owned by the network loop (for cancellation flags)."""
        return asyncio.run_coroutine_threadsafe(_make_event(), self.loop).result(5)

    def set_event(self, ev: asyncio.Event) -> None:
        self.loop.call_soon_threadsafe(ev.set)


async def _make_event() -> asyncio.Event:
    return asyncio.Event()
