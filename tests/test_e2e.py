"""End-to-end tests: real console server + real agent over TLS on localhost."""
import asyncio
import contextlib
import io
import os
import sys
from pathlib import Path

import psutil
import pytest

from remotecare.agent.config import AgentConfig, Policy
from remotecare.agent.core import Agent
from remotecare.common.protocol import RemoteError
from remotecare.console import transfers
from remotecare.console.server import ConsoleServer
from remotecare.console.settings import ConsoleSettings


@contextlib.asynccontextmanager
async def harness(tmp_path: Path, policy: Policy = None, secret=None, fingerprint=None, state="agent-state",
                  agent_id="agent-1"):
    settings = ConsoleSettings.load_or_create(tmp_path / "console")
    settings.port = 0
    settings.bind = "127.0.0.1"
    server = ConsoleServer(tmp_path / "console", settings)
    await server.start()
    connected = asyncio.Event()
    server.on_connect.append(lambda c: connected.set())
    cfg = AgentConfig(server=f"127.0.0.1:{server.port}", fingerprint=fingerprint or server.fingerprint,
                      secret=secret or settings.secret, name="test-agent", agent_id=agent_id,
                      reconnect_min=0.2, reconnect_max=0.5, policy=policy or Policy(consent_for=[]),
                      state_dir=str(tmp_path / state))
    agent = Agent(cfg)
    task = asyncio.ensure_future(agent.run_forever())
    try:
        yield server, agent, connected
    finally:
        agent.stop()
        await asyncio.wait_for(task, 10)
        await server.stop()




def run(coro):
    return asyncio.run(asyncio.wait_for(coro, 90))


def test_auth_and_sysinfo(tmp_path):
    async def main():
        async with harness(tmp_path) as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
            conn = server.agents["agent-1"]
            assert conn.name == "test-agent"
            assert {"processes", "files", "shell", "screen", "sysinfo"} <= set(conn.info["capabilities"])
            info, _ = await conn.request("sys.info")
            assert info["cpu_logical"] >= 1 and info["mem_total"] > 0
            # status events arrive
            for _ in range(50):
                if conn.status:
                    break
                await asyncio.sleep(0.1)
            assert "cpu" in conn.status
            assert (tmp_path / "console" / "audit.log").read_text().count("connected") >= 1
    run(main())


def test_bad_secret_rejected(tmp_path):
    async def main():
        async with harness(tmp_path, secret="wrong") as (server, agent, connected):
            with pytest.raises(asyncio.TimeoutError):
                await asyncio.wait_for(connected.wait(), 2)
            assert not server.agents
    run(main())


def test_wrong_fingerprint_refused(tmp_path):
    async def main():
        async with harness(tmp_path, fingerprint="AA:" * 31 + "AA") as (server, agent, connected):
            with pytest.raises(asyncio.TimeoutError):
                await asyncio.wait_for(connected.wait(), 2)
            assert not server.agents
    run(main())


def test_identity_token(tmp_path):
    async def main():
        async with harness(tmp_path) as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
            for _ in range(50):
                if (tmp_path / "agent-state" / "agent_token").exists():
                    break
                await asyncio.sleep(0.05)
            assert (tmp_path / "agent-state" / "agent_token").exists()
            assert server.known.token("agent-1")
        # same machine reconnects fine
        async with harness(tmp_path) as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
        # an impostor with the right enrollment secret but without the token is rejected
        async with harness(tmp_path, state="impostor") as (server, agent, connected):
            with pytest.raises(asyncio.TimeoutError):
                await asyncio.wait_for(connected.wait(), 2)
        assert "identity-mismatch" in (tmp_path / "console" / "audit.log").read_text()
        # rotating the enrollment secret does not lock out enrolled machines...
        s = ConsoleSettings.load_or_create(tmp_path / "console")
        old_secret = s.secret
        s.secret = "rotated-secret"
        s.save(tmp_path / "console")
        async with harness(tmp_path, secret=old_secret) as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
        # ...but an old enrollment code can no longer enroll a NEW machine
        async with harness(tmp_path, secret=old_secret, state="new-machine", agent_id="agent-2") as (server, agent, connected):
            with pytest.raises(asyncio.TimeoutError):
                await asyncio.wait_for(connected.wait(), 2)
        # while the new code can
        async with harness(tmp_path, state="new-machine-2", agent_id="agent-3") as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
    run(main())


def test_path_traversal_blocked(tmp_path):
    from remotecare.console.transfers import safe_local
    assert safe_local(tmp_path, "a/b.txt") == (tmp_path / "a" / "b.txt").resolve()
    for bad in ("../evil", "a/../../evil", "/etc/passwd", "..\\evil"):
        with pytest.raises(PermissionError):
            safe_local(tmp_path / "dl", bad)


