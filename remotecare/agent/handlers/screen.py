"""Remote desktop: screen streaming (view) and input injection (control).

Streaming strategy
------------------
* Capture with `mss` (fast native capture on Windows/macOS/X11).
* If the raw frame is byte-identical to the previous one, nothing is sent.
* Otherwise the frame is diffed against the previous one in horizontal bands
  and only the changed rectangles are JPEG-encoded and sent ("dirty rects").
* Flow control: at most MAX_INFLIGHT frames may be un-acknowledged by the
  console, so a slow link lowers the frame rate instead of building latency.
"""
from __future__ import annotations

import asyncio
import io
import logging
import os
import subprocess
import sys
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from typing import List, Optional

log = logging.getLogger("agent.screen")

MAX_INFLIGHT = 2
BAND = 64


def _wayland_warning() -> Optional[str]:
    if sys.platform.startswith("linux") and os.environ.get("XDG_SESSION_TYPE") == "wayland":
        return ("This Linux session uses Wayland: screen capture/control only works for X11 apps "
                "(XWayland). Log in with an 'Xorg' session for full remote desktop support.")
    return None


def _mss():
    import mss
    return getattr(mss, "MSS", None)() if hasattr(mss, "MSS") else mss.mss()


def list_monitors() -> dict:
    with _mss() as sct:
        mons = [{"index": i, "left": m["left"], "top": m["top"], "width": m["width"], "height": m["height"],
                 "label": "All monitors" if i == 0 else f"Monitor {i} ({m['width']}x{m['height']})"}
                for i, m in enumerate(sct.monitors)]
    return {"monitors": mons, "warning": _wayland_warning()}


