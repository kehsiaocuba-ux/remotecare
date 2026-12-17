# ===== PART 7: MIT license + Go agent (1 of 2) =====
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

W 'LICENSE' @'
MIT License

Copyright (c) 2026 kehsiaocuba-ux and RemoteCare contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
'@

W '.gitignore' @'
__pycache__/
*.pyc
build/
dist/
*.spec
.pytest_cache/
*.egg-info/
mobile/android/.gradle/
mobile/android/app/build/
mobile/android/local.properties
mobile/ios/*.xcodeproj
agent-go/dist/

# secrets and local state - never commit
agent.json
*.pem
*.log
agent_token
verify.ps1
'@

W 'pyproject.toml' @'
[build-system]
requires = ["setuptools>=68"]
build-backend = "setuptools.build_meta"

[project]
name = "remotecare"
version = "0.1.0"
description = "Cross-platform remote administration: GUI console + agents (remote desktop, processes, files, shell)"
readme = "README.md"
license = { text = "MIT" }
requires-python = ">=3.9"
dependencies = ["cryptography>=41", "psutil>=5.9"]

[project.optional-dependencies]
agent = ["mss>=9", "pynput>=1.7", "Pillow>=10"]
console = ["PySide6>=6.5"]
dev = ["pytest>=7", "pyinstaller>=6"]

[project.scripts]
remotecare-agent = "remotecare.agent.__main__:main"

[project.gui-scripts]
remotecare-console = "remotecare.console.__main__:main"

[tool.setuptools.packages.find]
include = ["remotecare*"]
'@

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

### Go agent (recommended for deployment)

`agent-go/` contains a second implementation of the agent in Go: a single ~6 MB static executable,
about 9 MB of RAM, no Python on the client, standard library only. It uses the same protocol,
`agent.json` and command-line options as the Python agent. Processes, files, shell and system
information are complete on Windows, Linux and macOS; remote desktop is phase 2.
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
'@

W 'agent-go\README.md' @'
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
| Remote desktop (screen + control) | phase 2 | phase 2 | phase 2 |

Until phase 2, the agent does not advertise the "screen" capability, so the console greys out
View/Control for Go agents instead of failing.

## Build

Install Go 1.22 or newer (https://go.dev/dl/, or `winget install GoLang.Go` on Windows), then from
this folder:

~~~
go build -trimpath -ldflags "-s -w" -o dist/remotecare-agent.exe ./cmd/remotecare-agent     # Windows (console)
go build -trimpath -ldflags "-s -w -H=windowsgui" -o dist/remotecare-agentw.exe ./cmd/remotecare-agent   # Windows, no window
go build -trimpath -ldflags "-s -w" -o dist/remotecare-agent-linux-amd64 ./cmd/remotecare-agent  # Linux
go build -trimpath -ldflags "-s -w" -o dist/remotecare-agent-macos-arm64 ./cmd/remotecare-agent  # macOS
~~~

Cross-compiling works from any OS, e.g. on Windows PowerShell:

~~~
$env:GOOS="linux"; $env:GOARCH="amd64"; go build -o dist/remotecare-agent-linux-amd64 ./cmd/remotecare-agent
$env:GOOS="darwin"; $env:GOARCH="arm64"; go build -o dist/remotecare-agent-macos-arm64 ./cmd/remotecare-agent
Remove-Item Env:GOOS, Env:GOARCH
~~~

The installers in `packaging/` work unchanged with the Go binaries (same file names and options).

## Run

~~~
remotecare-agent --enroll RC1-...            # first run (code from the console's "Add computer")
remotecare-agent --config agent.json         # later runs
remotecare-agent --version
~~~

## Test

The conformance suite runs the same protocol tests against the Python agent and, if it is built,
the Go agent (`dist/remotecare-agent.exe` on Windows, `dist/remotecare-agent-<os>-<arch>` elsewhere,
or any path in the `RC_GO_AGENT` environment variable):

~~~
python -m pytest tests/test_conformance.py -v
~~~

## Layout

~~~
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
internal/agent/winapi_windows.go  Win32 entry points (standard library syscall only)
~~~
'@

W 'agent-go\go.mod' @'
module github.com/kehsiaocuba-ux/remotecare/agent-go

go 1.22
'@

W 'agent-go\cmd\remotecare-agent\main.go' @'
// Command remotecare-agent is the Go implementation of the RemoteCare agent.
//
//	remotecare-agent --enroll RC1-... [--save agent.json]
//	remotecare-agent --config agent.json
//
// It is a drop-in replacement for the Python agent: same protocol, same agent.json,
// same state directory (agent id and identity token), same command-line options.
package main

import (
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/kehsiaocuba-ux/remotecare/agent-go/internal/agent"
)

func main() {
	var (
		configPath  = flag.String("config", "", "agent JSON config file")
		enroll      = flag.String("enroll", "", "enrollment code (RC1-...) generated by the console")
		server      = flag.String("server", "", "console address host:port")
		fingerprint = flag.String("fingerprint", "", "console certificate SHA-256 fingerprint")
		secret      = flag.String("secret", "", "enrollment secret")
		name        = flag.String("name", "", "display name for this computer")
		group       = flag.String("group", "", "group/customer name shown in the console")
		consent     = flag.String("consent", "", "comma separated features that need the local user's approval ("+
			strings.Join(agent.ConsentFeatures, ",")+") or 'none' for unattended access")
		save    = flag.String("save", "", "write the resulting config to this file and continue")
		noRun   = flag.Bool("no-run", false, "with --save: only write the config, then exit")
		logFile = flag.String("log", "", "log file")
		verbose = flag.Bool("v", false, "verbose logging")
		version = flag.Bool("version", false, "print the version and exit")
	)
	flag.StringVar(configPath, "c", "", "shorthand for --config")
	flag.Parse()
	if *version {
		fmt.Println("remotecare-agent (Go)", agent.Version)
		return
	}

	log.SetFlags(log.LstdFlags)
	if *logFile != "" {
		f, err := os.OpenFile(*logFile, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
		if err != nil {
			fatal("cannot open log file: %v", err)
		}
		log.SetOutput(io.MultiWriter(os.Stderr, f))
	}
	agent.Debug = *verbose

	// configuration: explicit --config, else the per-user agent.json if it exists
	cfg := agent.DefaultConfig()
	path := *configPath
	if path == "" {
		if p := filepath.Join(agent.DefaultStateDir(), "agent.json"); fileExists(p) {
			path = p
		}
	}
	if path != "" {
		c, err := agent.LoadConfig(path)
		if err != nil {
			fatal("cannot read config: %v", err)
		}
		cfg = c
	}
	if *enroll != "" {
		e, err := agent.ParseEnrollCode(*enroll)
		if err != nil {
			fatal("%v", err)
		}
		cfg.Server, cfg.Fingerprint, cfg.Secret = e.Server, e.Fingerprint, e.Secret
		if e.HasConsent {
			cfg.Policy.ConsentFor = e.ConsentFor
		}
		if e.Group != "" {
			cfg.Group = e.Group
		}
	}
	for _, kv := range []struct {
		v   string
		dst *string
	}{{*server, &cfg.Server}, {*fingerprint, &cfg.Fingerprint}, {*secret, &cfg.Secret},
		{*name, &cfg.Name}, {*group, &cfg.Group}} {
		if kv.v != "" {
			*kv.dst = kv.v
		}
	}
	if *consent != "" {
		c := strings.ToLower(strings.TrimSpace(*consent))
		cfg.Policy.ConsentFor = []string{}
		if c != "none" {
			for _, f := range strings.Split(c, ",") {
				if f = strings.TrimSpace(f); containsStr(agent.ConsentFeatures, f) {
					cfg.Policy.ConsentFor = append(cfg.Policy.ConsentFor, f)
				}
			}
		}
	}
	var missing []string
	if cfg.Server == "" {
		missing = append(missing, "server")
	}
	if cfg.Fingerprint == "" {
		missing = append(missing, "fingerprint")
	}
	if cfg.Secret == "" {
		missing = append(missing, "secret")
	}
	if len(missing) > 0 {
		fatal("missing configuration: %s (use --config, --enroll or command line options)", strings.Join(missing, ", "))
	}
	if err := cfg.EnsureIdentity(); err != nil {
		fatal("cannot create agent identity: %v", err)
	}
	if *save != "" {
		if err := cfg.Save(*save); err != nil {
			fatal("cannot save config: %v", err)
		}
	}
	if *noRun {
		if *save != "" {
			fmt.Println("configuration saved to", *save)
		} else {
			fmt.Println("nothing to do (use --save)")
		}
		return
	}

	a := agent.New(cfg)
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, os.Interrupt, syscall.SIGTERM)
	go func() {
		<-sig
		log.Printf("stopping")
		a.Stop()
	}()
	log.Printf("RemoteCare agent %s (Go) id %s, name %s", agent.Version, cfg.AgentID, cfg.Name)
	a.RunForever()
}

func fileExists(p string) bool {
	st, err := os.Stat(p)
	return err == nil && !st.IsDir()
}

func containsStr(list []string, v string) bool {
	for _, x := range list {
		if x == v {
			return true
		}
	}
	return false
}

func fatal(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "remotecare-agent: "+format+"\n", args...)
	os.Exit(2)
}
'@

W 'agent-go\internal\agent\proto.go' @'
package agent

// RemoteCare wire protocol (see docs/PROTOCOL.md):
//
//	u32 header_len | u32 payload_len | JSON header | payload     (big-endian)

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sync"
)

const (
	maxHeader  = 4 * 1024 * 1024
	maxPayload = 64 * 1024 * 1024
)

// M is a JSON object.
type M = map[string]any

// Frame is one protocol message.
type Frame struct {
	Header  M
	Payload []byte
}

// ReadFrame reads one frame from r.
func ReadFrame(r io.Reader) (*Frame, error) {
	var hdr [8]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return nil, err
	}
	hlen := binary.BigEndian.Uint32(hdr[0:4])
	plen := binary.BigEndian.Uint32(hdr[4:8])
	if hlen == 0 || hlen > maxHeader || plen > maxPayload {
		return nil, fmt.Errorf("invalid frame sizes (%d, %d)", hlen, plen)
	}
	hb := make([]byte, hlen)
	if _, err := io.ReadFull(r, hb); err != nil {
		return nil, err
	}
	var h M
	if err := json.Unmarshal(hb, &h); err != nil {
		return nil, fmt.Errorf("malformed header: %w", err)
	}
	if _, ok := h["t"]; !ok {
		return nil, errors.New("malformed header: no type")
	}
	var p []byte
	if plen > 0 {
		p = make([]byte, plen)
		if _, err := io.ReadFull(r, p); err != nil {
			return nil, err
		}
	}
	return &Frame{Header: h, Payload: p}, nil
}

// EncodeFrame serialises a frame.
func EncodeFrame(header M, payload []byte) ([]byte, error) {
	hb, err := json.Marshal(header)
	if err != nil {
		return nil, err
	}
	if len(hb) > maxHeader || len(payload) > maxPayload {
		return nil, errors.New("frame too large")
	}
	out := make([]byte, 8, 8+len(hb)+len(payload))
	binary.BigEndian.PutUint32(out[0:4], uint32(len(hb)))
	binary.BigEndian.PutUint32(out[4:8], uint32(len(payload)))
	out = append(out, hb...)
	out = append(out, payload...)
	return out, nil
}

// FrameWriter serialises concurrent writers onto one stream.
type FrameWriter struct {
	mu sync.Mutex
	w  io.Writer
}

func NewFrameWriter(w io.Writer) *FrameWriter { return &FrameWriter{w: w} }

func (fw *FrameWriter) Send(header M, payload []byte) error {
	data, err := EncodeFrame(header, payload)
	if err != nil {
		return err
	}
	fw.mu.Lock()
	defer fw.mu.Unlock()
	_, err = fw.w.Write(data)
	return err
}

// ---- helpers to read loosely typed JSON params -----------------------------

func pStr(p M, k, def string) string {
	if v, ok := p[k].(string); ok {
		return v
	}
	return def
}

func pInt(p M, k string, def int64) int64 {
	switch v := p[k].(type) {
	case float64:
		return int64(v)
	case int64:
		return v
	case int:
		return int64(v)
	case json.Number:
		if i, err := v.Int64(); err == nil {
			return i
		}
	}
	return def
}

func pFloat(p M, k string, def float64) float64 {
	switch v := p[k].(type) {
	case float64:
		return v
	case int64:
		return float64(v)
	case int:
		return float64(v)
	}
	return def
}

func pBool(p M, k string) bool {
	v, _ := p[k].(bool)
	return v
}

func pHas(p M, k string) bool {
	v, ok := p[k]
	return ok && v != nil
}
'@

W 'agent-go\internal\agent\config.go' @'
package agent

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
)

// ConsentFeatures lists the features that can require the local user's approval.
var ConsentFeatures = []string{"view", "control", "shell", "files", "processes"}

// Policy is what this machine allows the console to do. It is enforced by the agent,
// so a compromised or misconfigured console cannot exceed it. Same JSON as the Python agent.
type Policy struct {
	AllowProcesses  bool     `json:"allow_processes"`
	AllowFiles      bool     `json:"allow_files"`
	AllowShell      bool     `json:"allow_shell"`
	AllowView       bool     `json:"allow_view"`
	AllowControl    bool     `json:"allow_control"`
	ConsentFor      []string `json:"consent_for"`
	ConsentTimeout  int      `json:"consent_timeout"`
	ConsentFallback string   `json:"consent_fallback"`
	NotifyUser      bool     `json:"notify_user"`
}

// Config is compatible with the Python agent's agent.json.
type Config struct {
	Server       string  `json:"server"`
	Fingerprint  string  `json:"fingerprint"`
	Secret       string  `json:"secret"`
	Name         string  `json:"name"`
	Group        string  `json:"group"`
	AgentID      string  `json:"agent_id"`
	StateDir     string  `json:"state_dir"`
	ReconnectMin float64 `json:"reconnect_min"`
	ReconnectMax float64 `json:"reconnect_max"`
	Policy       Policy  `json:"policy"`
}

// DefaultConfig returns the defaults (identical to the Python agent).
func DefaultConfig() *Config {
	return &Config{
		ReconnectMin: 2,
		ReconnectMax: 60,
		Policy: Policy{
			AllowProcesses: true, AllowFiles: true, AllowShell: true, AllowView: true, AllowControl: true,
			ConsentFor: []string{"view", "control"}, ConsentTimeout: 30, ConsentFallback: "deny", NotifyUser: true,
		},
	}
}

// DefaultStateDir mirrors remotecare/agent/config.py default_state_dir().
func DefaultStateDir() string {
	home, _ := os.UserHomeDir()
	switch runtime.GOOS {
	case "windows":
		base := os.Getenv("LOCALAPPDATA")
		if base == "" {
			base = filepath.Join(home, "AppData", "Local")
		}
		return filepath.Join(base, "RemoteCare", "agent")
	case "darwin":
		return filepath.Join(home, "Library", "Application Support", "RemoteCare", "agent")
	default:
		base := os.Getenv("XDG_CONFIG_HOME")
		if base == "" {
			base = filepath.Join(home, ".config")
		}
		return filepath.Join(base, "remotecare-agent")
	}
}

// LoadConfig reads a JSON config; missing fields keep their defaults.
func LoadConfig(path string) (*Config, error) {
	cfg := DefaultConfig()
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	if err := json.Unmarshal(data, cfg); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	return cfg, nil
}

// Save writes the config with owner-only permissions.
func (c *Config) Save(path string) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	data, err := json.MarshalIndent(c, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o600)
}

// HostPort splits "host:port" (default port 47900).
func (c *Config) HostPort() (string, int) {
	s := c.Server
	i := strings.LastIndex(s, ":")
	if i <= 0 {
		return strings.Trim(s, "[]"), 47900
	}
	port, err := strconv.Atoi(s[i+1:])
	if err != nil {
		return strings.Trim(s, "[]"), 47900
	}
	return strings.Trim(s[:i], "[]"), port
}

func (c *Config) statePath() string {
	if c.StateDir != "" {
		return c.StateDir
	}
	return DefaultStateDir()
}

// LoadToken returns the identity token issued by the console ("" if none).
func (c *Config) LoadToken() string {
	b, err := os.ReadFile(filepath.Join(c.statePath(), "agent_token"))
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(b))
}

// SaveToken stores the identity token issued on first enrollment.
func (c *Config) SaveToken(token string) error {
	d := c.statePath()
	if err := os.MkdirAll(d, 0o700); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(d, "agent_token"), []byte(token), 0o600)
}

// EnsureIdentity persists a stable agent id (shared with the Python agent).
func (c *Config) EnsureIdentity() error {
	if c.StateDir == "" {
		c.StateDir = DefaultStateDir()
	}
	if c.Name == "" {
		c.Name, _ = os.Hostname()
	}
	if c.AgentID != "" {
		return nil
	}
	idFile := filepath.Join(c.StateDir, "agent_id")
	if b, err := os.ReadFile(idFile); err == nil && len(strings.TrimSpace(string(b))) > 0 {
		c.AgentID = strings.TrimSpace(string(b))
		return nil
	}
	c.AgentID = newUUID()
	if err := os.MkdirAll(c.StateDir, 0o700); err != nil {
		return err
	}
	return os.WriteFile(idFile, []byte(c.AgentID), 0o600)
}

func newUUID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	h := hex.EncodeToString(b[:])
	return h[0:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:32]
}

// Enrollment is the content of an "RC1-..." code generated by the console.
type Enrollment struct {
	Server, Fingerprint, Secret, Group string
	ConsentFor                         []string
	HasConsent                         bool
}

// ParseEnrollCode decodes an RC1 code (see remotecare/common/enroll.py).
func ParseEnrollCode(code string) (*Enrollment, error) {
	code = strings.TrimSpace(code)
	if !strings.HasPrefix(code, "RC1-") {
		return nil, errors.New("not a RemoteCare enrollment code")
	}
	raw, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(code[4:], "="))
	if err != nil {
		return nil, fmt.Errorf("invalid enrollment code: %w", err)
	}
	var d struct {
		S string    `json:"s"`
		F string    `json:"f"`
		K string    `json:"k"`
		G string    `json:"g"`
		C *[]string `json:"c"`
	}
	if err := json.Unmarshal(raw, &d); err != nil {
		return nil, fmt.Errorf("invalid enrollment code: %w", err)
	}
	if d.S == "" || d.F == "" || d.K == "" {
		return nil, errors.New("invalid enrollment code: missing fields")
	}
	e := &Enrollment{Server: d.S, Fingerprint: d.F, Secret: d.K, Group: d.G}
	if d.C != nil {
		e.ConsentFor, e.HasConsent = *d.C, true
	}
	return e, nil
}
'@

W 'agent-go\internal\agent\security.go' @'
package agent

import (
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
)

// Fingerprint returns SHA-256 of a DER certificate as "AB:CD:..." (same as the Python console).
func Fingerprint(der []byte) string {
	sum := sha256.Sum256(der)
	h := strings.ToUpper(hex.EncodeToString(sum[:]))
	parts := make([]string, 0, 32)
	for i := 0; i < len(h); i += 2 {
		parts = append(parts, h[i:i+2])
	}
	return strings.Join(parts, ":")
}

// NormalizeFingerprint keeps only hex digits and re-inserts colons.
func NormalizeFingerprint(fp string) string {
	var b strings.Builder
	for _, c := range strings.ToUpper(fp) {
		if (c >= '0' && c <= '9') || (c >= 'A' && c <= 'F') {
			b.WriteRune(c)
		}
	}
	h := b.String()
	parts := make([]string, 0, len(h)/2)
	for i := 0; i+1 < len(h); i += 2 {
		parts = append(parts, h[i:i+2])
	}
	return strings.Join(parts, ":")
}

// ErrPinMismatch is returned when the console certificate is not the pinned one.
var ErrPinMismatch = errors.New("console certificate fingerprint does not match the pinned one - " +
	"refusing to connect (possible man-in-the-middle or wrong console)")

// PinnedTLSConfig accepts exactly one certificate: the console's, identified by its fingerprint.
// No CA is trusted, so a network attacker cannot impersonate the console.
func PinnedTLSConfig(fingerprint, serverName string) *tls.Config {
	expected := NormalizeFingerprint(fingerprint)
	return &tls.Config{
		MinVersion:         tls.VersionTLS12,
		ServerName:         serverName,
		InsecureSkipVerify: true, // replaced by the pin check below
		VerifyPeerCertificate: func(raw [][]byte, _ [][]*x509.Certificate) error {
			if len(raw) == 0 {
				return errors.New("console sent no certificate")
			}
			got := Fingerprint(raw[0])
			if subtle.ConstantTimeCompare([]byte(got), []byte(expected)) != 1 {
				return fmt.Errorf("%w", ErrPinMismatch)
			}
			return nil
		},
	}
}

// AuthHMAC = hex(HMAC-SHA256(key, nonce + agentID)).
func AuthHMAC(key, nonce, agentID string) string {
	m := hmac.New(sha256.New, []byte(key))
	m.Write([]byte(nonce + agentID))
	return hex.EncodeToString(m.Sum(nil))
}
'@

W 'agent-go\internal\agent\consent.go' @'
package agent

import (
	"context"
	"fmt"
	"log"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"time"
)

// Native consent dialogs / notifications - no GUI toolkit needed (same approach as the Python agent).
// Tests / headless deployments can force an answer: REMOTECARE_CONSENT=allow|deny

func forcedConsent() string { return strings.ToLower(os.Getenv("REMOTECARE_CONSENT")) }

func psQuote(s string) string { return "'" + strings.ReplaceAll(s, "'", "''") + "'" }

func asQuote(s string) string {
	s = strings.ReplaceAll(s, `\`, `\\`)
	return `"` + strings.ReplaceAll(s, `"`, `\"`) + `"`
}

// runDialog returns exit code, or -1 if the command could not be run.
func runDialog(timeout int, name string, args ...string) int {
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(timeout+5)*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, name, args...)
	hideWindow(cmd)
	err := cmd.Run()
	if ctx.Err() != nil {
		return 1 // timed out = deny
	}
	if err == nil {
		return 0
	}
	if ee, ok := err.(*exec.ExitError); ok {
		return ee.ExitCode()
	}
	return -1
}

// AskConsent returns (answer, couldAsk).
func AskConsent(title, message string, timeout int) (bool, bool) {
	switch f := forcedConsent(); f {
	case "allow", "deny":
		return f == "allow", true
	}
	var rc int
	switch runtime.GOOS {
	case "windows":
		script := fmt.Sprintf("$r=(New-Object -ComObject WScript.Shell).Popup(%s,%d,%s,4+32+4096); exit ([int]($r -ne 6))",
			psQuote(message), timeout, psQuote(title))
		rc = runDialog(timeout, "powershell", "-NoProfile", "-NonInteractive", "-Command", script)
	case "darwin":
		script := fmt.Sprintf("display dialog %s with title %s buttons {\"Deny\", \"Allow\"} default button \"Deny\" giving up after %d\n"+
			"if gave up of result then error number -128\n"+
			"if button returned of result is not \"Allow\" then error number -128", asQuote(message), asQuote(title), timeout)
		rc = runDialog(timeout, "osascript", "-e", script)
	default:
		if os.Getenv("DISPLAY") == "" && os.Getenv("WAYLAND_DISPLAY") == "" {
			return false, false
		}
		if _, err := exec.LookPath("zenity"); err == nil {
			rc = runDialog(timeout, "zenity", "--question", "--title", title, "--text", message,
				"--ok-label", "Allow", "--cancel-label", "Deny", fmt.Sprintf("--timeout=%d", timeout))
		} else if _, err := exec.LookPath("kdialog"); err == nil {
			rc = runDialog(timeout, "timeout", fmt.Sprint(timeout), "kdialog", "--title", title, "--yesno", message)
		} else {
			return false, false
		}
	}
	if rc < 0 {
		return false, false
	}
	return rc == 0, true
}

// Notify shows a best-effort, non-blocking desktop notification.
func Notify(title, message string) {
	if forcedConsent() != "" {
		log.Printf("notify: %s - %s", title, message)
		return
	}
	var cmd *exec.Cmd
	switch runtime.GOOS {
	case "windows":
		script := "Add-Type -AssemblyName System.Windows.Forms;" +
			"$n=New-Object System.Windows.Forms.NotifyIcon;" +
			"$n.Icon=[System.Drawing.SystemIcons]::Information;$n.Visible=$true;" +
			fmt.Sprintf("$n.ShowBalloonTip(6000,%s,%s,'Info');", psQuote(title), psQuote(message)) +
			"Start-Sleep 7;$n.Dispose()"
		cmd = exec.Command("powershell", "-NoProfile", "-WindowStyle", "Hidden", "-Command", script)
	case "darwin":
		cmd = exec.Command("osascript", "-e", fmt.Sprintf("display notification %s with title %s", asQuote(message), asQuote(title)))
	default:
		if _, err := exec.LookPath("notify-send"); err != nil {
			log.Printf("notify: %s - %s", title, message)
			return
		}
		cmd = exec.Command("notify-send", "-a", "RemoteCare", title, message)
	}
	hideWindow(cmd)
	if err := cmd.Start(); err == nil {
		go func() { _ = cmd.Wait() }()
	}
}
'@

W 'agent-go\internal\agent\hide_windows.go' @'
//go:build windows

package agent

import (
	"os/exec"
	"syscall"
)

const createNoWindow = 0x08000000

// hideWindow prevents a console window from flashing for helper processes.
func hideWindow(cmd *exec.Cmd) {
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{}
	}
	cmd.SysProcAttr.HideWindow = true
	cmd.SysProcAttr.CreationFlags |= createNoWindow
}
'@

W 'agent-go\internal\agent\hide_other.go' @'
//go:build !windows

package agent

import "os/exec"

func hideWindow(cmd *exec.Cmd) {}
'@

W 'agent-go\internal\agent\agent.go' @'
package agent

import (
	"bufio"
	"crypto/tls"
	"errors"
	"fmt"
	"log"
	"math/rand"
	"net"
	"os"
	"os/user"
	"runtime"
	"sort"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
)

const (
	// Version of the Go agent.
	Version = "0.2.0"
	// ProtocolVersion spoken with the console.
	ProtocolVersion = 1
	// IdleTimeout: the console pings every 20 s, so 60 s of silence means a dead connection.
	IdleTimeout = 60 * time.Second
)

// Debug enables verbose logging.
var Debug bool

func debugf(format string, args ...any) {
	if Debug {
		log.Printf("DEBUG "+format, args...)
	}
}

// Handler answers a request; returning a *DeniedError sends code "denied".
type Handler func(s *Session, params M, payload []byte) (M, []byte, error)

// NtfHandler handles a notification (no reply).
type NtfHandler func(s *Session, params M, payload []byte) error

// DeniedError is reported to the console with code "denied".
type DeniedError struct{ Msg string }

func (e *DeniedError) Error() string { return e.Msg }

func denied(format string, args ...any) error { return &DeniedError{Msg: fmt.Sprintf(format, args...)} }

// Resource is something owned by a connection (shell, screen session...) closed on disconnect.
type Resource interface{ Close() }

// Session is the state of one authenticated connection to the console.
type Session struct {
	agent     *Agent
	w         *FrameWriter
	closed    atomic.Bool
	mu        sync.Mutex
	resources map[string]Resource
	consentMu sync.Mutex
	granted   map[string]bool
}

// SendEvent sends an "evt" frame.
func (s *Session) SendEvent(event string, data M, payload []byte) error {
	if s.closed.Load() {
		return errors.New("session closed")
	}
	if data == nil {
		data = M{}
	}
	return s.w.Send(M{"t": "evt", "event": event, "data": data}, payload)
}

func (s *Session) addResource(key string, r Resource) {
	s.mu.Lock()
	s.resources[key] = r
	s.mu.Unlock()
}

func (s *Session) getResource(key string) Resource {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.resources[key]
}

func (s *Session) popResource(key string) Resource {
	s.mu.Lock()
	defer s.mu.Unlock()
	r := s.resources[key]
	delete(s.resources, key)
	return r
}

func (s *Session) cleanup() {
	s.closed.Store(true)
	s.mu.Lock()
	res := s.resources
	s.resources = map[string]Resource{}
	s.mu.Unlock()
	for _, r := range res {
		r.Close()
	}
}

// Require checks policy (+ interactive consent) for a feature.
func (s *Session) Require(feature, operator string) error {
	pol := s.agent.Config.Policy
	allowed := map[string]bool{
		"processes": pol.AllowProcesses, "files": pol.AllowFiles, "shell": pol.AllowShell,
		"view": pol.AllowView, "control": pol.AllowControl,
	}[feature]
	if !allowed {
		return denied("'%s' is disabled by this computer's policy", feature)
	}
	if contains(pol.ConsentFor, feature) {
		// Files/processes/shell: ask once per connection. Screen: every session.
		s.consentMu.Lock()
		defer s.consentMu.Unlock()
		if !s.granted[feature] {
			if err := s.ask(feature, operator); err != nil {
				return err
			}
			if feature != "view" && feature != "control" {
				s.granted[feature] = true
			}
		}
	}
	if pol.NotifyUser && (feature == "view" || feature == "control" || feature == "shell") {
		Notify("RemoteCare", fmt.Sprintf("%s started a remote %s session.", operator, feature))
	}
	return nil
}

func (s *Session) ask(feature, operator string) error {
	pol := s.agent.Config.Policy
	what := map[string]string{
		"view": "VIEW your screen", "control": "VIEW AND CONTROL your screen",
		"shell": "open a command shell on", "files": "access the files of",
		"processes": "manage the processes of",
	}[feature]
	msg := fmt.Sprintf("%s is requesting to %s this computer.\n\nDo you allow it?", operator, what)
	timeout := pol.ConsentTimeout
	if timeout <= 0 {
		timeout = 30
	}
	answer, couldAsk := AskConsent("RemoteCare - remote support request", msg, timeout)
	if !couldAsk {
		answer = pol.ConsentFallback == "allow"
	}
	if !answer {
		return denied("the user at the remote computer denied '%s' access", feature)
	}
	return nil
}

func contains(list []string, v string) bool {
	for _, x := range list {
		if x == v {
			return true
		}
	}
	return false
}

func operatorOf(p M) string { return pStr(p, "operator", "administrator") }

// Agent is the auto-reconnecting RemoteCare agent.
type Agent struct {
	Config        *Config
	handlers      map[string]Handler
	notifications map[string]NtfHandler
	capabilities  map[string]bool
	stop          chan struct{}
	stopOnce      sync.Once
	connMu        sync.Mutex
	conn          net.Conn
	procs         *procTracker
}

// New creates an agent and registers every feature handler.
func New(cfg *Config) *Agent {
	a := &Agent{
		Config:        cfg,
		handlers:      map[string]Handler{},
		notifications: map[string]NtfHandler{},
		capabilities:  map[string]bool{},
		stop:          make(chan struct{}),
		procs:         newProcTracker(),
	}
	registerSystem(a)
	registerProcesses(a)
	registerFiles(a)
	registerShell(a)
	registerScreen(a)
	return a
}

// Method registers a request handler (and optionally advertises a capability).
func (a *Agent) Method(name, capability string, h Handler) {
	a.handlers[name] = h
	if capability != "" {
		a.capabilities[capability] = true
	}
}

// Notification registers a notification handler.
func (a *Agent) Notification(name string, h NtfHandler) { a.notifications[name] = h }

// Stop makes RunForever return.
func (a *Agent) Stop() {
	a.stopOnce.Do(func() {
		close(a.stop)
		a.connMu.Lock()
		if a.conn != nil {
			_ = a.conn.Close()
		}
		a.connMu.Unlock()
	})
}

func (a *Agent) stopped() bool {
	select {
	case <-a.stop:
		return true
	default:
		return false
	}
}

// RunForever connects, serves, and reconnects with exponential backoff until Stop().
func (a *Agent) RunForever() {
	delay := a.Config.ReconnectMin
	if delay <= 0 {
		delay = 2
	}
	maxDelay := a.Config.ReconnectMax
	if maxDelay <= 0 {
		maxDelay = 60
	}
	for !a.stopped() {
		connected, err := a.connectOnce()
		if connected {
			delay = a.Config.ReconnectMin
		}
		if err != nil && !a.stopped() {
			if errors.Is(err, ErrPinMismatch) {
				log.Printf("ERROR %v", err)
			} else {
				log.Printf("connection problem: %v", err)
			}
		}
		if a.stopped() {
			break
		}
		wait := time.Duration(delay * (0.8 + rand.Float64()*0.4) * float64(time.Second))
		log.Printf("reconnecting in %.1fs", wait.Seconds())
		select {
		case <-a.stop:
			return
		case <-time.After(wait):
		}
		delay *= 2
		if delay > maxDelay {
			delay = maxDelay
		}
	}
}

func osName() string {
	switch runtime.GOOS {
	case "windows":
		return "Windows"
	case "darwin":
		return "macOS"
	case "linux":
		return "Linux"
	}
	return runtime.GOOS
}

func machineArch() string {
	switch runtime.GOARCH {
	case "amd64":
		if runtime.GOOS == "windows" {
			return "AMD64"
		}
		return "x86_64"
	case "arm64":
		if runtime.GOOS == "linux" {
			return "aarch64"
		}
		return "arm64"
	case "386":
		return "x86"
	}
	return runtime.GOARCH
}

func currentUser() string {
	if u, err := user.Current(); err == nil {
		return u.Username
	}
	return os.Getenv("USER") + os.Getenv("USERNAME")
}

func (a *Agent) info() M {
	caps := make([]string, 0, len(a.capabilities))
	for c := range a.capabilities {
		caps = append(caps, c)
	}
	sort.Strings(caps)
	host, _ := os.Hostname()
	name := a.Config.Name
	if name == "" {
		name = host
	}
	consent := a.Config.Policy.ConsentFor
	if consent == nil {
		consent = []string{}
	}
	pol := a.Config.Policy
	return M{
		"name": name, "group": a.Config.Group, "hostname": host,
		"os": osName(), "os_version": osVersionString(), "arch": machineArch(),
		"user": currentUser(), "agent_version": Version, "agent_platform": "go-desktop",
		"protocol": ProtocolVersion, "capabilities": caps,
		"policy": M{
			"processes": pol.AllowProcesses, "files": pol.AllowFiles, "shell": pol.AllowShell,
			"view": pol.AllowView, "control": pol.AllowControl, "consent_for": consent,
		},
	}
}

func (a *Agent) connectOnce() (bool, error) {
	host, port := a.Config.HostPort()
	addr := net.JoinHostPort(host, strconv.Itoa(port))
	log.Printf("connecting to %s", addr)
	dialer := &net.Dialer{Timeout: 20 * time.Second, KeepAlive: 30 * time.Second}
	conn, err := tls.DialWithDialer(dialer, "tcp", addr, PinnedTLSConfig(a.Config.Fingerprint, host))
	if err != nil {
		return false, err
	}
	a.connMu.Lock()
	a.conn = conn
	a.connMu.Unlock()
	defer func() {
		_ = conn.Close()
		a.connMu.Lock()
		a.conn = nil
		a.connMu.Unlock()
	}()
	if a.stopped() {
		return false, nil
	}
	r := bufio.NewReaderSize(conn, 256*1024)
	w := NewFrameWriter(conn)

	_ = conn.SetReadDeadline(time.Now().Add(20 * time.Second))
	f, err := ReadFrame(r)
	if err != nil {
		return false, err
	}
	if pStr(f.Header, "t", "") != "challenge" {
		return false, errors.New("expected challenge")
	}
	nonce := pStr(f.Header, "nonce", "")
	id := a.Config.AgentID
	hello := M{"t": "hello", "agent_id": id, "hmac": AuthHMAC(a.Config.Secret, nonce, id), "info": a.info()}
	if tok := a.Config.LoadToken(); tok != "" {
		hello["token_proof"] = AuthHMAC(tok, nonce, id)
	}
	if err := w.Send(hello, nil); err != nil {
		return false, err
	}
	f, err = ReadFrame(r)
	if err != nil {
		return false, err
	}
	if pStr(f.Header, "t", "") != "welcome" {
		return false, fmt.Errorf("console rejected agent: %v", f.Header["reason"])
	}
	if tok := pStr(f.Header, "token", ""); tok != "" {
		if err := a.Config.SaveToken(tok); err != nil {
			log.Printf("cannot save identity token: %v", err)
		}
	}
	log.Printf("connected and authenticated")
	s := &Session{agent: a, w: w, resources: map[string]Resource{}, granted: map[string]bool{}}
	defer s.cleanup()
	return true, a.serve(s, conn, r)
}

func (a *Agent) serve(s *Session, conn net.Conn, r *bufio.Reader) error {
	done := make(chan struct{})
	defer close(done)
	go a.statusLoop(s, done)
	for {
		_ = conn.SetReadDeadline(time.Now().Add(IdleTimeout))
		f, err := ReadFrame(r)
		if err != nil {
			if a.stopped() {
				return nil
			}
			var ne net.Error
			if errors.As(err, &ne) && ne.Timeout() {
				return fmt.Errorf("no data from the console for %s - reconnecting", IdleTimeout)
			}
			return err
		}
		switch pStr(f.Header, "t", "") {
		case "req":
			go a.handleRequest(s, f)
		case "ntf":
			method := pStr(f.Header, "method", "")
			if h, ok := a.notifications[method]; ok {
				params, _ := f.Header["params"].(M)
				if params == nil {
					params = M{}
				}
				if err := h(s, params, f.Payload); err != nil {
					debugf("notification %s failed: %v", method, err)
				}
			}
		case "ping":
			_ = s.w.Send(M{"t": "pong"}, nil)
		}
	}
}

func (a *Agent) handleRequest(s *Session, f *Frame) {
	id := f.Header["id"]
	method := pStr(f.Header, "method", "")
	params, _ := f.Header["params"].(M)
	if params == nil {
		params = M{}
	}
	resp := M{"t": "res", "id": id}
	var out []byte
	func() {
		defer func() {
			if rec := recover(); rec != nil {
				resp["ok"] = false
				resp["error"] = fmt.Sprintf("internal error: %v", rec)
			}
		}()
		h, ok := a.handlers[method]
		if !ok {
			resp["ok"], resp["error"] = false, fmt.Sprintf("unknown method '%s'", method)
			return
		}
		result, payload, err := h(s, params, f.Payload)
		if err != nil {
			resp["ok"], resp["error"] = false, err.Error()
			var de *DeniedError
			if errors.As(err, &de) {
				resp["code"] = "denied"
			}
			debugf("request %s failed: %v", method, err)
			return
		}
		if result == nil {
			result = M{}
		}
		resp["ok"], resp["result"] = true, result
		out = payload
	}()
	_ = s.w.Send(resp, out)
}

func (a *Agent) statusLoop(s *Session, done chan struct{}) {
	t := time.NewTicker(5 * time.Second)
	defer t.Stop()
	for {
		if err := s.SendEvent("status", quickStatus(), nil); err != nil {
			return
		}
		select {
		case <-done:
			return
		case <-t.C:
		}
	}
}
'@

W 'agent-go\internal\agent\screen.go' @'
package agent

// registerScreen: remote desktop (screen capture + input) arrives in phase 2 of the Go agent.
// Until then the agent does not advertise the "screen" capability, so the console disables
// View/Control for this computer instead of failing.
func registerScreen(a *Agent) {}
'@

W 'agent-go\internal\agent\sysinfo.go' @'
package agent

import (
	"net"
	"os"
	"runtime"
	"time"
)

// Per-OS functions (sysinfo_<os>.go):
//   osVersionString() string            short OS description for the computer list
//   platformInfo() (platform, system, release, version string)
//   cpuInfo() (model string, logical, physical int, mhz float64)
//   cpuPercent(sample bool) float64     system CPU usage since the previous call
//   memInfo() (total, avail, swapTotal, swapUsed uint64)
//   bootTime() float64                  unix seconds
//   diskList() []M
//   loggedUsers() []M                   {name, terminal, host, started}
//   batteryInfo() M                     nil if no battery

func quickStatus() M {
	total, avail, _, _ := memInfo()
	memPct := 0.0
	if total > 0 {
		memPct = round1(100 * float64(total-avail) / float64(total))
	}
	names := []string{}
	seen := map[string]bool{}
	for _, u := range loggedUsers() {
		if n, _ := u["name"].(string); n != "" && !seen[n] {
			seen[n] = true
			names = append(names, n)
		}
	}
	return M{
		"cpu":    round1(cpuPercent(false)),
		"mem":    memPct,
		"uptime": int64(float64(time.Now().Unix()) - bootTime()),
		"users":  names,
	}
}

func networkList() []M {
	out := []M{}
	ifs, err := net.Interfaces()
	if err != nil {
		return out
	}
	for _, ifc := range ifs {
		addrs := []string{}
		if as, err := ifc.Addrs(); err == nil {
			for _, a := range as {
				if ipn, ok := a.(*net.IPNet); ok {
					addrs = append(addrs, ipn.IP.String())
				}
			}
		}
		out = append(out, M{
			"name": ifc.Name, "up": ifc.Flags&net.FlagUp != 0,
			"addresses": addrs, "mac": ifc.HardwareAddr.String(),
		})
	}
	return out
}

func fullInfo() M {
	platform, system, release, version := platformInfo()
	model, logical, physical, mhz := cpuInfo()
	total, avail, swapTotal, swapUsed := memInfo()
	host, _ := os.Hostname()
	memPct := 0.0
	if total > 0 {
		memPct = round1(100 * float64(total-avail) / float64(total))
	}
	var freq any
	if mhz > 0 {
		freq = mhz
	}
	var battery any
	if b := batteryInfo(); b != nil {
		battery = b
	}
	return M{
		"hostname":      host,
		"platform":      platform,
		"system":        system,
		"release":       release,
		"version":       version,
		"machine":       machineArch(),
		"processor":     model,
		"cpu_logical":   logical,
		"cpu_physical":  physical,
		"cpu_freq_mhz":  freq,
		"cpu_percent":   round1(cpuPercent(true)),
		"mem_total":     total,
		"mem_used":      total - avail,
		"mem_percent":   memPct,
		"swap_total":    swapTotal,
		"swap_used":     swapUsed,
		"boot_time":     bootTime(),
		"disks":         diskList(),
		"network":       networkList(),
		"users":         loggedUsers(),
		"battery":       battery,
		"python":        "",
		"runtime":       runtime.Version(),
		"agent_version": Version,
		"agent_pid":     os.Getpid(),
	}
}

func round1(v float64) float64 { return float64(int64(v*10+0.5)) / 10 }

func registerSystem(a *Agent) {
	a.Method("sys.info", "sysinfo", func(s *Session, p M, _ []byte) (M, []byte, error) {
		return fullInfo(), nil, nil
	})
	a.Method("agent.ping", "", func(s *Session, p M, _ []byte) (M, []byte, error) {
		return M{"time": float64(time.Now().UnixNano()) / 1e9}, nil, nil
	})
}
'@

W 'agent-go\internal\agent\sysinfo_linux.go' @'
//go:build linux

package agent

import (
	"bytes"
	"encoding/binary"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

func readFile(p string) string {
	b, err := os.ReadFile(p)
	if err != nil {
		return ""
	}
	return string(b)
}

func osRelease() (name, version, pretty string) {
	for _, line := range strings.Split(readFile("/etc/os-release"), "\n") {
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		v = strings.Trim(v, `"`)
		switch k {
		case "NAME":
			name = v
		case "VERSION_ID":
			version = v
		case "PRETTY_NAME":
			pretty = v
		}
	}
	return
}

func utsField(f [65]int8) string {
	b := make([]byte, 0, 65)
	for _, c := range f {
		if c == 0 {
			break
		}
		b = append(b, byte(c))
	}
	return string(b)
}

func uname() (release, version, machine string) {
	var u syscall.Utsname
	if err := syscall.Uname(&u); err != nil {
		return "", "", ""
	}
	return utsField(u.Release), utsField(u.Version), utsField(u.Machine)
}

func osVersionString() string {
	_, _, pretty := osRelease()
	rel, _, _ := uname()
	if pretty != "" {
		return pretty + " (Linux " + rel + ")"
	}
	return "Linux-" + rel
}

func platformInfo() (string, string, string, string) {
	rel, ver, mach := uname()
	platform := "Linux-" + rel + "-" + mach
	if _, _, pretty := osRelease(); pretty != "" {
		platform += " (" + pretty + ")"
	}
	return platform, "Linux", rel, ver
}

func cpuInfo() (string, int, int, float64) {
	model := ""
	mhz := 0.0
	cores := map[string]bool{}
	phys, core := "", ""
	for _, line := range strings.Split(readFile("/proc/cpuinfo"), "\n") {
		k, v, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		k, v = strings.TrimSpace(k), strings.TrimSpace(v)
		switch k {
		case "model name", "Model", "Hardware":
			if model == "" {
				model = v
			}
		case "cpu MHz":
			if mhz == 0 {
				mhz, _ = strconv.ParseFloat(v, 64)
			}
		case "physical id":
			phys = v
		case "core id":
			core = v
			cores[phys+"/"+core] = true
		}
	}
	logical := countCPUs()
	physical := len(cores)
	if physical == 0 {
		physical = logical
	}
	if model == "" {
		_, _, model = uname()
	}
	return model, logical, physical, mhz
}

func countCPUs() int {
	n := 0
	for _, line := range strings.Split(readFile("/proc/stat"), "\n") {
		if strings.HasPrefix(line, "cpu") && len(line) > 3 && line[3] >= '0' && line[3] <= '9' {
			n++
		}
	}
	if n == 0 {
		n = 1
	}
	return n
}

var cpuSample struct {
	sync.Mutex
	idle, total uint64
	valid       bool
}

func readCPUTimes() (idle, total uint64) {
	line, _, _ := strings.Cut(readFile("/proc/stat"), "\n")
	fields := strings.Fields(line)
	for i, f := range fields[1:] {
		v, _ := strconv.ParseUint(f, 10, 64)
		total += v
		if i == 3 || i == 4 { // idle + iowait
			idle += v
		}
	}
	return
}

func cpuPercent(sample bool) float64 {
	cpuSample.Lock()
	defer cpuSample.Unlock()
	idle, total := readCPUTimes()
	if !cpuSample.valid && sample {
		cpuSample.Unlock()
		time.Sleep(200 * time.Millisecond)
		cpuSample.Lock()
		i2, t2 := readCPUTimes()
		cpuSample.idle, cpuSample.total, cpuSample.valid = i2, t2, true
		if t2 > total {
			return 100 * (1 - float64(i2-idle)/float64(t2-total))
		}
		return 0
	}
	pi, pt, valid := cpuSample.idle, cpuSample.total, cpuSample.valid
	cpuSample.idle, cpuSample.total, cpuSample.valid = idle, total, true
	if !valid || total <= pt {
		return 0
	}
	return 100 * (1 - float64(idle-pi)/float64(total-pt))
}

func memInfo() (total, avail, swapTotal, swapUsed uint64) {
	vals := map[string]uint64{}
	for _, line := range strings.Split(readFile("/proc/meminfo"), "\n") {
		k, v, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		f := strings.Fields(v)
		if len(f) == 0 {
			continue
		}
		n, _ := strconv.ParseUint(f[0], 10, 64)
		vals[k] = n * 1024
	}
	total = vals["MemTotal"]
	avail = vals["MemAvailable"]
	if avail == 0 {
		avail = vals["MemFree"] + vals["Buffers"] + vals["Cached"]
	}
	swapTotal = vals["SwapTotal"]
	swapUsed = swapTotal - vals["SwapFree"]
	return
}

var bootOnce struct {
	sync.Once
	t float64
}

func bootTime() float64 {
	bootOnce.Do(func() {
		for _, line := range strings.Split(readFile("/proc/stat"), "\n") {
			if strings.HasPrefix(line, "btime ") {
				v, _ := strconv.ParseFloat(strings.TrimSpace(line[6:]), 64)
				bootOnce.t = v
			}
		}
	})
	return bootOnce.t
}

func diskList() []M {
	nodev := map[string]bool{}
	for _, line := range strings.Split(readFile("/proc/filesystems"), "\n") {
		if strings.HasPrefix(line, "nodev") {
			nodev[strings.TrimSpace(line[5:])] = true
		}
	}
	out := []M{}
	seen := map[string]bool{}
	for _, line := range strings.Split(readFile("/proc/mounts"), "\n") {
		f := strings.Fields(line)
		if len(f) < 3 || nodev[f[2]] || seen[f[1]] || f[2] == "squashfs" {
			continue
		}
		mount := strings.ReplaceAll(f[1], `\040`, " ")
		var st syscall.Statfs_t
		if syscall.Statfs(mount, &st) != nil || st.Blocks == 0 {
			continue
		}
		seen[f[1]] = true
		bs := uint64(st.Bsize)
		total, free := st.Blocks*bs, st.Bavail*bs
		used := (st.Blocks - st.Bfree) * bs
		pct := 0.0
		if used+free > 0 {
			pct = round1(100 * float64(used) / float64(used+free))
		}
		out = append(out, M{"device": f[0], "mount": mount, "fstype": f[2], "total": total,
			"used": used, "free": free, "percent": pct})
	}
	return out
}

// utmp record layout on glibc (x86_64 and aarch64): 384 bytes.
func loggedUsers() []M {
	out := []M{}
	data, err := os.ReadFile("/var/run/utmp")
	if err != nil {
		return out
	}
	const size = 384
	cstr := func(b []byte) string {
		if i := bytes.IndexByte(b, 0); i >= 0 {
			b = b[:i]
		}
		return string(b)
	}
	for off := 0; off+size <= len(data); off += size {
		rec := data[off : off+size]
		if int32(binary.LittleEndian.Uint32(rec[0:4])) != 7 { // USER_PROCESS
			continue
		}
		out = append(out, M{
			"name":     cstr(rec[44:76]),
			"terminal": cstr(rec[8:40]),
			"host":     cstr(rec[76:332]),
			"started":  float64(int32(binary.LittleEndian.Uint32(rec[340:344]))),
		})
	}
	return out
}

func batteryInfo() M {
	matches, _ := filepath.Glob("/sys/class/power_supply/BAT*/capacity")
	if len(matches) == 0 {
		return nil
	}
	capa, err := strconv.ParseFloat(strings.TrimSpace(readFile(matches[0])), 64)
	if err != nil {
		return nil
	}
	status := strings.TrimSpace(readFile(filepath.Join(filepath.Dir(matches[0]), "status")))
	return M{"percent": capa, "plugged": status != "Discharging"}
}
'@