def test_processes(tmp_path):
    async def main():
        async with harness(tmp_path) as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
            conn = server.agents["agent-1"]
            res, _ = await conn.request("proc.list")
            assert any(p["pid"] == os.getpid() for p in res["processes"])
            cmd = f'"{sys.executable}" -c "import time; time.sleep(60)"'
            started, _ = await conn.request("proc.start", {"command": cmd})
            pid = started["pid"]
            await asyncio.sleep(0.5)
            # shell=True may wrap in /bin/sh: find the python child or the pid itself
            target = pid
            kids = psutil.Process(pid).children(recursive=True)
            if kids:
                target = kids[0].pid
            await conn.request("proc.suspend", {"pid": target})
            if sys.platform != "win32":              # Windows reports suspended processes as "running"
                for _ in range(40):                  # the kernel updates the state asynchronously
                    if psutil.Process(target).status() == psutil.STATUS_STOPPED:
                        break
                    await asyncio.sleep(0.05)
                assert psutil.Process(target).status() == psutil.STATUS_STOPPED
            await conn.request("proc.resume", {"pid": target})
            await conn.request("proc.priority", {"pid": target, "level": "below_normal"})
            from remotecare.agent.handlers.processes import PRIORITIES
            assert psutil.Process(target).nice() == PRIORITIES["below_normal"]
            det, _ = await conn.request("proc.details", {"pid": target})
            assert "python" in det["name"].lower()
            res, _ = await conn.request("proc.kill", {"pid": pid, "tree": True})
            assert not res["alive"]
            with pytest.raises(RemoteError):
                await conn.request("proc.kill", {"pid": 999999999})
    run(main())


def test_files(tmp_path):
    async def main():
        async with harness(tmp_path) as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
            conn = server.agents["agent-1"]
            roots, _ = await conn.request("fs.roots")
            assert roots["roots"] and roots["sep"] == os.sep
            remote = tmp_path / "remote"
            await conn.request("fs.mkdir", {"path": str(remote / "sub")})
            big = tmp_path / "big.bin"
            big.write_bytes(os.urandom(3 * 1024 * 1024 + 12345))
            seen = []
            await transfers.upload_file(conn, big, str(remote / "sub" / "big.bin"), lambda d, t: seen.append(d))
            assert (remote / "sub" / "big.bin").read_bytes() == big.read_bytes()
            assert seen[-1] == big.stat().st_size
            back = tmp_path / "back.bin"
            await transfers.download_file(conn, str(remote / "sub" / "big.bin"), back)
            assert back.read_bytes() == big.read_bytes()
            (remote / "empty.txt").write_bytes(b"")
            await transfers.download_file(conn, str(remote / "empty.txt"), tmp_path / "e.txt")
            assert (tmp_path / "e.txt").read_bytes() == b""
            listing, _ = await conn.request("fs.list", {"path": str(remote)})
            assert [e["name"] for e in listing["entries"]] == ["sub", "empty.txt"]
            assert listing["entries"][0]["dir"]
            # folder round trip
            await transfers.download_tree(conn, str(remote), tmp_path / "tree", os.sep)
            assert (tmp_path / "tree" / "sub" / "big.bin").stat().st_size == big.stat().st_size
            await transfers.upload_tree(conn, tmp_path / "tree", str(tmp_path / "remote2"), os.sep)
            assert (tmp_path / "remote2" / "sub" / "big.bin").read_bytes() == big.read_bytes()
            await conn.request("fs.rename", {"src": str(remote / "empty.txt"), "dst": str(remote / "renamed.txt")})
            assert (remote / "renamed.txt").exists()
            await conn.request("fs.delete", {"path": str(remote), "recursive": True})
            assert not remote.exists()
            with pytest.raises(RemoteError):
                await conn.request("fs.list", {"path": str(remote)})
    run(main())


def test_shell(tmp_path):
    async def main():
        async with harness(tmp_path) as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
            conn = server.agents["agent-1"]
            out = []
            got = asyncio.Event()

            def on_evt(c, ev, data, payload):
                if ev == "shell.output":
                    out.append(payload.decode())
                    if "HELLO_42" in "".join(out):
                        got.set()
            server.on_event.append(on_evt)
            res, _ = await conn.request("shell.open", {"cols": 80, "rows": 24})
            # The typed command is echoed back, so use a command whose OUTPUT differs from its text
            cmd = b"echo HELLO_%COMPUTERNAME:~0,0%42\n" if sys.platform == "win32" else b"echo HELLO_$((40+2))\n"
            await conn.notify("shell.input", {"session": res["session"]}, cmd)
            await asyncio.wait_for(got.wait(), 10)
            await conn.request("shell.close", {"session": res["session"]})
    run(main())


def test_policy_and_consent(tmp_path):
    async def main():
        pol = Policy(allow_shell=False, consent_for=["files"])
        os.environ["REMOTECARE_CONSENT"] = "deny"
        import remotecare.agent.consent as consent
        consent._FORCED = "deny"
        try:
            async with harness(tmp_path, policy=pol) as (server, agent, connected):
                await asyncio.wait_for(connected.wait(), 10)
                conn = server.agents["agent-1"]
                with pytest.raises(RemoteError, match="disabled"):
                    await conn.request("shell.open")
                with pytest.raises(RemoteError, match="denied"):
                    await conn.request("fs.roots")
                consent._FORCED = "allow"
                await conn.request("fs.roots")
                consent._FORCED = "deny"
                await conn.request("fs.roots")   # granted once per connection
        finally:
            consent._FORCED = ""
            os.environ.pop("REMOTECARE_CONSENT", None)
    run(main())


