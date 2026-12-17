# ===== PART 9b: macOS backends, docs, Python agent clipboard fix =====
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
function PatchFile([string]$Path, [string]$Old, [string]$New) {
    $full = Join-Path (Get-Location) $Path
    $text = [System.IO.File]::ReadAllText($full).Replace("`r`n", "`n")
    $Old = $Old.Replace("`r`n", "`n"); $New = $New.Replace("`r`n", "`n")
    if ($text.Contains($New)) { Write-Host "already patched $Path"; return }
    if (-not $text.Contains($Old)) { throw "patch target not found in $Path - is the previous part installed?" }
    [System.IO.File]::WriteAllText($full, $text.Replace($Old, $New), (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "patched $Path"
}

W 'agent-go\internal\agent\screen_darwin_cgo.go' @'
//go:build darwin && cgo

package agent

// macOS remote desktop backend (CoreGraphics). Needs cgo, so it is only used when the agent
// is built ON a Mac:   CGO_ENABLED=1 go build ./cmd/remotecare-agent
// Cross-compiled binaries (CGO_ENABLED=0) use screen_darwin_nocgo.go (view only).
//
// Permissions (System Settings > Privacy & Security):
//   Screen Recording - to see other applications' windows
//   Accessibility    - to control mouse and keyboard

/*
#cgo CFLAGS: -mmacosx-version-min=11.0 -Wno-deprecated-declarations
#cgo LDFLAGS: -framework CoreGraphics -framework CoreFoundation -framework ApplicationServices
#include <stdlib.h>
#include <stdint.h>
#include <CoreGraphics/CoreGraphics.h>
#include <ApplicationServices/ApplicationServices.h>

typedef struct { double x, y, w, h; int primary; } rc_display;

static int rc_displays(rc_display *out, int max) {
	CGDirectDisplayID ids[32];
	uint32_t n = 0;
	if (CGGetActiveDisplayList(32, ids, &n) != kCGErrorSuccess) return -1;
	int k = 0;
	for (uint32_t i = 0; i < n && k < max; i++) {
		CGRect b = CGDisplayBounds(ids[i]);
		out[k].x = b.origin.x;
		out[k].y = b.origin.y;
		out[k].w = b.size.width;
		out[k].h = b.size.height;
		out[k].primary = CGDisplayIsMain(ids[i]) ? 1 : 0;
		k++;
	}
	return k;
}

// Returns a CGImageRef as an opaque pointer (NULL on failure).
static void *rc_capture(double x, double y, double w, double h, int *pw, int *ph) {
	CGImageRef img = CGWindowListCreateImage(CGRectMake(x, y, w, h), kCGWindowListOptionOnScreenOnly,
		kCGNullWindowID, kCGWindowImageDefault);
	if (img == NULL) return NULL;
	*pw = (int)CGImageGetWidth(img);
	*ph = (int)CGImageGetHeight(img);
	return (void *)img;
}

// Draws img into buf (w*h*4 bytes, B,G,R,X) and releases img.
static int rc_draw(void *image, void *buf, int w, int h) {
	CGImageRef img = (CGImageRef)image;
	CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
	CGContextRef ctx = CGBitmapContextCreate(buf, (size_t)w, (size_t)h, 8, (size_t)w * 4, cs,
		kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
	CGColorSpaceRelease(cs);
	if (ctx == NULL) {
		CGImageRelease(img);
		return -1;
	}
	CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), img);
	CGContextRelease(ctx);
	CGImageRelease(img);
	return 0;
}

static void rc_cursor(double *x, double *y) {
	CGEventRef e = CGEventCreate(NULL);
	if (e == NULL) return;
	CGPoint p = CGEventGetLocation(e);
	CFRelease(e);
	*x = p.x;
	*y = p.y;
}

static void rc_post(CGEventRef e, uint64_t flags) {
	if (e == NULL) return;
	CGEventSetFlags(e, (CGEventFlags)flags);
	CGEventPost(kCGHIDEventTap, e);
	CFRelease(e);
}

static void rc_mouse(int type, double x, double y, int button, int clicks, uint64_t flags) {
	CGEventRef e = CGEventCreateMouseEvent(NULL, (CGEventType)type, CGPointMake(x, y), (CGMouseButton)button);
	if (e != NULL && clicks > 0) CGEventSetIntegerValueField(e, kCGMouseEventClickState, clicks);
	rc_post(e, flags);
}

static void rc_scroll(int dy, int dx, uint64_t flags) {
	rc_post(CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitLine, 2, dy, dx), flags);
}

static void rc_key(int keycode, int down, uint64_t flags) {
	rc_post(CGEventCreateKeyboardEvent(NULL, (CGKeyCode)keycode, down ? true : false), flags);
}

static void rc_unicode(const uint16_t *s, int n, uint64_t flags) {
	for (int d = 1; d >= 0; d--) {
		CGEventRef e = CGEventCreateKeyboardEvent(NULL, 0, d ? true : false);
		if (e == NULL) return;
		CGEventKeyboardSetUnicodeString(e, (UniCharCount)n, (const UniChar *)s);
		rc_post(e, flags);
	}
}

static int rc_can_capture(int ask) {
	if (CGPreflightScreenCaptureAccess()) return 1;
	if (ask) CGRequestScreenCaptureAccess();
	return 0;
}

static int rc_can_control(int ask) {
	if (AXIsProcessTrusted()) return 1;
	if (ask) {
		const void *keys[] = { kAXTrustedCheckOptionPrompt };
		const void *vals[] = { kCFBooleanTrue };
		CFDictionaryRef opts = CFDictionaryCreate(NULL, keys, vals, 1, &kCFTypeDictionaryKeyCallBacks,
			&kCFTypeDictionaryValueCallBacks);
		AXIsProcessTrustedWithOptions(opts);
		CFRelease(opts);
	}
	return 0;
}
*/
import "C"

import (
	"errors"
	"strings"
	"sync"
	"time"
	"unicode/utf16"
	"unsafe"
)

var macAskOnce sync.Once

func screenWarning() string {
	capture, control := C.rc_can_capture(0) != 0, C.rc_can_control(0) != 0
	macAskOnce.Do(func() { // show the system permission prompts once per agent run
		C.rc_can_capture(1)
		C.rc_can_control(1)
	})
	switch {
	case !capture && !control:
		return "macOS permissions missing: enable remotecare-agent in System Settings > Privacy & Security > " +
			"Screen Recording AND Accessibility, then restart the agent."
	case !capture:
		return "macOS Screen Recording permission missing: only the desktop background is visible. Enable " +
			"remotecare-agent in System Settings > Privacy & Security > Screen Recording, then restart the agent."
	case !control:
		return "macOS Accessibility permission missing: remote control will not work. Enable remotecare-agent " +
			"in System Settings > Privacy & Security > Accessibility."
	}
	return ""
}

type macBackend struct {
	mu       sync.Mutex
	flags    uint64
	buttons  map[string]bool
	x, y     float64
	lastDown time.Time
	lastBtn  string
	lastX    float64
	lastY    float64
	clicks   int
}

func openScreenBackend() (screenBackend, error) {
	return &macBackend{buttons: map[string]bool{}}, nil
}

func (b *macBackend) Monitors() ([]monitorInfo, error) {
	var d [32]C.rc_display
	n := int(C.rc_displays(&d[0], 32))
	if n <= 0 {
		return nil, errors.New("no display found")
	}
	out := make([]monitorInfo, 0, n)
	for i := 0; i < n; i++ {
		out = append(out, monitorInfo{Left: int(d[i].x), Top: int(d[i].y), Width: int(d[i].w),
			Height: int(d[i].h), Primary: d[i].primary != 0})
	}
	return out, nil
}

func (b *macBackend) Capture(r monitorInfo, dst *frameBuf) error {
	var w, h C.int
	img := C.rc_capture(C.double(r.Left), C.double(r.Top), C.double(r.Width), C.double(r.Height), &w, &h)
	if img == nil {
		return errors.New("screen capture failed (Screen Recording permission?)")
	}
	dst.resize(int(w), int(h))
	if C.rc_draw(img, unsafe.Pointer(&dst.Pix[0]), w, h) != 0 {
		return errors.New("screen capture: cannot convert the image")
	}
	return nil
}

func (b *macBackend) CursorPos() (int, int, bool) {
	var x, y C.double
	x, y = -1e9, -1e9
	C.rc_cursor(&x, &y)
	if x == -1e9 {
		return 0, 0, false
	}
	return int(x), int(y), true
}

func (b *macBackend) ControlError() error {
	if C.rc_can_control(1) == 0 {
		return errors.New("macOS Accessibility permission is missing: enable remotecare-agent in System Settings > " +
			"Privacy & Security > Accessibility (view-only until then)")
	}
	return nil
}

func (b *macBackend) Close() {}

func (b *macBackend) pos() (float64, float64) {
	if b.x == 0 && b.y == 0 {
		if x, y, ok := b.CursorPos(); ok {
			return float64(x), float64(y)
		}
	}
	return b.x, b.y
}

// CGEventType values
const (
	cgLeftDown, cgLeftUp, cgRightDown, cgRightUp, cgMoved = 1, 2, 3, 4, 5
	cgLeftDragged, cgRightDragged                         = 6, 7
	cgOtherDown, cgOtherUp, cgOtherDragged                = 25, 26, 27
)

func (b *macBackend) MouseMove(x, y int) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.x, b.y = float64(x), float64(y)
	typ, btn := cgMoved, 0
	switch {
	case b.buttons["left"]:
		typ = cgLeftDragged
	case b.buttons["right"]:
		typ, btn = cgRightDragged, 1
	case b.buttons["middle"]:
		typ, btn = cgOtherDragged, 2
	}
	C.rc_mouse(C.int(typ), C.double(b.x), C.double(b.y), C.int(btn), 0, C.uint64_t(b.flags))
	return nil
}

func (b *macBackend) MouseButton(button string, down bool) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	x, y := b.pos()
	if down {
		// double/triple clicks need an increasing click count
		if button == b.lastBtn && time.Since(b.lastDown) < 500*time.Millisecond &&
			absF(x-b.lastX) < 5 && absF(y-b.lastY) < 5 {
			b.clicks++
		} else {
			b.clicks = 1
		}
		b.lastDown, b.lastBtn, b.lastX, b.lastY = time.Now(), button, x, y
		b.buttons[button] = true
	} else {
		delete(b.buttons, button)
	}
	var typ, btn int
	switch button {
	case "left":
		typ = map[bool]int{true: cgLeftDown, false: cgLeftUp}[down]
	case "right":
		typ, btn = map[bool]int{true: cgRightDown, false: cgRightUp}[down], 1
	default:
		typ, btn = map[bool]int{true: cgOtherDown, false: cgOtherUp}[down], 2
	}
	C.rc_mouse(C.int(typ), C.double(x), C.double(y), C.int(btn), C.int(max(1, b.clicks)), C.uint64_t(b.flags))
	return nil
}

