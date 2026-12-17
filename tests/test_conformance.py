"""Protocol conformance tests: the same checks against every agent implementation.

Each agent runs as a real subprocess (exactly as deployed) and talks TLS to a real
ConsoleServer.  Agents tested:
  * python : python -m remotecare.agent                     (always)
  * go     : agent-go/dist/remotecare-agent-<os>-<arch>[.exe] or $RC_GO_AGENT   (if built)

Build the Go agent first:   cd agent-go && go build -o dist/<name> ./cmd/remotecare-agent
"""
import asyncio
import contextlib
import json
import os
import platform
import subprocess
import sys
import time
from pathlib import Path

import pytest

from remotecare.common.enroll import make_code
from remotecare.common.protocol import RemoteError
from remotecare.console import transfers
from remotecare.console.server import ConsoleServer
from remotecare.console.settings import ConsoleSettings

ROOT = Path(__file__).resolve().parents[1]


def go_agent_path():
    if os.environ.get("RC_GO_AGENT"):
        return Path(os.environ["RC_GO_AGENT"])
    arch = {"x86_64": "amd64", "amd64": "amd64", "aarch64": "arm64", "arm64": "arm64"}.get(
        platform.machine().lower(), platform.machine().lower())
    osname = {"win32": "windows", "darwin": "macos"}.get(sys.platform, "linux")
    dist = ROOT / "agent-go" / "dist"
    candidates = [dist / ("remotecare-agent.exe" if osname == "windows" else f"remotecare-agent-{osname}-{arch}"),
                  dist / f"remotecare-agent-{osname}-{arch}.exe", dist / "remotecare-agent"]
    return next((c for c in candidates if c.exists()), None)


AGENTS = ["python"] + (["go"] if go_agent_path() else [])


def agent_argv(kind):
    if kind == "python":
        return [sys.executable, "-m", "remotecare.agent"]
    return [str(go_agent_path())]


@contextlib.asynccontextmanager
async def running(tmp_path, kind, extra_args=(), config=None, env_extra=None):
    settings = ConsoleSettings.load_or_create(tmp_path / "console")
    settings.port, settings.bind = 0, "127.0.0.1"
    server = ConsoleServer(tmp_path / "console", settings)
    await server.start()
    connected = asyncio.Event()
    server.on_connect.append(lambda c: connected.set())
    home = tmp_path / "home"
    home.mkdir(exist_ok=True)
    env = dict(os.environ, PYTHONPATH=str(ROOT), XDG_CONFIG_HOME=str(home / ".config"),
               LOCALAPPDATA=str(home / "AppData"), REMOTECARE_CONSENT=os.environ.get("REMOTECARE_CONSENT", "allow"))
    env.update(env_extra or {})
    # with an explicit config, the code must not carry a consent list (it would override the config)
    code = make_code(f"127.0.0.1:{server.port}", server.fingerprint, settings.secret,
                     None if config is not None else [], "Conformance")
    argv = agent_argv(kind) + ["--enroll", code, "--name", f"conf-{kind}"]
    if config is not None:
        cfg_path = tmp_path / "agent.json"
        cfg_path.write_text(json.dumps(config))
        argv += ["--config", str(cfg_path)]
    argv += list(extra_args)
    log = open(tmp_path / f"agent-{kind}.log", "w")
    proc = subprocess.Popen(argv, env=env, cwd=str(ROOT), stdout=log, stderr=subprocess.STDOUT)
    try:
        yield server, connected, proc
    finally:
        proc.terminate()
        try:
            proc.wait(10)
        except subprocess.TimeoutExpired:
            proc.kill()
        log.close()
        await server.stop()


async def connect(server, connected):
    await asyncio.wait_for(connected.wait(), 20)
    return next(iter(server.agents.values()))


def run(coro):
    return asyncio.run(asyncio.wait_for(coro, 120))