class ScreenSession:
    def __init__(self, session, sid: str, params: dict, control: bool):
        self.session = session
        self.sid = sid
        self.control = control
        self.monitor = int(params.get("monitor", 1))
        self.fps = float(params.get("fps", 15))
        self.quality = int(params.get("quality", 70))
        self.scale = float(params.get("scale", 1.0))
        self.closed = False
        self.seq = 0
        self.inflight = 0
        self._ack = asyncio.Event()
        self._force_key = True
        self._prev_raw = None
        self._prev_img = None
        self._geom = None                 # monitor geometry in OS input coordinates
        self._sct = None
        self._mouse = None
        self._kbd = None
        self._pressed_keys: set = set()
        self._pressed_buttons: set = set()
        self._last_cursor = None
        self._cap = ThreadPoolExecutor(1, thread_name_prefix=f"cap-{sid}")
        self._inp = ThreadPoolExecutor(1, thread_name_prefix=f"inp-{sid}")
        self.stats = {"frames": 0, "bytes": 0}
        self.task = session.spawn(self._run())

    # ------------------------------------------------------------ capturing
    def _grab(self):
        """Runs in the capture thread.  Returns (header, payload) or None."""
        from PIL import Image, ImageChops

        if self._sct is None:
            self._sct = _mss()
        mons = self._sct.monitors
        if self.monitor >= len(mons):
            self.monitor = 1 if len(mons) > 1 else 0
        mon = mons[self.monitor]
        self._geom = (mon["left"], mon["top"], mon["width"], mon["height"])
        shot = self._sct.grab(mon)
        raw = shot.bgra
        cursor = self._cursor_pos()
        key = self._force_key
        if not key and raw == self._prev_raw:
            if cursor != self._last_cursor:
                self._last_cursor = cursor
                return {"cursor": cursor, "rects": []}, b""
            return None
        self._prev_raw = raw
        img = Image.frombytes("RGB", shot.size, raw, "raw", "BGRX")
        if self.scale < 0.999:
            img = img.resize((max(1, int(img.width * self.scale)), max(1, int(img.height * self.scale))),
                             Image.BILINEAR)
        prev = self._prev_img
        self._prev_img = img
        w, h = img.size
        if key or prev is None or prev.size != img.size:
            rects = [(0, 0, w, h)]
            key = True
        else:
            rects = self._dirty_rects(ImageChops.difference(img, prev), w, h)
            if not rects:
                self._last_cursor = cursor
                return {"cursor": cursor, "rects": []}, b""
        self._force_key = False
        self._last_cursor = cursor
        parts: List[bytes] = []
        meta = []
        sub = 0 if self.quality >= 90 else 2
        for (x0, y0, x1, y1) in rects:
            buf = io.BytesIO()
            img.crop((x0, y0, x1, y1)).save(buf, "JPEG", quality=self.quality, subsampling=sub)
            data = buf.getvalue()
            parts.append(data)
            meta.append([x0, y0, x1 - x0, y1 - y0, len(data)])
        return {"w": w, "h": h, "rects": meta, "key": key, "cursor": cursor}, b"".join(parts)

    @staticmethod
    def _dirty_rects(diff, w: int, h: int):
        rects = []
        cur = None
        for y in range(0, h, BAND):
            y1 = min(h, y + BAND)
            bb = diff.crop((0, y, w, y1)).getbbox()
            if bb:
                r = [bb[0], y + bb[1], bb[2], y + bb[3]]
                if cur and cur[3] >= y:     # touches the previous band -> merge
                    cur = [min(cur[0], r[0]), cur[1], max(cur[2], r[2]), r[3]]
                else:
                    if cur:
                        rects.append(cur)
                    cur = r
            elif cur:
                rects.append(cur)
                cur = None
        if cur:
            rects.append(cur)
        out = []
        for x0, y0, x1, y1 in rects:        # align to 8px (JPEG blocks) to avoid seams
            x0, y0 = max(0, x0 - x0 % 8), max(0, y0 - y0 % 8)
            x1, y1 = min(w, x1 + (-x1) % 8), min(h, y1 + (-y1) % 8)
            out.append((x0, y0, x1, y1))
        return out

    def _cursor_pos(self):
        try:
            if self._mouse is None:
                from pynput.mouse import Controller
                self._mouse = Controller()
            x, y = self._mouse.position
            left, top, w, h = self._geom
            nx, ny = (x - left) / w, (y - top) / h
            if 0 <= nx <= 1 and 0 <= ny <= 1:
                return [round(nx, 5), round(ny, 5)]
        except Exception:  # noqa: BLE001
            pass
        return None

    async def _run(self) -> None:
        loop = asyncio.get_running_loop()
        try:
            while not self.closed:
                t0 = time.monotonic()
                if self.inflight >= MAX_INFLIGHT:
                    self._ack.clear()
                    try:
                        await asyncio.wait_for(self._ack.wait(), 3.0)
                    except asyncio.TimeoutError:
                        self.inflight = 0          # console stalled; resync
                        self._force_key = True
                    continue
                result = await loop.run_in_executor(self._cap, self._grab)
                if self.closed:
                    break
                if result is not None:
                    hdr, payload = result
                    self.seq += 1
                    hdr.update({"session": self.sid, "seq": self.seq})
                    await self.session.send_event("screen.frame", hdr, payload)
                    if payload:
                        self.inflight += 1
                        self.stats["frames"] += 1
                        self.stats["bytes"] += len(payload)
                delay = max(0.0, 1.0 / max(self.fps, 0.5) - (time.monotonic() - t0))
                await asyncio.sleep(delay if delay > 0 else 0.001)
        except asyncio.CancelledError:
            pass
        except Exception as e:  # noqa: BLE001
            log.exception("screen session failed")
            await self.session.send_event("screen.stopped", {"session": self.sid, "reason": str(e)})
        finally:
            self.close()

    def ack(self, seq: int) -> None:
        self.inflight = max(0, self.inflight - 1)
        self._ack.set()

    def configure(self, params: dict) -> None:
        if "fps" in params:
            self.fps = max(0.5, min(60.0, float(params["fps"])))
        if "quality" in params:
            self.quality = max(5, min(95, int(params["quality"])))
        if "scale" in params:
            self.scale = max(0.1, min(1.0, float(params["scale"])))
        if "monitor" in params:
            self.monitor = int(params["monitor"])
        self._force_key = True

    # --------------------------------------------------------------- input
    def _abs(self, nx: float, ny: float):
        left, top, w, h = self._geom
        nx, ny = min(max(nx, 0.0), 1.0), min(max(ny, 0.0), 1.0)
        return int(left + nx * (w - 1)), int(top + ny * (h - 1))

    def input(self, kind: str, params: dict) -> None:
        if not self.control:
            raise PermissionError("session is view-only")
        if self._geom is None:
            return
        self._inp.submit(self._do_input, kind, params)

    def _do_input(self, kind: str, p: dict) -> None:
        try:
            from pynput.keyboard import Controller as KController
            from pynput.mouse import Button, Controller as MController
            if self._mouse is None:
                self._mouse = MController()
            if self._kbd is None:
                self._kbd = KController()
            if kind == "mouse":
                action = p.get("action", "move")
                if "x" in p and "y" in p:
                    self._mouse.position = self._abs(float(p["x"]), float(p["y"]))
                btn = {"left": Button.left, "right": Button.right, "middle": Button.middle}.get(p.get("button", "left"))
                if action == "down":
                    self._mouse.press(btn)
                    self._pressed_buttons.add(btn)
                elif action == "up":
                    self._mouse.release(btn)
                    self._pressed_buttons.discard(btn)
                elif action == "click":
                    self._mouse.click(btn, int(p.get("count", 1)))
                elif action == "scroll":
                    self._mouse.scroll(int(p.get("dx", 0)), int(p.get("dy", 0)))
            elif kind == "key":
                k = _key(p["key"])
                if p.get("down", True):
                    self._kbd.press(k)
                    self._pressed_keys.add(k)
                else:
                    self._kbd.release(k)
                    self._pressed_keys.discard(k)
            elif kind == "text":
                self._kbd.type(p.get("text", ""))
            elif kind == "combo":
                keys = [_key(k) for k in p.get("keys", [])]
                for k in keys:
                    self._kbd.press(k)
                for k in reversed(keys):
                    self._kbd.release(k)
        except Exception as e:  # noqa: BLE001
            log.debug("input %s failed: %s", kind, e)

    def _release_all(self) -> None:
        try:
            for k in list(self._pressed_keys):
                self._kbd.release(k)
            for b in list(self._pressed_buttons):
                self._mouse.release(b)
        except Exception:  # noqa: BLE001
            pass
        self._pressed_keys.clear()
        self._pressed_buttons.clear()

    def close(self) -> None:
        if self.closed:
            return
        self.closed = True
        self._ack.set()
        self.session.resources.pop(f"screen:{self.sid}", None)
        self._inp.submit(self._release_all)
        self._inp.shutdown(wait=False)
        sct = self._sct

        def _close_sct():
            if sct is not None:
                try:
                    sct.close()
                except Exception:  # noqa: BLE001
                    pass
        self._cap.submit(_close_sct)
        self._cap.shutdown(wait=False)
        if not self.task.done() and asyncio.current_task() is not self.task:
            self.task.cancel()