func absF(v float64) float64 {
	if v < 0 {
		return -v
	}
	return v
}

func (b *macBackend) Scroll(dx, dy int) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	C.rc_scroll(C.int(dy), C.int(dx), C.uint64_t(b.flags))
	return nil
}

// macKeys maps protocol key names to (virtual keycode, modifier flag).
var macKeys = map[string][2]uint64{
	"alt": {0x3A, 0x80000}, "alt_l": {0x3A, 0x80000}, "alt_r": {0x3D, 0x80000}, "alt_gr": {0x3D, 0x80000},
	"backspace": {0x33, 0}, "caps_lock": {0x39, 0}, "cmd": {0x37, 0x100000}, "cmd_l": {0x37, 0x100000},
	"cmd_r": {0x36, 0x100000}, "ctrl": {0x3B, 0x40000}, "ctrl_l": {0x3B, 0x40000}, "ctrl_r": {0x3E, 0x40000},
	"delete": {0x75, 0}, "down": {0x7D, 0}, "end": {0x77, 0}, "enter": {0x24, 0}, "esc": {0x35, 0},
	"home": {0x73, 0}, "left": {0x7B, 0}, "page_down": {0x79, 0}, "page_up": {0x74, 0}, "right": {0x7C, 0},
	"shift": {0x38, 0x20000}, "shift_l": {0x38, 0x20000}, "shift_r": {0x3C, 0x20000}, "space": {0x31, 0},
	"tab": {0x30, 0}, "up": {0x7E, 0}, "insert": {0x72, 0}, "menu": {0x6E, 0}, "num_lock": {0x47, 0},
	"pause": {0x71, 0}, "print_screen": {0x69, 0}, "scroll_lock": {0x6B, 0},
	"media_volume_mute": {0x4A, 0}, "media_volume_down": {0x49, 0}, "media_volume_up": {0x48, 0},
	"f1": {0x7A, 0}, "f2": {0x78, 0}, "f3": {0x63, 0}, "f4": {0x76, 0}, "f5": {0x60, 0}, "f6": {0x61, 0},
	"f7": {0x62, 0}, "f8": {0x64, 0}, "f9": {0x65, 0}, "f10": {0x6D, 0}, "f11": {0x67, 0}, "f12": {0x6F, 0},
	"f13": {0x69, 0}, "f14": {0x6B, 0}, "f15": {0x71, 0}, "f16": {0x6A, 0}, "f17": {0x40, 0},
	"f18": {0x4F, 0}, "f19": {0x50, 0}, "f20": {0x5A, 0},
}

