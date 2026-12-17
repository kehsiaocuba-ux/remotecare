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