@pytest.mark.parametrize("kind", AGENTS)
def test_handshake_info_and_identity(tmp_path, kind):
    async def main():
        async with running(tmp_path, kind) as (server, connected, proc):
            conn = await connect(server, connected)
            info = conn.info
            assert info["name"] == f"conf-{kind}"
            assert info["group"] == "Conformance"
            assert info["protocol"] == 1
            assert {"sysinfo", "processes", "files", "shell"} <= set(info["capabilities"])
            assert set(info["policy"]) >= {"processes", "files", "shell", "view", "control", "consent_for"}
            assert server.known.token(conn.id), "console must have issued an identity token"
            first_id = conn.id
            # identity token persisted -> reconnecting as the same machine works
            await conn.close()
            connected.clear()
            conn2 = await connect(server, connected)
            assert conn2.id == first_id
            # status events arrive
            for _ in range(100):
                if conn2.status:
                    break
                await asyncio.sleep(0.1)
            assert {"mem", "uptime", "users"} <= set(conn2.status)
    run(main())


@pytest.mark.parametrize("kind", AGENTS)
def test_sysinfo_shape(tmp_path, kind):
    async def main():
        async with running(tmp_path, kind) as (server, connected, proc):
            conn = await connect(server, connected)
            info, _ = await conn.request("sys.info")
            for key in ("hostname", "platform", "system", "machine", "processor", "cpu_logical", "mem_total",
                        "mem_used", "mem_percent", "boot_time", "disks", "network", "users", "agent_version",
                        "agent_pid"):
                assert key in info, key
            assert info["cpu_logical"] >= 1 and info["mem_total"] > 0
            assert 0 < info["boot_time"] <= time.time()
            assert isinstance(info["disks"], list) and info["disks"], "at least one disk"
            assert {"device", "mount", "total", "free", "percent"} <= set(info["disks"][0])
            assert any(n["addresses"] for n in info["network"])
            pong, _ = await conn.request("agent.ping")
            assert abs(pong["time"] - time.time()) < 60
    run(main())


@pytest.mark.parametrize("kind", AGENTS)
def test_processes(tmp_path, kind):
    import psutil

    async def main():
        async with running(tmp_path, kind) as (server, connected, proc):
            conn = await connect(server, connected)
            res, _ = await conn.request("proc.list")
            rows = res["processes"]
            assert any(r["pid"] == os.getpid() for r in rows), "the test process must be listed"
            me = next(r for r in rows if r["pid"] == os.getpid())
            assert "python" in me["name"].lower()
            assert me["rss"] > 0 and me["ppid"] > 0 or sys.platform == "win32"
            assert res["self_pid"] == proc.pid
            # start a child, suspend/resume/priority/details/kill it
            cmd = f'"{sys.executable}" -c "import time; time.sleep(60)"'
            started, _ = await conn.request("proc.start", {"command": cmd})
            await asyncio.sleep(1.0)
            pid = started["pid"]
            kids = psutil.Process(pid).children(recursive=True)
            target = kids[0].pid if kids else pid
            await conn.request("proc.suspend", {"pid": target})
            if sys.platform != "win32":
                for _ in range(40):
                    if psutil.Process(target).status() == psutil.STATUS_STOPPED:
                        break
                    await asyncio.sleep(0.05)
                assert psutil.Process(target).status() == psutil.STATUS_STOPPED
            await conn.request("proc.resume", {"pid": target})
            await conn.request("proc.priority", {"pid": target, "level": "below_normal"})
            expected = psutil.BELOW_NORMAL_PRIORITY_CLASS if sys.platform == "win32" else 10
            assert psutil.Process(target).nice() == expected
            with pytest.raises(RemoteError):
                await conn.request("proc.priority", {"pid": target, "level": "ludicrous"})
            det, _ = await conn.request("proc.details", {"pid": target})
            assert "python" in str(det["name"]).lower() and det["pid"] == target
            res, _ = await conn.request("proc.kill", {"pid": pid, "tree": True})
            assert not res["alive"] and pid in res["killed"]
            assert not psutil.pid_exists(target) or psutil.Process(target).status() == psutil.STATUS_ZOMBIE
            with pytest.raises(RemoteError):
                await conn.request("proc.kill", {"pid": 999999999})
            with pytest.raises(RemoteError, match="itself"):
                await conn.request("proc.kill", {"pid": proc.pid})
    run(main())