// macChars: US layout positions, used for shortcuts such as Cmd+C.
var macChars = map[rune]int{
	'a': 0x00, 's': 0x01, 'd': 0x02, 'f': 0x03, 'h': 0x04, 'g': 0x05, 'z': 0x06, 'x': 0x07, 'c': 0x08,
	'v': 0x09, 'b': 0x0B, 'q': 0x0C, 'w': 0x0D, 'e': 0x0E, 'r': 0x0F, 'y': 0x10, 't': 0x11, '1': 0x12,
	'2': 0x13, '3': 0x14, '4': 0x15, '6': 0x16, '5': 0x17, '=': 0x18, '9': 0x19, '7': 0x1A, '-': 0x1B,
	'8': 0x1C, '0': 0x1D, ']': 0x1E, 'o': 0x1F, 'u': 0x20, '[': 0x21, 'i': 0x22, 'p': 0x23, 'l': 0x25,
	'j': 0x26, '\'': 0x27, 'k': 0x28, ';': 0x29, '\\': 0x2A, ',': 0x2B, '/': 0x2C, 'n': 0x2D, 'm': 0x2E,
	'.': 0x2F, '`': 0x32, ' ': 0x31,
}

func (b *macBackend) Key(name string, down bool) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if k, ok := macKeys[name]; ok {
		if k[1] != 0 {
			if down {
				b.flags |= k[1]
			} else {
				b.flags &^= k[1]
			}
		}
		C.rc_key(C.int(k[0]), boolInt(down), C.uint64_t(b.flags))
		return nil
	}
	r := []rune(name)
	if len(r) != 1 {
		return errors.New("unknown key " + name)
	}
	lower := r[0]
	if lower >= 'A' && lower <= 'Z' {
		lower += 32
	}
	if code, ok := macChars[lower]; ok {
		C.rc_key(C.int(code), boolInt(down), C.uint64_t(b.flags))
		return nil
	}
	if down {
		b.typeUnits(utf16.Encode(r))
	}
	return nil
}