def _key(name: str):
    from pynput.keyboard import Key, KeyCode
    if len(name) == 1:
        return KeyCode.from_char(name)
    k = getattr(Key, name, None)
    if k is None:
        raise ValueError(f"unknown key {name!r}")
    return k


# ------------------------------------------------------------------ clipboard
class _WinClipboard:
    """Win32 clipboard through ctypes (CF_UNICODETEXT): exact Unicode round trip, no console
    code page involved (the previous PowerShell approach mangled non-ASCII text)."""
    CF_UNICODETEXT = 13
    GMEM_MOVEABLE = 0x0002

    def __init__(self):
        import ctypes
        from ctypes import wintypes
        self.ctypes = ctypes
        u = ctypes.WinDLL("user32", use_last_error=True)
        k = ctypes.WinDLL("kernel32", use_last_error=True)
        u.OpenClipboard.argtypes, u.OpenClipboard.restype = [wintypes.HWND], wintypes.BOOL
        u.CloseClipboard.argtypes, u.CloseClipboard.restype = [], wintypes.BOOL
        u.EmptyClipboard.argtypes, u.EmptyClipboard.restype = [], wintypes.BOOL
        u.GetClipboardData.argtypes, u.GetClipboardData.restype = [wintypes.UINT], wintypes.HANDLE
        u.SetClipboardData.argtypes, u.SetClipboardData.restype = [wintypes.UINT, wintypes.HANDLE], wintypes.HANDLE
        k.GlobalAlloc.argtypes, k.GlobalAlloc.restype = [wintypes.UINT, ctypes.c_size_t], wintypes.HGLOBAL
        k.GlobalFree.argtypes, k.GlobalFree.restype = [wintypes.HGLOBAL], wintypes.HGLOBAL
        k.GlobalLock.argtypes, k.GlobalLock.restype = [wintypes.HGLOBAL], ctypes.c_void_p
        k.GlobalUnlock.argtypes, k.GlobalUnlock.restype = [wintypes.HGLOBAL], wintypes.BOOL
        self.u, self.k = u, k

    def _open(self):
        for _ in range(20):          # another application may hold the clipboard briefly
            if self.u.OpenClipboard(None):
                return
            time.sleep(0.025)
        raise RuntimeError("the clipboard is in use by another application")

    def get(self) -> str:
        self._open()
        try:
            h = self.u.GetClipboardData(self.CF_UNICODETEXT)
            if not h:
                return ""            # empty or not text
            p = self.k.GlobalLock(h)
            if not p:
                raise RuntimeError("GlobalLock failed")
            try:
                return self.ctypes.wstring_at(p)
            finally:
                self.k.GlobalUnlock(h)
        finally:
            self.u.CloseClipboard()

    def set(self, text: str) -> None:
        data = text.encode("utf-16-le") + b"\0\0"
        self._open()
        try:
            self.u.EmptyClipboard()
            h = self.k.GlobalAlloc(self.GMEM_MOVEABLE, len(data))
            if not h:
                raise RuntimeError("GlobalAlloc failed")
            p = self.k.GlobalLock(h)
            if not p:
                self.k.GlobalFree(h)
                raise RuntimeError("GlobalLock failed")
            self.ctypes.memmove(p, data, len(data))
            self.k.GlobalUnlock(h)
            if not self.u.SetClipboardData(self.CF_UNICODETEXT, h):
                self.k.GlobalFree(h)     # ownership is only transferred on success
                raise RuntimeError("SetClipboardData failed")
        finally:
            self.u.CloseClipboard()