@pytest.mark.parametrize("kind", AGENTS)
def test_files(tmp_path, kind):
    async def main():
        async with running(tmp_path, kind) as (server, connected, proc):
            conn = await connect(server, connected)
            roots, _ = await conn.request("fs.roots")
            assert roots["roots"] and roots["sep"] == os.sep and roots["home"]
            remote = tmp_path / "remote"
            await conn.request("fs.mkdir", {"path": str(remote / "sub")})
            big = tmp_path / "big.bin"
            big.write_bytes(os.urandom(3 * 1024 * 1024 + 12345))
            await transfers.upload_file(conn, big, str(remote / "sub" / "big.bin"))
            assert (remote / "sub" / "big.bin").read_bytes() == big.read_bytes()
            assert abs((remote / "sub" / "big.bin").stat().st_mtime - big.stat().st_mtime) < 2
            back = tmp_path / "back.bin"
            await transfers.download_file(conn, str(remote / "sub" / "big.bin"), back)
            assert back.read_bytes() == big.read_bytes()
            (remote / "empty.txt").write_bytes(b"")
            (remote / ".hidden").write_text("x")
            listing, _ = await conn.request("fs.list", {"path": str(remote)})
            names = [e["name"] for e in listing["entries"]]
            assert names[0] == "sub" and set(names) == {"sub", "empty.txt", ".hidden"}
            ent = {e["name"]: e for e in listing["entries"]}
            assert ent["sub"]["dir"] and not ent["empty.txt"]["dir"] and ent[".hidden"]["hidden"]
            assert ent["sub"]["mode"].startswith("d")
            st, _ = await conn.request("fs.stat", {"path": str(remote / "sub" / "big.bin")})
            assert st["size"] == big.stat().st_size
            h, _ = await conn.request("fs.hash", {"path": str(remote / "sub" / "big.bin")})
            import hashlib
            assert h["sha256"] == hashlib.sha256(big.read_bytes()).hexdigest()
            await transfers.download_tree(conn, str(remote), tmp_path / "tree", os.sep)
            assert (tmp_path / "tree" / "sub" / "big.bin").read_bytes() == big.read_bytes()
            await conn.request("fs.rename", {"src": str(remote / "empty.txt"), "dst": str(remote / "renamed.txt")})
            assert (remote / "renamed.txt").exists()
            await conn.request("fs.delete", {"path": str(remote), "recursive": True})
            assert not remote.exists()
            with pytest.raises(RemoteError):
                await conn.request("fs.list", {"path": str(remote)})
    run(main())


@pytest.mark.parametrize("kind", AGENTS)
def test_shell(tmp_path, kind):
    async def main():
        async with running(tmp_path, kind) as (server, connected, proc):
            conn = await connect(server, connected)
            out, got, exited = [], asyncio.Event(), asyncio.Event()

            def on_evt(c, ev, data, payload):
                if ev == "shell.output":
                    out.append(payload.decode("utf-8"))
                    if "HELLO_42" in "".join(out):
                        got.set()
                elif ev == "shell.exit":
                    exited.set()
            server.on_event.append(on_evt)
            res, _ = await conn.request("shell.open", {"cols": 80, "rows": 24})
            cmd = b"echo HELLO_%COMPUTERNAME:~0,0%42\n" if sys.platform == "win32" else b"echo HELLO_$((40+2))\n"
            await conn.notify("shell.input", {"session": res["session"]}, cmd)
            await asyncio.wait_for(got.wait(), 15)
            await conn.notify("shell.input", {"session": res["session"]}, b"exit\n")
            await asyncio.wait_for(exited.wait(), 15)
    run(main())