func boolInt(v bool) C.int {
	if v {
		return 1
	}
	return 0
}

func (b *macBackend) typeUnits(u []uint16) {
	for len(u) > 0 {
		n := min(len(u), 20) // CGEventKeyboardSetUnicodeString handles short strings only
		if n < len(u) && u[n-1] >= 0xD800 && u[n-1] < 0xDC00 {
			n-- // do not split a surrogate pair
		}
		C.rc_unicode((*C.uint16_t)(unsafe.Pointer(&u[0])), C.int(n), C.uint64_t(b.flags))
		u = u[n:]
	}
}

func (b *macBackend) Text(text string) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	var chunk []rune
	flush := func() {
		if len(chunk) > 0 {
			b.typeUnits(utf16.Encode(chunk))
			chunk = chunk[:0]
		}
	}
	for _, r := range strings.ReplaceAll(text, "\r\n", "\n") {
		switch r {
		case '\r', '\n':
			flush()
			C.rc_key(0x24, 1, C.uint64_t(b.flags))
			C.rc_key(0x24, 0, C.uint64_t(b.flags))
		case '\t':
			flush()
			C.rc_key(0x30, 1, C.uint64_t(b.flags))
			C.rc_key(0x30, 0, C.uint64_t(b.flags))
		default:
			chunk = append(chunk, r)
		}
	}
	flush()
	return nil
}
'@