@pytest.mark.skipif(not os.environ.get("DISPLAY") and sys.platform.startswith("linux"), reason="no display")
def test_screen_stream_and_control(tmp_path):
    from PIL import Image

    async def main():
        async with harness(tmp_path) as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
            conn = server.agents["agent-1"]
            mons, _ = await conn.request("screen.monitors")
            mon = mons["monitors"][1]
            W, H = mon["width"], mon["height"]
            assert W > 0 and H > 0
            frames = []
            first = asyncio.Event()

            def on_evt(c, ev, data, payload):
                if ev == "screen.frame" and data.get("rects"):
                    frames.append((data, payload))
                    first.set()
                    asyncio.ensure_future(c.notify("screen.ack", {"session": data["session"], "seq": data["seq"]}))
            server.on_event.append(on_evt)

            # view-only session refuses input
            res, _ = await conn.request("screen.start", {"monitor": 1, "fps": 20, "quality": 60, "control": False})
            sid = res["session"]
            await asyncio.wait_for(first.wait(), 10)
            data, payload = frames[0]
            assert data["key"] and data["w"] == W and data["h"] == H
            x, y, w, h, n = data["rects"][0]
            img = Image.open(io.BytesIO(payload[:n]))
            assert img.size == (W, H)
            # Idle screen -> (almost) no more image data: only small dirty rectangles such as a
            # blinking cursor or a clock may be sent on a real desktop, never full frames.
            await asyncio.sleep(1.0)
            count = len(frames)
            await asyncio.sleep(1.0)
            idle_bytes = sum(len(p) for _, p in frames[count:])
            assert idle_bytes < len(payload) / 2, "unchanged screen must not resend the full frame"

            # switch to control and move the mouse
            await conn.request("screen.set_control", {"session": sid, "control": True})
            await conn.notify("input.mouse", {"session": sid, "action": "move", "x": 0.5, "y": 0.25})
            await asyncio.sleep(0.5)
            from pynput.mouse import Controller
            pos = Controller().position
            ex, ey = mon["left"] + int(0.5 * (W - 1)), mon["top"] + int(0.25 * (H - 1))
            assert abs(pos[0] - ex) <= 2 and abs(pos[1] - ey) <= 2, pos
            await conn.notify("screen.config", {"session": sid, "scale": 0.5})
            for _ in range(50):
                if frames[-1][0].get("w") == W // 2:
                    break
                await asyncio.sleep(0.1)
            assert frames[-1][0]["w"] == W // 2
            await conn.request("screen.stop", {"session": sid})
            assert not agent.session.resources
    run(main())


def test_dirty_rects():
    from PIL import Image, ImageChops, ImageDraw
    from remotecare.agent.handlers.screen import ScreenSession
    a = Image.new("RGB", (400, 300), "white")
    b = a.copy()
    d = ImageDraw.Draw(b)
    d.rectangle((10, 10, 20, 20), fill="black")       # top-left change
    d.rectangle((300, 250, 310, 260), fill="black")   # bottom-right change
    rects = ScreenSession._dirty_rects(ImageChops.difference(a, b), 400, 300)
    assert len(rects) == 2
    assert rects[0][0] <= 10 and rects[0][2] >= 21 and rects[0][2] <= 32
    assert rects[1][0] <= 300 and rects[1][1] <= 250


def test_heartbeat_and_idle_timeout(tmp_path, monkeypatch):

    from remotecare.common import security
    from remotecare.common.protocol import FrameWriter, read_frame
    import remotecare.console.server as srvmod
    monkeypatch.setattr(srvmod, "PING_INTERVAL", 0.2)
    monkeypatch.setattr(srvmod, "IDLE_TIMEOUT", 1.0)

    async def main():
        async with harness(tmp_path) as (server, agent, connected):
            await asyncio.wait_for(connected.wait(), 10)
            await asyncio.sleep(2.0)          # healthy agent answers pings -> stays connected
            assert "agent-1" in server.agents
            # a silent (half-open) client is dropped after IDLE_TIMEOUT
            ctx = security.client_ssl_context()
            r, w = await asyncio.open_connection("127.0.0.1", server.port, ssl=ctx)
            fw = FrameWriter(w)
            ch, _ = await read_frame(r)
            await fw.send({"t": "hello", "agent_id": "silent",
                           "hmac": security.auth_hmac(server.settings.secret, ch["nonce"], "silent"), "info": {}})
            await read_frame(r)
            assert "silent" in server.agents
            await asyncio.sleep(2.0)          # never answers pings
            assert "silent" not in server.agents
            assert "agent-1" in server.agents
            w.close()
    run(main())