@pytest.mark.parametrize("kind", AGENTS)
def test_policy_enforced_by_agent(tmp_path, kind):
    config = {"policy": {"allow_processes": True, "allow_files": True, "allow_shell": False,
                         "allow_view": True, "allow_control": True, "consent_for": ["files"],
                         "consent_timeout": 5, "consent_fallback": "deny", "notify_user": False}}

    async def main():
        async with running(tmp_path, kind, config=config, env_extra={"REMOTECARE_CONSENT": "deny"}) as (
                server, connected, proc):
            conn = await connect(server, connected)
            assert conn.info["policy"]["shell"] is False
            with pytest.raises(RemoteError, match="disabled"):
                await conn.request("shell.open")
            with pytest.raises(RemoteError, match="denied"):
                await conn.request("fs.roots")
            await conn.request("proc.list")      # not in consent_for -> allowed
    run(main())


@pytest.mark.parametrize("kind", AGENTS)
def test_heartbeat(tmp_path, kind, monkeypatch):
    import remotecare.console.server as srvmod
    monkeypatch.setattr(srvmod, "PING_INTERVAL", 0.3)
    monkeypatch.setattr(srvmod, "IDLE_TIMEOUT", 1.5)

    async def main():
        async with running(tmp_path, kind) as (server, connected, proc):
            conn = await connect(server, connected)
            await asyncio.sleep(3.0)            # agent must answer pings to stay connected
            assert conn.id in server.agents and server.agents[conn.id] is conn
    run(main())