W 'agent-go\internal\agent\screen_darwin_nocgo.go' @'
//go:build darwin && !cgo

package agent

// Basic macOS backend for agents cross-compiled without cgo (e.g. built on Windows):
// view only, main display, a few frames per second, using the built-in `screencapture` tool.
// Build the agent on a Mac with CGO_ENABLED=1 for the full CoreGraphics backend
// (all displays, fast capture, mouse and keyboard control) - see agent-go/README.md.

import (
	"errors"
	"image"
	"image/draw"
	"image/png"
	"os"
	"os/exec"
	"path/filepath"
)

func screenWarning() string {
	return "Basic macOS screen capture (agent built without cgo): view only, main display, low frame rate. " +
		"Build the agent on a Mac with CGO_ENABLED=1 for full remote control. The Screen Recording " +
		"permission (System Settings > Privacy & Security) is required to see application windows."
}

type macShotBackend struct {
	tmp  string
	w, h int
}

func openScreenBackend() (screenBackend, error) {
	if _, err := exec.LookPath("screencapture"); err != nil {
		return nil, errors.New("screencapture tool not found")
	}
	dir, err := os.MkdirTemp("", "rc-screen-")
	if err != nil {
		return nil, err
	}
	return &macShotBackend{tmp: filepath.Join(dir, "s.png")}, nil
}

func (b *macShotBackend) shot() (image.Image, error) {
	// -x: no sound, -m: main display only, -C: include the mouse pointer
	if out, err := exec.Command("screencapture", "-x", "-m", "-C", "-t", "png", b.tmp).CombinedOutput(); err != nil {
		return nil, errors.New("screencapture failed: " + string(out))
	}
	f, err := os.Open(b.tmp)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return png.Decode(f)
}

func (b *macShotBackend) Monitors() ([]monitorInfo, error) {
	if b.w == 0 {
		img, err := b.shot()
		if err != nil {
			return nil, err
		}
		b.w, b.h = img.Bounds().Dx(), img.Bounds().Dy()
	}
	return []monitorInfo{{Width: b.w, Height: b.h, Primary: true}}, nil
}

func (b *macShotBackend) Capture(r monitorInfo, dst *frameBuf) error {
	img, err := b.shot()
	if err != nil {
		return err
	}
	rgba, ok := img.(*image.RGBA)
	if !ok {
		rgba = image.NewRGBA(img.Bounds())
		draw.Draw(rgba, rgba.Bounds(), img, img.Bounds().Min, draw.Src)
	}
	w, h := rgba.Bounds().Dx(), rgba.Bounds().Dy()
	b.w, b.h = w, h
	dst.resize(w, h)
	for y := 0; y < h; y++ {
		src := rgba.Pix[y*rgba.Stride : y*rgba.Stride+w*4]
		out := dst.Pix[y*w*4 : (y+1)*w*4]
		for i := 0; i < len(src); i += 4 {
			out[i], out[i+1], out[i+2], out[i+3] = src[i+2], src[i+1], src[i], 0
		}
	}
	return nil
}