def _utf8_env() -> dict:
    # pbcopy/pbpaste choose the text encoding from the locale (agents started by launchd have none)
    return dict(os.environ, LANG="en_US.UTF-8", LC_ALL="en_US.UTF-8")


def clipboard_get() -> str:
    if sys.platform == "win32":
        return _WinClipboard().get()
    if sys.platform == "darwin":
        return subprocess.run(["pbpaste"], capture_output=True, env=_utf8_env()).stdout.decode("utf-8", "replace")
    for cmd in (["wl-paste", "-n"], ["xclip", "-selection", "clipboard", "-o"], ["xsel", "-b", "-o"]):
        try:
            r = subprocess.run(cmd, capture_output=True, timeout=5)
            if r.returncode == 0:
                return r.stdout.decode("utf-8", "replace")
        except (OSError, subprocess.TimeoutExpired):
            continue
    raise RuntimeError("no clipboard tool available (install xclip, xsel or wl-clipboard)")


def clipboard_set(text: str) -> None:
    data = text.encode("utf-8")
    if sys.platform == "win32":
        _WinClipboard().set(text)
        return
    if sys.platform == "darwin":
        subprocess.run(["pbcopy"], input=data, check=True, env=_utf8_env())
        return
    for cmd in (["wl-copy"], ["xclip", "-selection", "clipboard"], ["xsel", "-b", "-i"]):
        try:
            # xclip/xsel fork a daemon that owns the selection; don't wait on its pipes
            p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            p.communicate(data, timeout=5)
            if p.returncode == 0:
                return
        except (OSError, subprocess.TimeoutExpired):
            continue
    raise RuntimeError("no clipboard tool available (install xclip, xsel or wl-clipboard)")


def register(agent) -> None:
    def get(session, params) -> ScreenSession:
        s = session.resources.get(f"screen:{params.get('session')}")
        if s is None:
            raise ValueError("no such screen session")
        return s

    @agent.method("screen.monitors", capability="screen")
    async def monitors(session, params, payload):
        if not session.policy.allow_view:
            raise PermissionError("screen viewing is disabled by policy")
        return await asyncio.to_thread(list_monitors)

    @agent.method("screen.start")
    async def start(session, params, payload):
        control = bool(params.get("control"))
        await session.require("control" if control else "view", params.get("operator", "administrator"))
        sid = uuid.uuid4().hex[:12]
        s = ScreenSession(session, sid, params, control)
        session.resources[f"screen:{sid}"] = s
        return {"session": sid, "control": control, "warning": _wayland_warning()}

    @agent.method("screen.set_control")
    async def set_control(session, params, payload):
        s = get(session, params)
        want = bool(params.get("control"))
        if want and not s.control:
            await session.require("control", params.get("operator", "administrator"))
        s.control = want
        if not want:
            s._inp.submit(s._release_all)
        return {"control": s.control}

    @agent.method("screen.stop")
    async def stop(session, params, payload):
        s = session.resources.get(f"screen:{params.get('session')}")
        if s:
            s.close()
        return {}

    @agent.method("clipboard.get", capability="clipboard")
    async def clip_get(session, params, payload):
        get(session, params)  # only within an active screen session
        return {"text": await asyncio.to_thread(clipboard_get)}

    @agent.method("clipboard.set")
    async def clip_set(session, params, payload):
        s = get(session, params)
        if not s.control:
            raise PermissionError("session is view-only")
        await asyncio.to_thread(clipboard_set, params.get("text", ""))
        return {}

    @agent.notification("screen.ack")
    async def ack(session, params, payload):
        get(session, params).ack(int(params.get("seq", 0)))

    @agent.notification("screen.config")
    async def config(session, params, payload):
        get(session, params).configure(params)

    @agent.notification("screen.refresh")
    async def refresh(session, params, payload):
        get(session, params)._force_key = True

    for kind in ("mouse", "key", "text", "combo"):
        def make(kind=kind):
            @agent.notification(f"input.{kind}")
            async def _inp(session, params, payload):
                get(session, params).input(kind, params)
        make()
