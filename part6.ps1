# ===== PART 6 of 6: documentation =====
# RemoteCare - run from the remotecare folder (PowerShell 5.1 or 7+)
$ErrorActionPreference = "Stop"
function W([string]$Path, [string]$Text) {
    $full = Join-Path (Get-Location) $Path
    $dir = Split-Path $full -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    if ($Text.Length -gt 0) { $Text = $Text.Replace("`r`n", "`n") + "`n" }
    [System.IO.File]::WriteAllText($full, $Text, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "created $Path"
}

W 'README.md' @'
# RemoteCare

One tool instead of VNC + telnet + SSH + RDP: a **GUI administration console** (Windows, macOS, Linux)
and lightweight **agents** (Windows, macOS, Linux, Android, iOS) that give you, over a single
encrypted connection:

| Feature | What you get |
|---|---|
| **Remote desktop** | View-only or full control, multi-monitor, quality/FPS/resolution controls, dirty-region streaming, special keys (Ctrl+Alt+Del, Win, Alt+Tab...), clipboard send/get/"type", screenshots, full screen |
| **Process manager** | Live list (CPU, memory, user, command line), end / kill / kill tree, suspend / resume, priority, details (open files, network connections, environment), run new process |
| **File manager** | Browse drives, upload / download files **and folders** (drag & drop), rename, delete, new folder, SHA-256, pipelined transfers with progress and cancel |
| **Remote terminal** | Interactive shell (bash/zsh with PTY on Unix, cmd on Windows), history, Ctrl+C |
| **Inventory** | OS, CPU, RAM, disks, network interfaces, logged-in users, battery, uptime, live CPU/RAM in the computer list |
| **Administration** | Groups, search, online/offline tracking, per-machine policy, user consent prompts, audit log |

## Why it works where VNC/RDP/SSH fail

**Agents connect *out* to the console** (reverse connection). The client computers need **no open
ports, no port forwarding and no firewall changes**, and it works behind NAT, hotel Wi-Fi or a
customer's router. Only the console's port (default `47900/tcp`) must be reachable, for example on your
LAN, through a VPN, or through one port-forward on *your* router. Everything runs over **one TLS connection**.

~~~
   +-------------- Your admin PC --------------+
   |  RemoteCare Console (Qt GUI)               |
   |  listens on :47900 (TLS, pinned cert)      |<---------+
   +--------------------------------------------+          | outbound TLS
        ^                 ^                 ^              | (agent dials in,
        |                 |                 |              |  auto-reconnects)
  +-----+-----+     +-----+-----+     +-----+-----+  +-----+------+
  | Windows   |     | macOS     |     | Linux     |  | Android /  |
  | agent     |     | agent     |     | agent     |  | iOS agent  |
  +-----------+     +-----------+     +-----------+  +------------+
~~~

## Platform support (honest matrix)

| | Windows | macOS | Linux (X11) | Linux (Wayland) | Android | iOS / iPadOS |
|---|:-:|:-:|:-:|:-:|:-:|:-:|
| Console (GUI) | yes | yes | yes | yes | - | - |
| Agent: system info | yes | yes | yes | yes | yes | yes (basic) |
| Agent: processes | yes | yes | yes | yes | no(1) | no(1) |
| Agent: files | yes | yes | yes | yes | yes (shared storage) | partial: app folder only(1) |
| Agent: shell | yes | yes | yes | yes | partial: app sandbox | no(1) |
| Agent: view screen | yes | yes(2) | yes | no(3) | yes (user approves) | yes (user starts broadcast) |
| Agent: control screen | yes(4) | yes(2) | yes | no(3) | yes (Accessibility) | no(1) |

1. Forbidden by the mobile OS for third-party apps. No product can do this on a non-rooted phone;
   use MDM for fleet management.
2. Requires the *Screen Recording* and *Accessibility* permissions (one time).
3. Wayland blocks global capture/injection. Use an "Xorg" session (the agent warns the admin).
4. UAC "secure desktop" prompts and the lock screen cannot be controlled by a user-session agent.

## Quick start (from source)

Works the same on Windows (PowerShell), macOS and Linux. Python 3.9+ is required.

~~~bash
# Console (admin machine)
python -m pip install -r requirements-console.txt -r requirements-agent.txt
python -m remotecare.console          # first run creates certificate + secret
~~~

* **Manage this same computer:** click **Add computer -> Add THIS computer now**. An agent starts in the
  background (stopped when you close the console) and the computer appears in the list.
* **Manage another computer:** click **Add computer**, choose the console address the other computer can
  reach (your LAN IP, VPN IP or public address), click **Copy**, then on the other computer:

~~~bash
python -m pip install -r requirements-agent.txt
python -m remotecare.agent --enroll RC1-xxxxxxxx --save agent.json
#   next runs:  python -m remotecare.agent --config agent.json
~~~

A computer appears in the console list as soon as its agent connects.

Double-click a computer to open its window (Overview / Processes / Files / Terminal), or use
**View screen** / **Control** in the toolbar.

### Binaries & auto-start

~~~bash
pip install pyinstaller
python packaging/build.py agent     # -> dist/remotecare-agent[.exe]  (~22 MB single file)
python packaging/build.py console   # -> dist/RemoteCare Console/
~~~

Installers that enroll the agent and start it at every logon are in `packaging/windows`,
`packaging/macos` and `packaging/linux`. See [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md).

### Mobile

* **Android**: `mobile/android` (Kotlin, no third-party dependencies, open in Android Studio and
  *Build -> Build APK(s)*).
* **iOS**: `mobile/ios` (Swift package + app + ReplayKit broadcast extension, generate the project with XcodeGen).

See [docs/MOBILE.md](docs/MOBILE.md).

## Security in one paragraph

TLS 1.2+ with the console certificate **pinned** by fingerprint in every agent, so a man-in-the-middle
is impossible even with a "valid" CA certificate. Agents prove knowledge of the enrollment secret
with an HMAC challenge, and on first contact each machine receives a **personal identity token**,
which prevents impersonation even if the enrollment secret leaks. **Policy is enforced on the agent**
(which features are allowed, and which need the local user's *Allow* click). The user is notified of
sessions and every administrative action is written to the console's **audit log**. Details are in
[docs/SECURITY.md](docs/SECURITY.md).

> Use RemoteCare only on computers you own or are authorised to administer. The agent is
> intentionally visible: it has a notification, consent prompts and a readable config, and it is not designed to hide.

## Project layout

~~~
remotecare/common/    protocol framing, TLS/pinning/HMAC, enrollment codes
remotecare/agent/     desktop agent (asyncio): core + handlers/{system,processes,files,shell,screen}
remotecare/console/   server.py (asyncio, no GUI) + bridge.py (thread <-> Qt) + ui/ (PySide6)
mobile/android/       Android agent (Kotlin): MediaProjection + AccessibilityService
mobile/ios/           iOS agent (Swift): Network.framework + ReplayKit broadcast extension
packaging/            PyInstaller build script, Windows/macOS/Linux auto-start installers
tests/                end-to-end tests (real console <-> real agent over TLS) + GUI smoke test
docs/                 ARCHITECTURE, PROTOCOL, SECURITY, DEPLOYMENT, MOBILE
~~~

## Tests

~~~bash
pip install pytest
python -m pytest tests                                  # 12 end-to-end tests (needs a display or Xvfb for screen tests)
QT_QPA_PLATFORM=offscreen python tests/gui_smoke.py /tmp/shots   # drives the real GUI against a real agent
~~~

The end-to-end tests cover the TLS/pinning/HMAC handshake, identity tokens, impostor and wrong-certificate
rejection, processes (start/suspend/resume/priority/kill), multi-MB file and folder transfers,
path-traversal protection, the shell, policy and consent, screen streaming (idle screens send
nothing), mouse injection, and the heartbeat/half-open detection.

## Roadmap (suggested next steps)

* **Relay / rendezvous server** for when the console itself is behind NAT (agents and console both dial out).
* Windows **service + session helper**, so the agent can handle the login screen/UAC and run before logon.
* Multiple operators with accounts/roles (the console is single-operator today).
* Wayland support via xdg-desktop-portal + PipeWire.
* Hardware video encoding (H.264) for high-FPS sessions over slow links.
* Android: installed-apps list/launch, rotation handling. iOS: MDM integration.
'@

W 'docs\ARCHITECTURE.md' @'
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
'@

W 'docs\PROTOCOL.md' @'
# RemoteCare wire protocol (v1)

Every agent, whether Python, Kotlin or Swift, speaks this protocol, so a new platform only needs
to implement it.

## Transport

* TCP, **agent connects to the console** (default port 47900).
* TLS >= 1.2. The console uses a self-signed certificate. The agent **pins** it: after the TLS
  handshake it computes `SHA-256(DER certificate)` formatted as `AB:CD:...` (uppercase) and compares
  it with the fingerprint from its configuration. On mismatch it disconnects.

## Framing

~~~
+----------------+-----------------+------------------------+-----------------+
| u32 header_len | u32 payload_len | header (UTF-8 JSON obj) | payload (bytes) |
+----------------+-----------------+------------------------+-----------------+
~~~

Big-endian integers. `header_len` is 1 to 4 MiB and `payload_len` is 0 to 64 MiB. The header always has
a `"t"` field. Binary data (file chunks, JPEG frames, shell output) travels in the payload, never
base64.

| `t` | direction | fields |
|---|---|---|
| `challenge` | console -> agent | `nonce` (hex), `server_version`, `protocol` |
| `hello` | agent -> console | `agent_id`, `hmac`, `token_proof`?, `info` |
| `welcome` | console -> agent | `token`? (issued on first enrollment) |
| `error` | console -> agent | `reason` (then the console closes) |
| `req` | console -> agent | `id`, `method`, `params` (+ payload) |
| `res` | agent -> console | `id`, `ok`, `result` or `error` [+ `code`: `"denied"`] (+ payload) |
| `ntf` | console -> agent | `method`, `params` (no reply) |
| `evt` | agent -> console | `event`, `data` (+ payload) |
| `ping` / `pong` | both | heartbeat |

## Handshake

~~~
console: challenge {nonce}
agent:   hello {agent_id, hmac = HMAC_SHA256(enrollment_secret, nonce + agent_id),
                token_proof = HMAC_SHA256(identity_token, nonce + agent_id)   (if it has a token),
                info}
console: welcome {token?}   |   error {reason}
~~~

* New `agent_id`: `hmac` must be valid for the current enrollment secret. The console then issues a
  random identity `token`, and the agent stores it.
* Known `agent_id`: `token_proof` is **required** and is what authenticates the machine (`hmac` is
  ignored). A leaked enrollment secret cannot impersonate enrolled machines, and rotating the secret
  does not lock them out.

`info` = `{name, group, hostname, os, os_version, arch, user, agent_version, agent_platform,
protocol, capabilities[], policy{processes, files, shell, view, control, consent_for[]}}`.
The console enables UI features according to `capabilities` and `policy`.

## Heartbeat

The console sends `ping` every 20 s and the agent answers `pong`. Either side drops the connection after
60 s of silence, which detects half-open connections after NAT or Wi-Fi drops. The agent also sends an `evt status`
`{cpu, mem, uptime, users}` every 5 s.

## Methods (`req`)

Every request may carry `params.operator` (the admin's name, shown in consent dialogs).

| method | params | result / payload |
|---|---|---|
| `sys.info` | - | inventory dict (hostname, platform, cpu_*, mem_*, disks[], network[], users[], battery...) |
| `agent.ping` | - | `{time}` |
| `proc.list` | - | `{processes:[{pid,ppid,name,user,cpu,rss,mem,status,started,exe,cmdline,threads,nice}], cpu_count, self_pid}` |
| `proc.details` | `pid` | details incl. `open_files`, `connections`, `environ`, `children` |
| `proc.kill` | `pid, force, tree` | `{killed[], alive[]}` |
| `proc.suspend` / `proc.resume` | `pid` | `{}` |
| `proc.priority` | `pid, level` (idle, below_normal, normal, above_normal, high, realtime) | `{}` |
| `proc.start` | `command, cwd?, hidden?` | `{pid}` |
| `fs.roots` | - | `{roots:[{path,label}], home, sep}` |
| `fs.list` | `path` | `{path, parent, entries:[{name,dir,size,mtime,mode,link,hidden}]}` |
| `fs.stat` | `path` | entry |
| `fs.read` | `path, offset, length` (<= 4 MiB) | `{size, offset, eof}` + **payload = bytes** |
| `fs.write` | `path, offset, truncate?, mtime?` + **payload** | `{written}` |
| `fs.mkdir` / `fs.delete` (`recursive`) / `fs.rename` (`src, dst`) | | `{}` |
| `fs.walk` | `path` | `{path, files:[{rel,size}], dirs[]}` (folder transfers; the console rejects `..` paths) |
| `fs.hash` | `path` | `{sha256}` |
| `shell.open` | `cols, rows, shell?` | `{session, pid, encoding}` |
| `shell.close` | `session` | `{}` |
| `screen.monitors` | - | `{monitors:[{index,left,top,width,height,label}], warning}` (index 0 = all) |
| `screen.start` | `monitor, fps, quality, scale, control` | `{session, control, warning}` |
| `screen.set_control` | `session, control` | `{control}` |
| `screen.stop` | `session` | `{}` |
| `clipboard.get` / `clipboard.set` | `session` / `session, text` | `{text}` / `{}` |

## Notifications (`ntf`, console -> agent)

| method | params |
|---|---|
| `shell.input` | `session` + payload (UTF-8 bytes) |
| `shell.interrupt`, `shell.resize` | `session` (+ `cols, rows`) |
| `screen.ack` | `session, seq` (flow control, see below) |
| `screen.config` | `session` + any of `fps, quality, scale, monitor` |
| `screen.refresh` | `session` (forces a key frame) |
| `input.mouse` | `session, action` (move, down, up, click, scroll), `x, y` normalised 0..1, `button`, `dx, dy` |
| `input.key` | `session, key, down`. The key is a single character or a pynput name (`enter`, `ctrl`, `f5`, `page_up`...) |
| `input.text` | `session, text` (typed literally; independent of the keyboard layout) |
| `input.combo` | `session, keys[]` (pressed in order, released in reverse) |
| `input.action` | `session, action` (mobile: `back`, `home`, `recents`, `notifications`, `quick_settings`, `power_dialog`, `lock_screen`, `screenshot`) |

Input is only accepted in sessions started with (or switched to) `control=true`.

## Events (`evt`, agent -> console)

| event | data / payload |
|---|---|
| `status` | `{cpu?, mem, uptime, users[]}` |
| `shell.output` | `{session}` + payload (UTF-8 text) |
| `shell.exit` | `{session, code}` |
| `screen.frame` | `{session, seq, w, h, key, cursor:[x,y]|null, rects:[[x,y,w,h,len],...]}` + payload = concatenated JPEGs |
| `screen.stopped` | `{session, reason}` |

### Screen streaming and flow control

* `w, h` is the full framebuffer size. Each rect is a JPEG placed at `x, y`. A `key` frame covers
  the whole screen.
* The desktop agent only sends **changed** regions (horizontal bands diffed against the previous
  frame, 8-px aligned), and sends nothing at all when the screen is unchanged. A frame with no `rects`
  only updates the cursor.
* The console sends `screen.ack {seq}` for every frame with a payload. The agent keeps at most
  **2 frames in flight**, so a slow link lowers the frame rate instead of building up latency. If
  acks stop for 3 s the agent resynchronises with a key frame.
'@

W 'docs\SECURITY.md' @'
# Security model

A remote administration tool is, by definition, a very powerful thing to have on a network.
RemoteCare is designed so that **only your console** can control your agents, **every agent
decides what it allows**, and **users can see** what is happening.

## Trust chain

| Threat | Mitigation |
|---|---|
| Eavesdropping | TLS >= 1.2 for everything (screen, files, keystrokes, shell). |
| Man-in-the-middle / fake console | Agents **pin** the SHA-256 fingerprint of the console certificate (from the enrollment code). No CA is trusted, so a rogue certificate is rejected even if it is "valid". Verified in the tests and on Android/JVM. |
| Random devices connecting to the console | A **new** machine must answer an HMAC-SHA256 challenge with the **enrollment secret**. A fresh nonce on every connection prevents replay. |
| Leaked enrollment secret -> impersonating an existing machine | On first contact each machine gets a **personal identity token**. From then on it authenticates with that token, and the secret is no longer enough. An impostor with the right secret but without the token is rejected and logged (`identity-mismatch`). |
| Malicious/compromised agent attacking the admin PC | The console treats agent data as untrusted: folder downloads **reject paths escaping the target folder** (`../`, absolute paths), all agent strings are HTML-escaped in the UI, and frame sizes are bounded. |
| Misconfigured or compromised console | **Policy is enforced on the agent** (`allow_processes/files/shell/view/control`). The console cannot exceed it. |
| Silent surveillance | `consent_for` features need the local user's explicit **Allow** (native dialog with a timeout that defaults to deny). Users get a notification when a view/control/shell session starts. Android and iOS add their own mandatory system prompts and indicators. |
| Accountability | The console keeps an **audit log** (`audit.log`) of connections, screen sessions, control switches, shell sessions, process kills/starts, file writes/reads/deletes/renames, with operator and machine. |
| Half-open/stale connections | 20 s heartbeat, 60 s idle timeout on both sides, TCP keepalive. |

## Files that matter

| Where | File | Protect it because... |
|---|---|---|
| Console data dir | `console-key.pem` | It *is* the console's identity. Anyone with it can impersonate your console to agents. |
| Console data dir | `console.json` (secret) | It allows enrolling new machines. |
| Console data dir | `agents.json` (identity tokens) | It allows impersonating enrolled machines to *this* console. |
| Agent state dir | `agent.json`, `agent_token` | It allows impersonating this machine to the console. |

Files are created with mode `0600` on Unix. On Windows they live in the user's profile (`%APPDATA%`, `%LOCALAPPDATA%`).

Console data dir: Windows `%APPDATA%\RemoteCare\console`, macOS `~/Library/Application Support/RemoteCare/console`,
Linux `~/.config/remotecare-console`.

## Recommendations

1. **Don't expose the console port to the whole internet if you can avoid it.** Prefer a VPN
   (WireGuard/Tailscale/ZeroTier) or restrict the port-forward to known source IPs. Because the
   protocol is pinned and authenticated, exposing it is *possible*, but a smaller surface is always better.
2. **Rotate the enrollment secret** (Settings -> Regenerate) when a technician leaves or a code leaks.
   This only invalidates old enrollment codes. Already enrolled machines keep working, because they
   authenticate with their personal identity token. To revoke a single machine, remove it from the
   console list (its token is deleted).
3. Use **consent** (`view`, `control`) for end-user machines and **unattended** (no consent) only for
   servers and machines you own.
4. Run the agent as a normal user unless you need to manage elevated processes/system files. On
   Windows the installer uses "Run with highest privileges" for administrators.
5. Keep the audit log. Ship it to your SIEM if you have one (it is plain text, one line per action).
6. Sign your binaries (Authenticode on Windows, Developer ID + notarization on macOS, your own key
   on Android) so users and antivirus software can trust them.

## Ethics and legality

Only install the agent on devices you own or are explicitly authorised to administer. The agent is
deliberately **not stealthy**: it has a visible notification (Android/iOS), a readable config,
consent prompts, user notifications and a normal process name. Please keep it that way.
'@

W 'docs\DEPLOYMENT.md' @'
# Deployment guide

## 1. Make the console reachable

Agents dial **out** to `console-address:47900/tcp`. Pick one:

| Situation | What to do |
|---|---|
| Same LAN / office | Nothing. Use the console PC's LAN IP in "Add computer". Allow inbound 47900 in the console PC's firewall. |
| Remote clients, you have a VPN | Use the console's VPN address (WireGuard, Tailscale, ZeroTier, OpenVPN...). **Recommended.** |
| Remote clients, no VPN | Forward TCP 47900 on *your* router to the console PC, and use your public IP or a DNS name (set it in Settings -> *Public address*). Restrict by source IP if your router allows. |
| Console on a laptop that moves | Use a dynamic DNS name, or a VPN like Tailscale (stable 100.x address). |

Only the console needs an open port. **Clients never need port forwarding.**

Console firewall rules:
* Windows: `netsh advfirewall firewall add rule name="RemoteCare" dir=in action=allow protocol=TCP localport=47900`
* macOS: allow "RemoteCare Console" when prompted.
* Linux: `sudo ufw allow 47900/tcp`.

## 2. Install the console

From source: `pip install -r requirements-console.txt && python -m remotecare.console`.
Binary: `python packaging/build.py console` on each OS (PyInstaller builds for the OS it runs on).

First start creates the certificate, the enrollment secret and the settings in the data dir (see SECURITY.md).
**Back up the data dir.** If you lose `console-key.pem`, every agent must be re-enrolled.

## 3. Enroll computers

Console -> **Add computer**: choose the address agents should use, an optional group, and which
actions need the user's consent. Then copy the **enrollment code** (`RC1-...`). It contains the address,
the certificate fingerprint and the enrollment secret, so treat it like a password.

### Windows

~~~powershell
# build once (on a Windows machine):  python packaging\build.py agent
# copy remotecare-agent.exe, remotecare-agentw.exe and packaging\windows\install-agent-windows.ps1 to the PC, then:
powershell -ExecutionPolicy Bypass -File install-agent-windows.ps1 -Enroll "RC1-..."
# remove:   ... -Uninstall        all users of the PC (run as admin):  ... -AllUsers
~~~

The installer creates a Scheduled Task **at logon** with *highest privileges*. The agent must run inside
the user's desktop session to see and control the screen (a Windows *service* runs in session 0 and
cannot). With an administrator account it can also manage elevated processes and system files.

Limitations: UAC prompts appear on the *secure desktop* and the sign-in screen belongs to another
session, so neither can be seen or controlled. Have the user accept UAC, or use the terminal or processes tabs.

### macOS

~~~bash
./install-agent-macos.sh RC1-...           # installs a LaunchAgent (~/Library/LaunchAgents)
~~~

Then, once, in **System Settings -> Privacy & Security**, enable `remotecare-agent` under:
* **Screen Recording** (otherwise you only see the wallpaper),
* **Accessibility** (mouse and keyboard control),
* **Full Disk Access** (optional, to browse protected folders).

For a fleet, push a PPPC profile with your MDM. Screen Recording can only be *allowed* by the
user, but Accessibility can be pre-approved for signed binaries.

### Linux

~~~bash
./install-agent-linux.sh RC1-...           # desktop users: XDG autostart in the graphical session
sudo ./install-agent-linux.sh --headless RC1-...   # servers: systemd service (processes/files/shell, no screen)
~~~

* Screen sharing needs **X11**. On Wayland sessions (default on recent Ubuntu/Fedora), log in with
  "Ubuntu on Xorg" / "GNOME on Xorg". The console shows a warning otherwise.
* Optional packages: `xclip` (clipboard), `zenity` (consent dialogs), `notify-send` (notifications).

### Agent options

~~~
remotecare-agent --enroll CODE [--save FILE]        first run
remotecare-agent --config agent.json                normal run (auto-loads the per-user config if present)
  --name NAME  --group GROUP                        display name / group in the console
  --consent view,control,shell,files,processes|none
  --log FILE  -v
~~~

`agent.json` -> `policy` lets the machine owner restrict features:

~~~json
"policy": {
  "allow_processes": true, "allow_files": true, "allow_shell": false,
  "allow_view": true, "allow_control": true,
  "consent_for": ["view", "control"], "consent_timeout": 30,
  "consent_fallback": "deny", "notify_user": true
}
~~~

## 4. Code signing (strongly recommended)

Unsigned remote-control binaries get flagged by SmartScreen, Gatekeeper and antivirus software.
* Windows: sign both exe files with an Authenticode certificate (`signtool sign /fd SHA256 /tr ... /td SHA256`).
* macOS: sign with a Developer ID and notarize (`codesign --options runtime ...`, `xcrun notarytool submit ...`).
* Android: sign the release APK with your own key (Android Studio -> Generate Signed Bundle/APK).

## 5. Operating tips

* **Quality/FPS/Resolution**: over slow links use *Low*, 5-10 FPS and 50%. Idle screens cost
  almost nothing because unchanged frames are never sent.
* **Typing passwords** on a login prompt: *Clipboard -> Type my clipboard text*.
* **Ctrl+Alt+Del, Win key, Alt+Tab**: use *Send keys* (your own OS would otherwise intercept them).
* macOS admins: Cmd is sent as Ctrl, so Cmd+C/Cmd+V copy/paste on Windows/Linux targets.
* Audit log: Console -> **Audit log**, or `audit.log` in the data dir.
'@

W 'docs\MOBILE.md' @'
# Mobile agents

Both mobile agents speak the same protocol as the desktop agent (see PROTOCOL.md), so they appear in
the same console list and use the same windows. What they can do is bounded by what Android and iOS
allow *any* third-party app to do. TeamViewer, AnyDesk and others have exactly the same limits.

## Android (`mobile/android`)

| Feature | How | User action needed |
|---|---|---|
| Device info, storage, battery, network | framework APIs | - |
| Files | shared storage (`/storage/emulated/0`) | "Allow access to all files" (Android 11+) |
| Shell | `/system/bin/sh` inside the app sandbox (`getprop`, `df`, `ping`, `ls`...) | - |
| **View screen** | MediaProjection -> VirtualDisplay -> JPEG | Approve Android's "start recording/casting" dialog for each sharing session |
| **Control** | AccessibilityService: click = tap, drag = swipe, hold = long-press, wheel = scroll, right-click = Back, typing = text into the focused field, plus an *Android* menu with Back/Home/Recents/Notifications/Quick settings/Power/Lock/Screenshot | Enable "RemoteCare remote control" in Settings -> Accessibility (once) |
| Processes | Not possible: Android 7+ hides other apps' processes | - |

Flow: the user pastes the enrollment code in the app and taps **Connect**. A persistent
notification shows the agent is running. When you click **View/Control** in the console, the phone
shows "Support wants to see your screen". The user taps it and approves, and the stream starts.
(If they already tapped *Share my screen now*, it starts immediately.) The user can stop sharing from the
notification at any time. The agent restarts after reboot if it was connected.

### Build

* Android Studio (current version): *File -> Open* `mobile/android`, wait for the Gradle sync, then
  *Build -> Build App Bundle(s) / APK(s) -> Build APK(s)*. The APK is written to
  `app/build/outputs/apk/debug/app-debug.apk`. Android Studio bundles the JDK and downloads SDK 34.
  There are no third-party dependencies (Android Gradle Plugin 8.5, Kotlin 2.0, Gradle 8.7).
* If Android Studio complains about the Gradle wrapper: *Settings -> Build, Execution, Deployment ->
  Build Tools -> Gradle*, set the distribution to "Wrapper" (it reads `gradle/wrapper/gradle-wrapper.properties`).
* Command line (after `gradle wrapper` has created `gradlew`): `./gradlew assembleDebug`.
* Minimum Android 8.0 (API 26), target Android 14 (API 34). For production, sign a release build with
  your own key.
* The phone must reach the console: use the console PC's LAN IP (not 127.0.0.1) in "Add computer" and
  allow TCP 47900 in the PC's firewall.

### Notes

* **Google Play policy** restricts the Accessibility API for apps that are not accessibility tools.
  Distribute the agent privately: MDM / Managed Google Play private app, or sideloading. Without the
  accessibility service, view-only support still works.
* Android 14 requires a fresh user approval for each screen-capture session. This cannot be
  bypassed, by design.
* Foreground service types: `specialUse` (connection) + `mediaProjection` (while sharing).

## iOS / iPadOS (`mobile/ios`)

What Apple allows, and therefore what the iOS agent does:

| Feature | Status |
|---|---|
| Device info (model, iOS version, storage, RAM, uptime) | Yes |
| Files | Yes, limited to the app's *Documents* folder, which the user sees in **Files -> On My iPhone -> RemoteCare** and can drop files into |
| **View screen** | Yes, via a **ReplayKit Broadcast Upload Extension**. The user starts it (in-app button or Control Center -> Screen Recording -> RemoteCare) and it appears in the console as "<device> (screen broadcast)". |
| Control (touch/keyboard) | No: iOS has no API for remote input. Talk the user through it while you watch their screen. |
| Processes, shell | No: not available to apps |
| Background connection | Partial: iOS suspends apps in the background. The app's connection lives while it is in the foreground, and the broadcast extension keeps its own connection while it is broadcasting. |

For real fleet management of iPhones/iPads (inventory, app deployment, restrictions, lock/wipe),
use **MDM** (Apple Business Manager + Intune, Jamf, Kandji, Mosyle...). RemoteCare covers the
interactive "show me your screen / send me that file" support case.

### Build

~~~bash
brew install xcodegen
cd mobile/ios
# edit project.yml: bundle ids, App Group (also AgentConfig.appGroup in Config.swift
# and BroadcastPicker.extensionBundleId in App/RemoteCareAgentApp.swift)
xcodegen
open RemoteCareAgent.xcodeproj      # set your Team for both targets, run on a device
~~~

Both targets need the same **App Group** (the extension reads the enrollment from it).
Broadcast extensions are limited to about 50 MB of RAM, so the broadcaster downsizes frames to at most
1280 px.

> The Swift sources were written against the iOS 15+ SDK (Network.framework, CryptoKit,
> ReplayKit) but could not be compiled in the environment where this project was produced.
> Expect to fix minor compiler nits on the first Xcode build. The protocol logic mirrors the Android
> implementation, which *was* compiled and verified against the Python console.
'@

Write-Host "PART 6 of 6: documentation - done" -ForegroundColor Green
