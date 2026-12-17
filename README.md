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

### Go agent (recommended for deployment)

`agent-go/` contains a second implementation of the agent in Go: a single ~6 MB static executable,
about 9 MB of RAM, no Python on the client, standard library only. It uses the same protocol,
`agent.json` and command-line options as the Python agent. Processes, files, shell, system
information and remote desktop (view + control, multi-monitor, clipboard) work on Windows and Linux;
on macOS remote control needs the agent to be built on a Mac (cgo), otherwise it is view only.
See [agent-go/README.md](agent-go/README.md).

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
agent-go/             Go agent (standard library only, static binaries for Windows/Linux/macOS)
mobile/android/       Android agent (Kotlin): MediaProjection + AccessibilityService
mobile/ios/           iOS agent (Swift): Network.framework + ReplayKit broadcast extension
packaging/            PyInstaller build script, Windows/macOS/Linux auto-start installers
tests/                end-to-end tests (real console <-> real agent over TLS) + GUI smoke test
docs/                 ARCHITECTURE, PROTOCOL, SECURITY, DEPLOYMENT, MOBILE
~~~

## Tests

~~~bash
pip install pytest
python -m pytest tests                                  # end-to-end + conformance tests (needs a display or Xvfb for screen tests)
QT_QPA_PLATFORM=offscreen python tests/gui_smoke.py /tmp/shots   # drives the real GUI against a real agent
~~~

The end-to-end tests cover the TLS/pinning/HMAC handshake, identity tokens, impostor and wrong-certificate
rejection, processes (start/suspend/resume/priority/kill), multi-MB file and folder transfers,
path-traversal protection, the shell, policy and consent, screen streaming (idle screens send
nothing), mouse injection, and the heartbeat/half-open detection.

`tests/test_conformance.py` runs the same protocol checks against every agent implementation
(Python, and Go when built), as real subprocesses talking TLS to a real console server.

## Roadmap (suggested next steps)

* **Relay / rendezvous server** for when the console itself is behind NAT (agents and console both dial out).
* Windows **service + session helper**, so the agent can handle the login screen/UAC and run before logon.
* Multiple operators with accounts/roles (the console is single-operator today).
* Wayland support via xdg-desktop-portal + PipeWire.
* Hardware video encoding (H.264) for high-FPS sessions over slow links.
* Android: installed-apps list/launch, rotation handling. iOS: MDM integration.

## License

RemoteCare is free and open-source software released under the [MIT License](LICENSE).
