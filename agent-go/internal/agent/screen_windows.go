//go:build windows

package agent

// Windows remote desktop backend: GDI BitBlt capture, SendInput injection, Win32 clipboard.
// The process is made per-monitor DPI aware so capture and input use physical pixels.

import (
	"errors"
	"fmt"
	"runtime"
	"sync"
	"syscall"
	"time"
	"unicode/utf16"
	"unsafe"
)

var (
	procSetProcessDpiAwarenessContext = user32.NewProc("SetProcessDpiAwarenessContext")
	procSetProcessDPIAware            = user32.NewProc("SetProcessDPIAware")
	procEnumDisplayMonitors           = user32.NewProc("EnumDisplayMonitors")
	procGetMonitorInfoW               = user32.NewProc("GetMonitorInfoW")
	procGetDC                         = user32.NewProc("GetDC")
	procReleaseDC                     = user32.NewProc("ReleaseDC")
	procGetCursorPos                  = user32.NewProc("GetCursorPos")
	procSetCursorPos                  = user32.NewProc("SetCursorPos")
	procSendInput                     = user32.NewProc("SendInput")
	procMapVirtualKeyW                = user32.NewProc("MapVirtualKeyW")
	procVkKeyScanW                    = user32.NewProc("VkKeyScanW")
	procOpenInputDesktop              = user32.NewProc("OpenInputDesktop")
	procSetThreadDesktop              = user32.NewProc("SetThreadDesktop")
	procCloseDesktop                  = user32.NewProc("CloseDesktop")
	procOpenClipboard                 = user32.NewProc("OpenClipboard")
	procCloseClipboard                = user32.NewProc("CloseClipboard")
	procEmptyClipboard                = user32.NewProc("EmptyClipboard")
	procGetClipboardData              = user32.NewProc("GetClipboardData")
	procSetClipboardData              = user32.NewProc("SetClipboardData")
	procCreateCompatibleDC            = gdi32.NewProc("CreateCompatibleDC")
	procCreateDIBSection              = gdi32.NewProc("CreateDIBSection")
	procSelectObject                  = gdi32.NewProc("SelectObject")
	procBitBlt                        = gdi32.NewProc("BitBlt")
	procDeleteObject                  = gdi32.NewProc("DeleteObject")
	procDeleteDC                      = gdi32.NewProc("DeleteDC")
	procGdiFlush                      = gdi32.NewProc("GdiFlush")
	procGlobalAlloc                   = kernel32.NewProc("GlobalAlloc")
	procGlobalFree                    = kernel32.NewProc("GlobalFree")
	procGlobalLock                    = kernel32.NewProc("GlobalLock")
	procGlobalUnlock                  = kernel32.NewProc("GlobalUnlock")
	procSendSAS                       = syscall.NewLazyDLL("sas.dll").NewProc("SendSAS")
)

func init() {
	// DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = -4 (Windows 10 1703+), else system aware.
	if procSetProcessDpiAwarenessContext.Find() == nil {
		if r, _, _ := procSetProcessDpiAwarenessContext.Call(uintptr(^uintptr(3))); r != 0 {
			return
		}
	}
	if procSetProcessDPIAware.Find() == nil {
		procSetProcessDPIAware.Call()
	}
}

func screenWarning() string { return "" }

// osPtr turns the address of memory owned by Windows (DIB section, global memory) into a pointer.
func osPtr(addr uintptr) unsafe.Pointer { return *(*unsafe.Pointer)(unsafe.Pointer(&addr)) }

type winRect struct{ Left, Top, Right, Bottom int32 }

type monitorInfoEx struct {
	Size    uint32
	Monitor winRect
	Work    winRect
	Flags   uint32
}

var (
	enumMu   sync.Mutex
	enumList []monitorInfo
	enumCb   = syscall.NewCallback(func(hmon, hdc, rect, lparam uintptr) uintptr {
		mi := monitorInfoEx{Size: uint32(unsafe.Sizeof(monitorInfoEx{}))}
		if r, _, _ := procGetMonitorInfoW.Call(hmon, uintptr(unsafe.Pointer(&mi))); r != 0 {
			enumList = append(enumList, monitorInfo{
				Left: int(mi.Monitor.Left), Top: int(mi.Monitor.Top),
				Width:  int(mi.Monitor.Right - mi.Monitor.Left),
				Height: int(mi.Monitor.Bottom - mi.Monitor.Top), Primary: mi.Flags&1 != 0})
		}
		return 1
	})
)

type bitmapInfoHeader struct {
	Size          uint32
	Width         int32
	Height        int32
	Planes        uint16
	BitCount      uint16
	Compression   uint32
	SizeImage     uint32
	XPelsPerMeter int32
	YPelsPerMeter int32
	ClrUsed       uint32
	ClrImportant  uint32
}

