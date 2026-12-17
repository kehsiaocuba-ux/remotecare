# RemoteCare agent (Go)

A drop-in replacement for the Python agent (`remotecare/agent`), written in Go using **only the
standard library** (no third-party modules, so there is no supply-chain risk and no `go mod download`).

* Same wire protocol, TLS certificate pinning, HMAC handshake and identity token.
* Same `agent.json` format, same state directory (agent id + identity token) and same
  command-line options (`--enroll`, `--config`, `--save`, `--no-run`, `--consent`, `--name`,
  `--group`, `--log`, `-v`). Both agents can even share an enrollment.
* One static executable of about 6 MB, around 9 MB of RAM, no Python needed on the client.

## Status

| Feature | Windows | Linux | macOS |
|---|:-:|:-:|:-:|
| Connection, TLS pinning, identity, heartbeat, reconnect | yes | yes | yes |
| System information | yes (Win32 API) | yes (/proc) | yes (system tools) |
| Processes: list, details, kill/kill tree, suspend/resume, priority, start | yes | yes | yes |
| Files: browse, upload/download, folders, rename, delete, SHA-256 | yes | yes | yes |
| Remote shell | yes (cmd.exe, UTF-8) | yes (real PTY) | yes (real PTY) |
| Consent dialogs, notifications, agent-side policy | yes | yes | yes |
| Remote desktop: view | yes (GDI) | yes (X11) | yes (CoreGraphics / basic *) |
| Remote desktop: mouse and keyboard control | yes (SendInput) | yes (XTEST) | yes (CoreGraphics) / no * |
| Multi-monitor, "All monitors" view | yes | yes (RandR/Xinerama) | yes / main display only * |
| Clipboard get/set | yes (Win32) | yes (xclip/xsel/wl-clipboard) | yes (pbcopy/pbpaste) |

\* macOS: the full CoreGraphics backend needs cgo, so it is only compiled when the agent is
built **on a Mac** with `CGO_ENABLED=1`. A macOS binary cross-compiled on Windows/Linux uses a
basic fallback (the built-in `screencapture` tool): view only, main display, a few frames per second.

### Remote desktop details

* Dirty rectangles: only the changed parts of the screen are JPEG-encoded and sent; an idle screen
  sends nothing. Big areas are split into strips that are encoded in parallel on all CPU cores
  (a full-HD key frame takes about 25 ms on a 4-core PC).
* Flow control: at most 2 frames are in flight, so a slow network lowers the frame rate instead
  of adding latency. "Resolution" scaling uses a box filter (sharp text at 50 %).
* Windows: the agent is per-monitor DPI aware (physical pixels on 4K/150 % displays). To control
  elevated windows (Task Manager, installers, UAC) the agent must itself run elevated; the
  secure desktop (UAC prompt, lock screen) needs the agent to run as SYSTEM (a future Windows
  service). Ctrl+Alt+Del is sent with `SendSAS`, which also requires SYSTEM.
* Linux: X11 (Xorg) sessions; on Wayland only XWayland apps are visible. The X11 client is
  written in pure Go (MIT-MAGIC-COOKIE authentication via `XAUTHORITY`/`~/.Xauthority`);
  characters that are not on the keyboard layout are typed by temporarily remapping a spare keycode.
* macOS: grant **Screen Recording** and **Accessibility** to the agent in System Settings >
  Privacy & Security (the agent asks once and explains what is missing in the console).

## Build

Install Go 1.22 or newer (https://go.dev/dl/, or `winget install GoLang.Go` on Windows), then from
this folder:

go build -trimpath -ldflags "-s -w" -o dist/remotecare-agent.exe ./cmd/remotecare-agent     # Windows (console)
go build -trimpath -ldflags "-s -w -H=windowsgui" -o dist/remotecare-agentw.exe ./cmd/remotecare-agent   # Windows, no window
go build -trimpath -ldflags "-s -w" -o dist/remotecare-agent-linux-amd64 ./cmd/remotecare-agent  # Linux
go build -trimpath -ldflags "-s -w" -o dist/remotecare-agent-macos-arm64 ./cmd/remotecare-agent  # macOS (on a Mac: full remote desktop)

copy

On a Mac, install the Xcode command line tools (`xcode-select --install`) so cgo can compile the
CoreGraphics backend (cgo is enabled automatically when building natively).

Cross-compiling works from any OS, e.g. on Windows PowerShell:

$env:GOOS="linux"; $env:GOARCH="amd64"; go build -o dist/remotecare-agent-linux-amd64 ./cmd/remotecare-agent
$env:GOOS="darwin"; $env:GOARCH="arm64"; go build -o dist/remotecare-agent-macos-arm64 ./cmd/remotecare-agent
Remove-Item Env:GOOS, Env:GOARCH

copy

The installers in `packaging/` work unchanged with the Go binaries (same file names and options).

## Run

remotecare-agent --enroll RC1-...            # first run (code from the console's "Add computer")
remotecare-agent --config agent.json         # later runs
remotecare-agent --version

copy

## Test

The conformance suite runs the same protocol tests against the Python agent and, if it is built,
the Go agent (`dist/remotecare-agent.exe` on Windows, `dist/remotecare-agent-<os>-<arch>` elsewhere,
or any path in the `RC_GO_AGENT` environment variable):

python -m pytest tests/test_conformance.py -v
go test ./...                  # unit tests (dirty rectangles, scaling, JPEG strips) from agent-go/
go test ./internal/agent -bench .   # capture pipeline benchmarks

copy

The screen tests really move the mouse of the machine they run on (on headless Linux they use
Xvfb). `tests/gui_smoke.py` can also drive the real console GUI against the Go agent:
`RC_GO_AGENT=agent-go/dist/remotecare-agent.exe python tests/gui_smoke.py shots`.

## Layout

cmd/remotecare-agent/main.go      command line
internal/agent/agent.go           connection loop, handshake, dispatcher, consent checks
internal/agent/proto.go           frame encoding, JSON helpers
internal/agent/security.go        certificate pinning, HMAC
internal/agent/config.go          agent.json, state directory, enrollment codes
internal/agent/consent.go         native consent dialogs and notifications
internal/agent/sysinfo*.go        system information (per OS)
internal/agent/procs*.go          process management (per OS)
internal/agent/files.go           file management
internal/agent/shell*.go, pty_*   remote shell (PTY on Linux/macOS, pipes on Windows)
internal/agent/screen.go          remote desktop engine: dirty rectangles, scaling, JPEG, flow control, input
internal/agent/screen_windows.go  GDI capture, SendInput, DPI awareness, Win32 clipboard
internal/agent/screen_linux.go    X11 backend (XTEST input, keymaps), clipboard tools
internal/agent/x11_linux.go       minimal pure-Go X11 protocol client (GetImage, XTEST, RandR)
internal/agent/screen_darwin_*.go CoreGraphics backend (cgo) / screencapture fallback (no cgo)
internal/agent/winapi_windows.go  Win32 entry points (standard library syscall only)

copy