func (b *macShotBackend) CursorPos() (int, int, bool) { return 0, 0, false }

var errMacNoControl = errors.New("this macOS agent was built without cgo: remote control is not available " +
	"(view only). Build the agent on a Mac with CGO_ENABLED=1, or use the Python agent")

func (b *macShotBackend) ControlError() error            { return errMacNoControl }
func (b *macShotBackend) MouseMove(x, y int) error       { return errMacNoControl }
func (b *macShotBackend) MouseButton(string, bool) error { return errMacNoControl }
func (b *macShotBackend) Scroll(dx, dy int) error        { return errMacNoControl }
func (b *macShotBackend) Key(string, bool) error         { return errMacNoControl }
func (b *macShotBackend) Text(string) error              { return errMacNoControl }
func (b *macShotBackend) Close()                         { os.RemoveAll(filepath.Dir(b.tmp)) }
'@

W 'agent-go\internal\agent\clipboard_darwin.go' @'
//go:build darwin

package agent

import (
	"os"
	"os/exec"
	"strings"
)

// pbcopy/pbpaste pick the text encoding from the locale: force UTF-8 (agents started by
// launchd often have no LANG at all).
func pbEnv() []string { return append(os.Environ(), "LANG=en_US.UTF-8", "LC_ALL=en_US.UTF-8") }

func clipboardGet() (string, error) {
	cmd := exec.Command("pbpaste")
	cmd.Env = pbEnv()
	out, err := cmd.Output()
	if err != nil {
		return "", err
	}
	return strings.ToValidUTF8(string(out), "\uFFFD"), nil
}

func clipboardSet(text string) error {
	cmd := exec.Command("pbcopy")
	cmd.Env = pbEnv()
	cmd.Stdin = strings.NewReader(text)
	return cmd.Run()
}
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
'@

$o = @'
`agent.json` and command-line options as the Python agent. Processes, files, shell and system
information are complete on Windows, Linux and macOS; remote desktop is phase 2.
'@
$n = @'
`agent.json` and command-line options as the Python agent. Processes, files, shell, system
information and remote desktop (view + control, multi-monitor, clipboard) work on Windows and Linux;
on macOS remote control needs the agent to be built on a Mac (cgo), otherwise it is view only.
'@
PatchFile 'README.md' $o $n

$o = @'
    QT_QPA_PLATFORM=offscreen python tests/gui_smoke.py OUTDIR   (headless Linux, agent uses $DISPLAY)

'@
$n = @'
    QT_QPA_PLATFORM=offscreen python tests/gui_smoke.py OUTDIR   (headless Linux, agent uses $DISPLAY)
    RC_GO_AGENT=agent-go/dist/remotecare-agent.exe python tests/gui_smoke.py OUTDIR   (test the Go agent)

'@
PatchFile 'tests\gui_smoke.py' $o $n

$o = @'
agent = subprocess.Popen([sys.executable, "-m", "remotecare.agent", "--enroll", code, "--name", "test-pc"], env=env)
'@
$n = @'
agent_cmd = ([os.environ["RC_GO_AGENT"]] if os.environ.get("RC_GO_AGENT")
             else [sys.executable, "-m", "remotecare.agent"])
print("agent:", agent_cmd)
agent = subprocess.Popen(agent_cmd + ["--enroll", code, "--name", "test-pc"], env=env)
'@
PatchFile 'tests\gui_smoke.py' $o $n

$o = @'
    import mss
    with mss.mss() as s:
'@
$n = @'
    import mss
    with (mss.MSS() if hasattr(mss, "MSS") else mss.mss()) as s:
'@
PatchFile 'tests\gui_smoke.py' $o $n

W 'remotecare\agent\handlers\screen.py' @'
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
'@

Write-Host "PART 9b: macOS backends, docs, Python agent clipboard fix - done" -ForegroundColor Green