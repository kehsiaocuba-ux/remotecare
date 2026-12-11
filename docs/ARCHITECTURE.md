# Architecture

## Components

~~~
remotecare/
+-- common/
|   +-- protocol.py      frame encode/decode, FrameWriter (serialises concurrent writers)
|   +-- security.py      self-signed cert generation, fingerprint pinning, HMAC
|   +-- enroll.py        RC1-... enrollment codes
+-- agent/
|   +-- __main__.py      CLI, config loading, Windows DPI awareness
|   +-- config.py        AgentConfig + Policy (JSON), identity files
|   +-- consent.py       native consent dialogs / notifications (no GUI toolkit needed)
|   +-- core.py          Agent (reconnect loop, handshake, dispatcher), Session (per connection)
|   +-- handlers/        system, processes, files, shell, screen (+ input, clipboard)
+-- console/
    +-- settings.py      ConsoleSettings, KnownAgents (persisted list + identity tokens)
    +-- server.py        ConsoleServer + AgentConnection (asyncio, **no Qt**, reusable/testable)
    +-- transfers.py     pipelined chunked upload/download, folder transfers, path-safety
    +-- bridge.py        runs the asyncio loop in a thread, re-emits events as Qt signals
    +-- ui/              MainWindow, AgentWindow (tabs), RemoteDesktopWindow, dialogs
~~~

### Concurrency model

* **Agent**: one asyncio loop. Every request runs as its own task, so a long file read never blocks
  input events. Blocking work (psutil, disk I/O) runs in `asyncio.to_thread`. Screen capture and input
  injection each have a **dedicated single thread** per screen session (mss and X11 handles are
  thread-affine, and input events must stay in order).
* **Console**: the network runs on an asyncio loop in a background thread. `Bridge.call()` schedules
  coroutines on it and delivers results back to the Qt thread through a queued signal, so the GUI never
  blocks on the network.

### Remote desktop pipeline

~~~
agent:  mss.grab -> bytes equal to last? -yes-> (only cursor update, or nothing)
                         |no
                         v
               PIL frombytes -> optional resize -> ImageChops.difference
                         -> per-64px-band getbbox -> merge adjacent bands -> 8px align
                         -> JPEG each rect -> evt screen.frame (rects + concatenated JPEGs)
console: QImage.fromData(rect) painted at (x,y) into a persistent framebuffer -> scaled paint
         -> ntf screen.ack (flow control: <= 2 frames in flight)
input:   Qt mouse/key -> normalised coords / protocol key names -> ntf input.* -> pynput
~~~

Coordinates are normalised (0..1) relative to the captured monitor, so console scaling, agent
down-scaling, HiDPI and multi-monitor offsets never need to be handled by the other side.

## Adding a feature (example: "services")

1. **Agent**: create `agent/handlers/services.py` with a `register(agent)` that declares
   `@agent.method("svc.list", capability="services")` and so on. Call `await session.require(...)`
   for policy/consent checks. Add it to `handlers/__init__.py`.
2. **Protocol**: document the methods in `docs/PROTOCOL.md`.
3. **Console**: add a tab in `console/ui/` that calls `win.bridge.request(win.conn, "svc.list", ...)`
   and enable it in `AgentWindow._apply_capabilities` when `"services"` is in the agent's capabilities.
4. **Tests**: add an end-to-end test in `tests/test_e2e.py` using the `harness()` helper.
5. Mobile agents simply don't advertise the capability, so the console disables the tab for them.

## Design decisions

* **Reverse connection** instead of listening agents: it works through NAT and firewalls, and nothing is
  exposed on client machines.
* **Single TLS connection, multiplexed by request id**: one port, one firewall rule, and fewer things to break.
* **JSON header + binary payload**: easy to debug and to implement in any language (Kotlin and Swift
  needed about 80 lines each), with no base64 overhead for bulk data.
* **Pinned self-signed certificate** instead of a PKI: zero setup, and stronger than CA validation for a
  single-tenant tool.
* **Policy on the agent**: the machine owner, not the console, has the final word.
* **Python for desktop agent + console**: one codebase for three OSes, with mature native bindings
  (mss, pynput, psutil, Qt). PyInstaller produces single-file agents of about 22 MB.