type gdiBackend struct {
	memDC  uintptr
	bitmap uintptr
	bits   uintptr
	bw, bh int
}

func openScreenBackend() (screenBackend, error) { return &gdiBackend{}, nil }

func (b *gdiBackend) Monitors() ([]monitorInfo, error) {
	enumMu.Lock()
	defer enumMu.Unlock()
	enumList = nil
	procEnumDisplayMonitors.Call(0, 0, enumCb, 0)
	out := append([]monitorInfo{}, enumList...)
	if len(out) == 0 {
		return nil, errors.New("no monitor found (is the agent running in a user session?)")
	}
	return out, nil
}

// followInputDesktop attaches the capture thread to the desktop that currently receives input
// (works when the agent has the rights to, e.g. for the lock screen when running as SYSTEM).
func followInputDesktop() {
	const maximumAllowed = 0x02000000
	h, _, _ := procOpenInputDesktop.Call(0, 0, maximumAllowed)
	if h != 0 {
		procSetThreadDesktop.Call(h)
		procCloseDesktop.Call(h)
	}
}

func (b *gdiBackend) ensureBitmap(w, h int) error {
	if b.bitmap != 0 && b.bw == w && b.bh == h {
		return nil
	}
	b.freeBitmap()
	screen, _, _ := procGetDC.Call(0)
	if screen == 0 {
		return errors.New("GetDC failed")
	}
	defer procReleaseDC.Call(0, screen)
	dc, _, _ := procCreateCompatibleDC.Call(screen)
	if dc == 0 {
		return errors.New("CreateCompatibleDC failed")
	}
	var bi struct {
		Header bitmapInfoHeader
		Colors [4]byte
	}
	bi.Header = bitmapInfoHeader{Size: uint32(unsafe.Sizeof(bitmapInfoHeader{})), Width: int32(w),
		Height: -int32(h), Planes: 1, BitCount: 32} // negative height = top-down rows
	var bits uintptr
	bmp, _, _ := procCreateDIBSection.Call(dc, uintptr(unsafe.Pointer(&bi)), 0, uintptr(unsafe.Pointer(&bits)), 0, 0)
	if bmp == 0 || bits == 0 {
		procDeleteDC.Call(dc)
		return fmt.Errorf("CreateDIBSection %dx%d failed", w, h)
	}
	procSelectObject.Call(dc, bmp)
	b.memDC, b.bitmap, b.bits, b.bw, b.bh = dc, bmp, bits, w, h
	return nil
}

func (b *gdiBackend) freeBitmap() {
	if b.bitmap != 0 {
		procDeleteObject.Call(b.bitmap)
		b.bitmap = 0
	}
	if b.memDC != 0 {
		procDeleteDC.Call(b.memDC)
		b.memDC = 0
	}
}

func (b *gdiBackend) Capture(r monitorInfo, dst *frameBuf) error {
	if r.Width <= 0 || r.Height <= 0 {
		return errors.New("empty monitor rectangle")
	}
	followInputDesktop()
	if err := b.ensureBitmap(r.Width, r.Height); err != nil {
		return err
	}
	screen, _, _ := procGetDC.Call(0)
	if screen == 0 {
		return errors.New("GetDC failed (secure desktop?)")
	}
	const srcCopy, captureBlt = 0x00CC0020, 0x40000000
	ok, _, e := procBitBlt.Call(b.memDC, 0, 0, uintptr(r.Width), uintptr(r.Height), screen,
		uintptr(int32(r.Left)), uintptr(int32(r.Top)), srcCopy|captureBlt)
	procReleaseDC.Call(0, screen)
	if ok == 0 {
		return fmt.Errorf("BitBlt failed: %v (locked screen or UAC prompt?)", e)
	}
	procGdiFlush.Call()
	dst.resize(r.Width, r.Height)
	copy(dst.Pix, unsafe.Slice((*byte)(osPtr(b.bits)), r.Width*r.Height*4))
	return nil
}

func (b *gdiBackend) CursorPos() (int, int, bool) {
	var pt struct{ X, Y int32 }
	if r, _, _ := procGetCursorPos.Call(uintptr(unsafe.Pointer(&pt))); r == 0 {
		return 0, 0, false
	}
	return int(pt.X), int(pt.Y), true
}

func (b *gdiBackend) ControlError() error { return nil }

func (b *gdiBackend) Close() { b.freeBitmap() }

// ------------------------------------------------------------------------------- input

type mouseInput struct {
	Dx, Dy                 int32
	MouseData, Flags, Time uint32
	ExtraInfo              uintptr
}

type keybdInput struct {
	Vk, Scan    uint16
	Flags, Time uint32
	ExtraInfo   uintptr
}