W 'agent-go\internal\agent\sysinfo_windows.go' @'
//go:build windows

package agent

import (
	"fmt"
	"os"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

type osVersionInfoEx struct {
	size                      uint32
	major, minor, build, plat uint32
	csd                       [128]uint16
	spMajor, spMinor          uint16
	suiteMask                 uint16
	productType               byte
	reserved                  byte
}

func windowsVersion() (major, minor, build uint32) {
	var v osVersionInfoEx
	v.size = uint32(unsafe.Sizeof(v))
	procRtlGetVersion.Call(uintptr(unsafe.Pointer(&v)))
	return v.major, v.minor, v.build
}

func osVersionString() string {
	major, _, build := windowsVersion()
	name := fmt.Sprint(major)
	if major == 10 && build >= 22000 {
		name = "11"
	}
	return "Windows-" + name
}

func platformInfo() (string, string, string, string) {
	major, minor, build := windowsVersion()
	release := fmt.Sprint(major)
	if major == 10 && build >= 22000 {
		release = "11"
	}
	product := regString(`SOFTWARE\Microsoft\Windows NT\CurrentVersion`, "ProductName")
	display := regString(`SOFTWARE\Microsoft\Windows NT\CurrentVersion`, "DisplayVersion")
	version := fmt.Sprintf("%d.%d.%d", major, minor, build)
	platform := fmt.Sprintf("Windows-%s-%s", release, version)
	if product != "" {
		platform += " (" + strings.TrimSpace(product+" "+display) + ")"
	}
	return platform, "Windows", release, version
}

func cpuInfo() (string, int, int, float64) {
	key := `HARDWARE\DESCRIPTION\System\CentralProcessor\0`
	model := strings.TrimSpace(regString(key, "ProcessorNameString"))
	if model == "" {
		model = os.Getenv("PROCESSOR_IDENTIFIER")
	}
	mhz := float64(regDWORD(key, "~MHz"))
	n := runtime.NumCPU()
	return model, n, n, mhz
}

var cpuSample struct {
	sync.Mutex
	idle, total uint64
	valid       bool
}

func readCPUTimes() (idle, total uint64) {
	var i, k, u syscall.Filetime
	procGetSystemTimes.Call(uintptr(unsafe.Pointer(&i)), uintptr(unsafe.Pointer(&k)), uintptr(unsafe.Pointer(&u)))
	idle = filetimeToUint64(i)
	total = filetimeToUint64(k) + filetimeToUint64(u) // kernel time includes idle time
	return
}

func cpuPercent(sample bool) float64 {
	cpuSample.Lock()
	defer cpuSample.Unlock()
	idle, total := readCPUTimes()
	if !cpuSample.valid && sample {
		time.Sleep(200 * time.Millisecond)
		i2, t2 := readCPUTimes()
		cpuSample.idle, cpuSample.total, cpuSample.valid = i2, t2, true
		if t2 > total {
			return 100 * (1 - float64(i2-idle)/float64(t2-total))
		}
		return 0
	}
	pi, pt, valid := cpuSample.idle, cpuSample.total, cpuSample.valid
	cpuSample.idle, cpuSample.total, cpuSample.valid = idle, total, true
	if !valid || total <= pt {
		return 0
	}
	return 100 * (1 - float64(idle-pi)/float64(total-pt))
}

type memoryStatusEx struct {
	length, memoryLoad                       uint32
	totalPhys, availPhys                     uint64
	totalPageFile, availPageFile             uint64
	totalVirtual, availVirtual, availExtVirt uint64
}

func memInfo() (total, avail, swapTotal, swapUsed uint64) {
	var m memoryStatusEx
	m.length = uint32(unsafe.Sizeof(m))
	procGlobalMemoryStatusEx.Call(uintptr(unsafe.Pointer(&m)))
	total, avail = m.totalPhys, m.availPhys
	if m.totalPageFile > m.totalPhys {
		swapTotal = m.totalPageFile - m.totalPhys
		usedCommit := m.totalPageFile - m.availPageFile
		usedPhys := m.totalPhys - m.availPhys
		if usedCommit > usedPhys {
			swapUsed = usedCommit - usedPhys
		}
	}
	return
}

func bootTime() float64 {
	ms, _, _ := procGetTickCount64.Call()
	return float64(time.Now().UnixMilli()-int64(ms)) / 1000
}

func diskList() []M {
	out := []M{}
	buf := make([]uint16, 512)
	n, _, _ := procGetLogicalDriveStringsW.Call(uintptr(len(buf)), uintptr(unsafe.Pointer(&buf[0])))
	for _, root := range strings.Split(syscall.UTF16ToString(nullsToSep(buf[:n])), "|") {
		if root == "" {
			continue
		}
		p := utf16Ptr(root)
		dtype, _, _ := procGetDriveTypeW.Call(uintptr(unsafe.Pointer(p)))
		if dtype == 5 || dtype == 1 { // CD-ROM / no root dir
			continue
		}
		var freeAvail, total, totalFree uint64
		r, _, _ := procGetDiskFreeSpaceExW.Call(uintptr(unsafe.Pointer(p)), uintptr(unsafe.Pointer(&freeAvail)),
			uintptr(unsafe.Pointer(&total)), uintptr(unsafe.Pointer(&totalFree)))
		if r == 0 || total == 0 {
			continue
		}
		fs := make([]uint16, 64)
		procGetVolumeInformationW.Call(uintptr(unsafe.Pointer(p)), 0, 0, 0, 0, 0,
			uintptr(unsafe.Pointer(&fs[0])), uintptr(len(fs)))
		used := total - totalFree
		out = append(out, M{"device": root, "mount": root, "fstype": syscall.UTF16ToString(fs),
			"total": total, "used": used, "free": freeAvail, "percent": round1(100 * float64(used) / float64(total))})
	}
	return out
}

// nullsToSep turns a double-NUL terminated list into a "|"-separated UTF-16 string.
func nullsToSep(b []uint16) []uint16 {
	out := make([]uint16, len(b))
	for i, c := range b {
		if c == 0 {
			out[i] = '|'
		} else {
			out[i] = c
		}
	}
	return append(out, 0)
}

func loggedUsers() []M {
	return []M{{"name": currentUser(), "terminal": "console", "host": "", "started": bootTime()}}
}

type systemPowerStatus struct {
	acLine, batteryFlag, batteryPercent, systemStatus byte
	lifeTime, fullLifeTime                            uint32
}

func batteryInfo() M {
	var s systemPowerStatus
	if r, _, _ := procGetSystemPowerStatus.Call(uintptr(unsafe.Pointer(&s))); r == 0 {
		return nil
	}
	if s.batteryFlag&128 != 0 || s.batteryPercent == 255 {
		return nil
	}
	return M{"percent": float64(s.batteryPercent), "plugged": s.acLine == 1}
}
'@

W 'agent-go\internal\agent\sysinfo_darwin.go' @'
//go:build darwin

package agent

import (
	"os/exec"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
)

func cmdOut(name string, args ...string) string {
	out, err := exec.Command(name, args...).Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

func sysctl(name string) string { return cmdOut("sysctl", "-n", name) }

func osVersionString() string {
	return "macOS " + cmdOut("sw_vers", "-productVersion")
}

func platformInfo() (string, string, string, string) {
	ver := cmdOut("sw_vers", "-productVersion")
	rel := sysctl("kern.osrelease")
	return "macOS-" + ver + "-" + machineArch(), "Darwin", rel, sysctl("kern.version")
}

func cpuInfo() (string, int, int, float64) {
	model := sysctl("machdep.cpu.brand_string")
	logical, _ := strconv.Atoi(sysctl("hw.logicalcpu"))
	physical, _ := strconv.Atoi(sysctl("hw.physicalcpu"))
	if logical == 0 {
		logical = runtime.NumCPU()
	}
	if physical == 0 {
		physical = logical
	}
	hz, _ := strconv.ParseFloat(sysctl("hw.cpufrequency"), 64)
	return model, logical, physical, hz / 1e6
}

// cpuPercent sums per-process CPU usage from ps (no cgo needed).
func cpuPercent(sample bool) float64 {
	total := 0.0
	for _, f := range strings.Fields(cmdOut("ps", "-A", "-o", "%cpu=")) {
		v, _ := strconv.ParseFloat(strings.ReplaceAll(f, ",", "."), 64)
		total += v
	}
	n := float64(runtime.NumCPU())
	if v := total / n; v < 100 {
		return v
	}
	return 100
}

var pageRe = regexp.MustCompile(`page size of (\d+) bytes`)

func memInfo() (total, avail, swapTotal, swapUsed uint64) {
	total, _ = strconv.ParseUint(sysctl("hw.memsize"), 10, 64)
	vm := cmdOut("vm_stat")
	page := uint64(4096)
	if m := pageRe.FindStringSubmatch(vm); m != nil {
		page, _ = strconv.ParseUint(m[1], 10, 64)
	}
	pages := map[string]uint64{}
	for _, line := range strings.Split(vm, "\n") {
		k, v, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		n, _ := strconv.ParseUint(strings.TrimSuffix(strings.TrimSpace(v), "."), 10, 64)
		pages[strings.TrimSpace(k)] = n
	}
	used := (pages["Pages active"] + pages["Pages wired down"] + pages["Pages occupied by compressor"]) * page
	if used < total {
		avail = total - used
	}
	// vm.swapusage: "total = 1024.00M  used = 512.00M  free = ..."
	sw := sysctl("vm.swapusage")
	parse := func(key string) uint64 {
		i := strings.Index(sw, key+" = ")
		if i < 0 {
			return 0
		}
		f := strings.Fields(sw[i+len(key)+3:])
		if len(f) == 0 {
			return 0
		}
		s := f[0]
		mult := 1.0
		switch {
		case strings.HasSuffix(s, "M"):
			mult = 1 << 20
		case strings.HasSuffix(s, "G"):
			mult = 1 << 30
		case strings.HasSuffix(s, "K"):
			mult = 1 << 10
		}
		v, _ := strconv.ParseFloat(strings.TrimRight(s, "KMG"), 64)
		return uint64(v * mult)
	}
	swapTotal, swapUsed = parse("total"), parse("used")
	return
}

var bootOnce struct {
	sync.Once
	t float64
}

var bootRe = regexp.MustCompile(`sec = (\d+)`)

func bootTime() float64 {
	bootOnce.Do(func() {
		if m := bootRe.FindStringSubmatch(sysctl("kern.boottime")); m != nil {
			bootOnce.t, _ = strconv.ParseFloat(m[1], 64)
		} else {
			bootOnce.t = float64(time.Now().Unix())
		}
	})
	return bootOnce.t
}

func diskList() []M {
	out := []M{}
	lines := strings.Split(cmdOut("df", "-k", "-P"), "\n")
	for _, line := range lines[min(1, len(lines)):] {
		f := strings.Fields(line)
		if len(f) < 6 || !strings.HasPrefix(f[0], "/dev/") {
			continue
		}
		mount := strings.Join(f[5:], " ")
		if strings.HasPrefix(mount, "/System/Volumes/") && mount != "/System/Volumes/Data" {
			continue
		}
		totalK, _ := strconv.ParseUint(f[1], 10, 64)
		usedK, _ := strconv.ParseUint(f[2], 10, 64)
		availK, _ := strconv.ParseUint(f[3], 10, 64)
		pct := 0.0
		if usedK+availK > 0 {
			pct = round1(100 * float64(usedK) / float64(usedK+availK))
		}
		out = append(out, M{"device": f[0], "mount": mount, "fstype": "apfs", "total": totalK * 1024,
			"used": usedK * 1024, "free": availK * 1024, "percent": pct})
	}
	return out
}

func loggedUsers() []M {
	out := []M{}
	for _, line := range strings.Split(cmdOut("who"), "\n") {
		f := strings.Fields(line)
		if len(f) >= 2 {
			out = append(out, M{"name": f[0], "terminal": f[1], "host": "", "started": nil})
		}
	}
	return out
}

var battRe = regexp.MustCompile(`(\d+)%`)

func batteryInfo() M {
	out := cmdOut("pmset", "-g", "batt")
	m := battRe.FindStringSubmatch(out)
	if m == nil {
		return nil
	}
	pct, _ := strconv.ParseFloat(m[1], 64)
	return M{"percent": pct, "plugged": strings.Contains(out, "AC Power")}
}
'@

W 'agent-go\internal\agent\winapi_windows.go' @'
//go:build windows

package agent

import (
	"syscall"
	"unsafe"
)

// Win32 entry points used by the agent (standard library only, no x/sys dependency).
var (
	kernel32 = syscall.NewLazyDLL("kernel32.dll")
	ntdll    = syscall.NewLazyDLL("ntdll.dll")
	psapi    = syscall.NewLazyDLL("psapi.dll")
	user32   = syscall.NewLazyDLL("user32.dll")
	gdi32    = syscall.NewLazyDLL("gdi32.dll")

	procGlobalMemoryStatusEx      = kernel32.NewProc("GlobalMemoryStatusEx")
	procGetSystemTimes            = kernel32.NewProc("GetSystemTimes")
	procGetTickCount64            = kernel32.NewProc("GetTickCount64")
	procGetLogicalDriveStringsW   = kernel32.NewProc("GetLogicalDriveStringsW")
	procGetDiskFreeSpaceExW       = kernel32.NewProc("GetDiskFreeSpaceExW")
	procGetVolumeInformationW     = kernel32.NewProc("GetVolumeInformationW")
	procGetDriveTypeW             = kernel32.NewProc("GetDriveTypeW")
	procGetSystemPowerStatus      = kernel32.NewProc("GetSystemPowerStatus")
	procQueryFullProcessImageName = kernel32.NewProc("QueryFullProcessImageNameW")
	procGetPriorityClass          = kernel32.NewProc("GetPriorityClass")
	procSetPriorityClass          = kernel32.NewProc("SetPriorityClass")
	procGetOEMCP                  = kernel32.NewProc("GetOEMCP")
	procRtlGetVersion             = ntdll.NewProc("RtlGetVersion")
	procNtSuspendProcess          = ntdll.NewProc("NtSuspendProcess")
	procNtResumeProcess           = ntdll.NewProc("NtResumeProcess")
	procGetProcessMemoryInfo      = psapi.NewProc("GetProcessMemoryInfo")
)

func utf16Ptr(s string) *uint16 {
	p, _ := syscall.UTF16PtrFromString(s)
	return p
}

// regString reads a REG_SZ value from HKEY_LOCAL_MACHINE.
func regString(path, name string) string {
	var h syscall.Handle
	if syscall.RegOpenKeyEx(syscall.HKEY_LOCAL_MACHINE, utf16Ptr(path), 0, syscall.KEY_READ, &h) != nil {
		return ""
	}
	defer syscall.RegCloseKey(h)
	var typ, n uint32
	if syscall.RegQueryValueEx(h, utf16Ptr(name), nil, &typ, nil, &n) != nil || n == 0 {
		return ""
	}
	buf := make([]uint16, n/2+1)
	if syscall.RegQueryValueEx(h, utf16Ptr(name), nil, &typ, (*byte)(unsafe.Pointer(&buf[0])), &n) != nil {
		return ""
	}
	if typ == syscall.REG_DWORD && n == 4 {
		return ""
	}
	return syscall.UTF16ToString(buf)
}

// regDWORD reads a REG_DWORD value from HKEY_LOCAL_MACHINE.
func regDWORD(path, name string) uint32 {
	var h syscall.Handle
	if syscall.RegOpenKeyEx(syscall.HKEY_LOCAL_MACHINE, utf16Ptr(path), 0, syscall.KEY_READ, &h) != nil {
		return 0
	}
	defer syscall.RegCloseKey(h)
	var typ, v uint32
	n := uint32(4)
	if syscall.RegQueryValueEx(h, utf16Ptr(name), nil, &typ, (*byte)(unsafe.Pointer(&v)), &n) != nil {
		return 0
	}
	return v
}

func filetimeToUint64(ft syscall.Filetime) uint64 {
	return uint64(ft.HighDateTime)<<32 | uint64(ft.LowDateTime)
}
'@

Write-Host "PART 7: MIT license + Go agent (1 of 2) - done" -ForegroundColor Green