@pytest.mark.parametrize("kind", AGENTS)
def test_wrong_pin_refused(tmp_path, kind):
    async def main():
        settings = ConsoleSettings.load_or_create(tmp_path / "console")
        settings.port, settings.bind = 0, "127.0.0.1"
        server = ConsoleServer(tmp_path / "console", settings)
        await server.start()
        env = dict(os.environ, PYTHONPATH=str(ROOT), XDG_CONFIG_HOME=str(tmp_path / "cfg"),
                   LOCALAPPDATA=str(tmp_path / "cfg"))
        code = make_code(f"127.0.0.1:{server.port}", "AA:" * 31 + "AA", settings.secret, [])
        p = subprocess.Popen(agent_argv(kind) + ["--enroll", code], env=env, cwd=str(ROOT),
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        await asyncio.sleep(3)
        assert not server.agents
        p.terminate()
        out = p.communicate(timeout=10)[0].decode(errors="replace")
        assert "fingerprint" in out.lower(), out
        await server.stop()
    run(main())


# ----------------------------------------------------------------------------- remote desktop
HAS_DISPLAY = not sys.platform.startswith("linux") or bool(os.environ.get("DISPLAY"))


class FrameSink:
    """Collects screen.frame events, acknowledges them and rebuilds the remote framebuffer."""

    def __init__(self, server):
        from PIL import Image
        self.Image = Image
        self.frames, self.fb, self.new = [], None, asyncio.Event()
        server.on_event.append(self.on_evt)

    def on_evt(self, c, ev, data, payload):
        if ev != "screen.frame":
            return
        import io
        if data.get("w") and (self.fb is None or self.fb.size != (data["w"], data["h"])):
            self.fb = self.Image.new("RGB", (data["w"], data["h"]))
        off = 0
        for x, y, w, h, n in data.get("rects", []):
            tile = self.Image.open(io.BytesIO(payload[off:off + n]))
            assert tile.size == (w, h)
            self.fb.paste(tile, (x, y))
            off += n
        assert off == len(payload)
        self.frames.append((data, len(payload)))
        self.new.set()
        if payload:
            asyncio.ensure_future(c.notify("screen.ack", {"session": data["session"], "seq": data["seq"]}))

    async def wait(self, pred, timeout=15):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            for data, n in self.frames:
                if pred(data, n):
                    return data
            self.new.clear()
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(self.new.wait(), 0.5)
        raise AssertionError("expected frame not received")


def mss_instance():
    import mss
    return mss.MSS() if hasattr(mss, "MSS") else mss.mss()


def mouse_pos():
    from pynput.mouse import Controller
    return Controller().position


@pytest.mark.skipif(not HAS_DISPLAY, reason="no display")
@pytest.mark.parametrize("kind", AGENTS)
def test_screen(tmp_path, kind):
    import mss
    from PIL import Image, ImageChops, ImageStat

    async def main():
        async with running(tmp_path, kind) as (server, connected, proc):
            conn = await connect(server, connected)
            assert {"screen", "clipboard"} <= set(conn.info["capabilities"])
            res, _ = await conn.request("screen.monitors")
            mons = res["monitors"]
            assert mons[0]["index"] == 0 and mons[0]["label"] == "All monitors" and len(mons) >= 2
            mon = mons[1]
            W, H = mon["width"], mon["height"]
            with mss_instance() as sct:
                assert any((m["left"], m["top"], m["width"], m["height"]) == (mon["left"], mon["top"], W, H)
                           for m in sct.monitors[1:]), (mon, sct.monitors)
            sink = FrameSink(server)
            start, _ = await conn.request("screen.start", {"monitor": 1, "fps": 20, "quality": 80,
                                                           "control": False})
            sid = start["session"]
            key = await sink.wait(lambda d, n: d.get("key"))
            assert (key["w"], key["h"]) == (W, H)
            assert sum(r[2] * r[3] for r in key["rects"]) == W * H, "key frame must cover the screen"
            assert key["seq"] >= 1 and key["session"] == sid
            # the rebuilt framebuffer looks like a local screenshot of the same monitor
            await asyncio.sleep(0.5)
            with mss_instance() as sct:
                shot = sct.grab({"left": mon["left"], "top": mon["top"], "width": W, "height": H})
            local = Image.frombytes("RGB", shot.size, shot.bgra, "raw", "BGRX")
            diff = ImageStat.Stat(ImageChops.difference(local, sink.fb)).mean
            assert max(diff) < 12, diff
            # idle screen -> no full frames are re-sent
            await asyncio.sleep(1.0)
            count = len(sink.frames)
            await asyncio.sleep(1.5)
            full = next(n for d, n in sink.frames if d.get("key"))
            assert sum(n for _, n in sink.frames[count:]) < full / 2
            # view-only: input is ignored
            before = mouse_pos()
            await conn.notify("input.mouse", {"session": sid, "action": "move", "x": 0.9, "y": 0.9})
            await asyncio.sleep(0.5)
            assert mouse_pos() == before
            with pytest.raises(RemoteError):
                await conn.request("clipboard.set", {"session": sid, "text": "x"})
            # control: the mouse moves and the cursor position is reported back
            await conn.request("screen.set_control", {"session": sid, "control": True})
            await conn.notify("input.mouse", {"session": sid, "action": "move", "x": 0.5, "y": 0.25})
            await asyncio.sleep(0.5)
            x, y = mouse_pos()
            ex, ey = mon["left"] + int(0.5 * (W - 1)), mon["top"] + int(0.25 * (H - 1))
            assert abs(x - ex) <= 2 and abs(y - ey) <= 2, ((x, y), (ex, ey))
            cur = await sink.wait(lambda d, n: d.get("cursor") and abs(d["cursor"][0] - 0.5) < 0.01
                                  and abs(d["cursor"][1] - 0.25) < 0.01)
            assert cur
            # scale change -> new key frame with half the size
            await conn.notify("screen.config", {"session": sid, "scale": 0.5, "quality": 50})
            half = await sink.wait(lambda d, n: d.get("key") and d.get("w") == W // 2)
            assert half["h"] == H // 2
            # refresh -> key frame
            n0 = len(sink.frames)
            await conn.notify("screen.refresh", {"session": sid})
            await sink.wait(lambda d, n: d.get("key") and sink.frames.index((d, n)) >= n0)
            # unknown session
            with pytest.raises(RemoteError):
                await conn.request("screen.set_control", {"session": "nope", "control": True})
            await conn.request("screen.stop", {"session": sid})
            await asyncio.sleep(0.5)
            n1 = len(sink.frames)
            await asyncio.sleep(1.0)
            assert len(sink.frames) == n1, "frames after screen.stop"
    run(main())


def clipboard_tool_available():
    if not sys.platform.startswith("linux"):
        return True
    import shutil
    return any(shutil.which(t) for t in ("xclip", "xsel", "wl-copy"))


@pytest.mark.skipif(not HAS_DISPLAY or not clipboard_tool_available(), reason="no display / clipboard tool")
@pytest.mark.parametrize("kind", AGENTS)
def test_clipboard(tmp_path, kind):
    async def main():
        async with running(tmp_path, kind) as (server, connected, proc):
            conn = await connect(server, connected)
            start, _ = await conn.request("screen.start", {"monitor": 1, "fps": 2, "control": True})
            sid = start["session"]
            text = "RemoteCare clipboard \u00e9\u00e8 \u4e2d\u6587 " + str(time.time())
            await conn.request("clipboard.set", {"session": sid, "text": text})
            got, _ = await conn.request("clipboard.get", {"session": sid})
            assert got["text"] == text
            await conn.request("screen.stop", {"session": sid})
            with pytest.raises(RemoteError):
                await conn.request("clipboard.get", {"session": sid})
    run(main())


@pytest.mark.skipif(not sys.platform.startswith("linux") or not os.environ.get("DISPLAY"), reason="X11 only")
@pytest.mark.parametrize("kind", AGENTS)
def test_keyboard_x11(tmp_path, kind):
    """Types into an `xev` window and checks the key events it reports."""
    import shutil
    if not shutil.which("xev"):
        pytest.skip("xev not installed")

    async def main():
        async with running(tmp_path, kind) as (server, connected, proc):
            conn = await connect(server, connected)
            sink = FrameSink(server)
            start, _ = await conn.request("screen.start", {"monitor": 1, "fps": 10, "control": True})
            sid = start["session"]
            await sink.wait(lambda d, n: d.get("key"))
            xev = subprocess.Popen(["xev", "-geometry", "300x200+0+0", "-event", "keyboard"],
                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
            try:
                # the new window shows up as a dirty rectangle near the top-left corner
                await sink.wait(lambda d, n: n and not d.get("key") and any(r[0] < 320 and r[1] < 220
                                                                           for r in d["rects"]))
                await conn.notify("input.mouse", {"session": sid, "action": "click", "button": "left",
                                                  "x": 100 / sink.fb.width, "y": 100 / sink.fb.height})
                await asyncio.sleep(0.5)
                await conn.notify("input.text", {"session": sid, "text": "aZ9!\u00e9"})
                await conn.notify("input.key", {"session": sid, "key": "f5", "down": True})
                await conn.notify("input.key", {"session": sid, "key": "f5", "down": False})
                await conn.notify("input.combo", {"session": sid, "keys": ["ctrl", "c"]})
                await asyncio.sleep(1.5)
            finally:
                xev.terminate()
                out = xev.communicate(timeout=10)[0]
            pressed = [line.split("keysym 0x")[1].split(",")[1].strip().rstrip(")")
                       for line in out.splitlines() if "keysym 0x" in line]
            print("xev keysyms:", pressed)
            for sym in ("a", "Z", "9", "exclam", "eacute", "F5", "Control_L", "c"):
                assert sym in pressed, (sym, pressed)
            await conn.request("screen.stop", {"session": sid})
    run(main())