// INPUT is a tagged union; mouseInput is its largest member.
type winInput struct {
	Type uint32
	Mi   mouseInput
}

type winKbInput struct {
	Type uint32
	Ki   keybdInput
	_    [8]byte
}

const (
	inputMouse           = 0
	inputKeyboard        = 1
	keyeventfExtendedKey = 0x0001
	keyeventfKeyUp       = 0x0002
	keyeventfUnicode     = 0x0004
	mouseeventfWheel     = 0x0800
	mouseeventfHWheel    = 0x1000
)

func init() {
	if unsafe.Sizeof(winKbInput{}) != unsafe.Sizeof(winInput{}) {
		panic("INPUT layout mismatch")
	}
}

func sendInputs(in []winInput) error {
	if len(in) == 0 {
		return nil
	}
	n, _, e := procSendInput.Call(uintptr(len(in)), uintptr(unsafe.Pointer(&in[0])), unsafe.Sizeof(in[0]))
	runtime.KeepAlive(in)
	if int(n) != len(in) {
		return fmt.Errorf("SendInput: %v (input blocked by a higher-privilege window or the secure desktop?)", e)
	}
	return nil
}

func kbInput(vk, scan uint16, flags uint32) winInput {
	k := winKbInput{Type: inputKeyboard, Ki: keybdInput{Vk: vk, Scan: scan, Flags: flags}}
	return *(*winInput)(unsafe.Pointer(&k))
}

func (b *gdiBackend) MouseMove(x, y int) error {
	followInputDesktop()
	if r, _, e := procSetCursorPos.Call(uintptr(int32(x)), uintptr(int32(y))); r == 0 {
		return fmt.Errorf("SetCursorPos: %v", e)
	}
	return nil
}

func (b *gdiBackend) MouseButton(button string, down bool) error {
	flags := map[string][2]uint32{"left": {0x0002, 0x0004}, "right": {0x0008, 0x0010}, "middle": {0x0020, 0x0040}}[button]
	f := flags[1]
	if down {
		f = flags[0]
	}
	return sendInputs([]winInput{{Type: inputMouse, Mi: mouseInput{Flags: f}}})
}

func (b *gdiBackend) Scroll(dx, dy int) error {
	var in []winInput
	if dy != 0 {
		in = append(in, winInput{Type: inputMouse, Mi: mouseInput{Flags: mouseeventfWheel, MouseData: uint32(int32(dy * 120))}})
	}
	if dx != 0 {
		in = append(in, winInput{Type: inputMouse, Mi: mouseInput{Flags: mouseeventfHWheel, MouseData: uint32(int32(dx * 120))}})
	}
	return sendInputs(in)
}

// winVK maps protocol key names to virtual-key codes; extended keys are flagged.
var winVK = func() map[string][2]uint16 {
	m := map[string][2]uint16{
		"alt": {0x12, 0}, "alt_l": {0xA4, 0}, "alt_r": {0xA5, 1}, "alt_gr": {0xA5, 1}, "backspace": {0x08, 0},
		"caps_lock": {0x14, 0}, "cmd": {0x5B, 1}, "cmd_l": {0x5B, 1}, "cmd_r": {0x5C, 1}, "ctrl": {0x11, 0},
		"ctrl_l": {0xA2, 0}, "ctrl_r": {0xA3, 1}, "delete": {0x2E, 1}, "down": {0x28, 1}, "end": {0x23, 1},
		"enter": {0x0D, 0}, "esc": {0x1B, 0}, "home": {0x24, 1}, "left": {0x25, 1}, "page_down": {0x22, 1},
		"page_up": {0x21, 1}, "right": {0x27, 1}, "shift": {0x10, 0}, "shift_l": {0xA0, 0},
		"shift_r": {0xA1, 0}, "space": {0x20, 0}, "tab": {0x09, 0}, "up": {0x26, 1}, "insert": {0x2D, 1},
		"menu": {0x5D, 1}, "num_lock": {0x90, 1}, "pause": {0x13, 0}, "print_screen": {0x2C, 1},
		"scroll_lock": {0x91, 0}, "media_play_pause": {0xB3, 1}, "media_volume_mute": {0xAD, 1},
		"media_volume_down": {0xAE, 1}, "media_volume_up": {0xAF, 1}, "media_previous": {0xB1, 1},
		"media_next": {0xB0, 1},
	}
	for i := 0; i < 20; i++ {
		m[fmt.Sprintf("f%d", i+1)] = [2]uint16{uint16(0x70 + i), 0}
	}
	return m
}()

func vkInput(vk uint16, extended, down bool) winInput {
	scan, _, _ := procMapVirtualKeyW.Call(uintptr(vk), 0) // MAPVK_VK_TO_VSC
	var flags uint32
	if extended {
		flags |= keyeventfExtendedKey
	}
	if !down {
		flags |= keyeventfKeyUp
	}
	return kbInput(vk, uint16(scan), flags)
}

func unicodeInputs(r rune) []winInput {
	var out []winInput
	for _, u := range utf16.Encode([]rune{r}) {
		out = append(out, kbInput(0, u, keyeventfUnicode), kbInput(0, u, keyeventfUnicode|keyeventfKeyUp))
	}
	return out
}

func (b *gdiBackend) Key(name string, down bool) error {
	followInputDesktop()
	if k, ok := winVK[name]; ok {
		return sendInputs([]winInput{vkInput(k[0], k[1] == 1, down)})
	}
	r := []rune(name)
	if len(r) != 1 {
		return fmt.Errorf("unknown key %q", name)
	}
	// a character key (used with modifiers, e.g. Ctrl+C): use its virtual key on the current layout
	if r[0] < 0x10000 {
		if res, _, _ := procVkKeyScanW.Call(uintptr(r[0])); int16(res) != -1 {
			return sendInputs([]winInput{vkInput(uint16(res&0xFF), false, down)})
		}
	}
	if !down {
		return nil
	}
	return sendInputs(unicodeInputs(r[0]))
}

// Text types a string layout-independently (KEYEVENTF_UNICODE); Enter/Tab as real keys.
func (b *gdiBackend) Text(text string) error {
	followInputDesktop()
	var in []winInput
	prevCR := false
	for _, r := range text {
		switch r {
		case '\r':
			in = append(in, vkInput(0x0D, false, true), vkInput(0x0D, false, false))
		case '\n':
			if !prevCR {
				in = append(in, vkInput(0x0D, false, true), vkInput(0x0D, false, false))
			}
		case '\t':
			in = append(in, vkInput(0x09, false, true), vkInput(0x09, false, false))
		default:
			in = append(in, unicodeInputs(r)...)
		}
		prevCR = r == '\r'
	}
	for len(in) > 0 { // moderate batches so long pastes do not overflow the input queue
		n := min(len(in), 200)
		if err := sendInputs(in[:n]); err != nil {
			return err
		}
		in = in[n:]
		if len(in) > 0 {
			time.Sleep(10 * time.Millisecond)
		}
	}
	return nil
}

// Combo handles Ctrl+Alt+Del, which SendInput cannot generate: SendSAS works when the agent
// runs as a service/SYSTEM (or the "Software SAS" policy allows it).
func (b *gdiBackend) Combo(keys []string) bool {
	if len(keys) == 3 && keys[0] == "ctrl" && keys[1] == "alt" && keys[2] == "delete" && procSendSAS.Find() == nil {
		procSendSAS.Call(0)
		return true
	}
	return false
}

// ---------------------------------------------------------------------------- clipboard

const cfUnicodeText = 13

func openClipboard() error {
	for i := 0; i < 20; i++ { // another application may hold the clipboard briefly
		if r, _, _ := procOpenClipboard.Call(0); r != 0 {
			return nil
		}
		time.Sleep(25 * time.Millisecond)
	}
	return errors.New("the clipboard is in use by another application")
}

func clipboardGet() (string, error) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if err := openClipboard(); err != nil {
		return "", err
	}
	defer procCloseClipboard.Call()
	h, _, _ := procGetClipboardData.Call(cfUnicodeText)
	if h == 0 {
		return "", nil // empty or not text
	}
	p, _, _ := procGlobalLock.Call(h)
	if p == 0 {
		return "", errors.New("GlobalLock failed")
	}
	defer procGlobalUnlock.Call(h)
	var u []uint16
	for i := uintptr(0); ; i += 2 {
		c := *(*uint16)(osPtr(p + i))
		if c == 0 {
			break
		}
		u = append(u, c)
	}
	return string(utf16.Decode(u)), nil
}

func clipboardSet(text string) error {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	u := utf16.Encode([]rune(text))
	u = append(u, 0)
	if err := openClipboard(); err != nil {
		return err
	}
	defer procCloseClipboard.Call()
	procEmptyClipboard.Call()
	const gmemMoveable = 0x0002
	h, _, _ := procGlobalAlloc.Call(gmemMoveable, uintptr(len(u)*2))
	if h == 0 {
		return errors.New("GlobalAlloc failed")
	}
	p, _, _ := procGlobalLock.Call(h)
	if p == 0 {
		procGlobalFree.Call(h)
		return errors.New("GlobalLock failed")
	}
	copy(unsafe.Slice((*uint16)(osPtr(p)), len(u)), u)
	procGlobalUnlock.Call(h)
	if r, _, e := procSetClipboardData.Call(cfUnicodeText, h); r == 0 {
		procGlobalFree.Call(h)
		return fmt.Errorf("SetClipboardData: %v", e)
	}
	return nil
}
