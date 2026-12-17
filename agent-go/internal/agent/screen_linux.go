package agent

// Linux remote desktop backend: pure-Go X11 client (x11_linux.go) + XTEST for input.
// Works on Xorg sessions and (for X11 apps only) on XWayland.

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"
)

func screenWarning() string {
	if os.Getenv("XDG_SESSION_TYPE") == "wayland" {
		return "This Linux session uses Wayland: screen capture/control only works for X11 apps " +
			"(XWayland). Log in with an 'Xorg' session for full remote desktop support."
	}
	return ""
}

type x11Backend struct {
	x       *x11Conn
	xtest   byte
	inMu    sync.Mutex // input state below
	keymap  [][]uint32
	spare   []byte
	nextSp  int
	bound   map[uint32]byte // keysym -> spare keycode we bound it to
	pressed map[byte]bool
}

func openScreenBackend() (screenBackend, error) {
	x, err := x11Open()
	if err != nil {
		return nil, err
	}
	x.mu.Lock()
	op := x.extension("XTEST")
	x.mu.Unlock()
	return &x11Backend{x: x, xtest: op, bound: map[uint32]byte{}, pressed: map[byte]bool{}}, nil
}

func (b *x11Backend) Monitors() ([]monitorInfo, error) { return b.x.monitors() }

func (b *x11Backend) Capture(r monitorInfo, dst *frameBuf) error { return b.x.getImage(r, dst) }

func (b *x11Backend) CursorPos() (int, int, bool) { return b.x.queryPointer() }

func (b *x11Backend) ControlError() error {
	if b.xtest == 0 {
		return errors.New("the X server has no XTEST extension: remote control is not possible (view only)")
	}
	return nil
}

func (b *x11Backend) Close() { b.x.Close() }

func (b *x11Backend) fake(typ, detail byte, x, y int) error {
	if b.xtest == 0 {
		return b.ControlError()
	}
	b.x.mu.Lock()
	defer b.x.mu.Unlock()
	return b.x.fakeInput(b.xtest, typ, detail, x, y)
}

func (b *x11Backend) MouseMove(x, y int) error { return b.fake(6, 0, x, y) }

func (b *x11Backend) MouseButton(button string, down bool) error {
	n := map[string]byte{"left": 1, "middle": 2, "right": 3}[button]
	typ := byte(5)
	if down {
		typ = 4
	}
	return b.fake(typ, n, 0, 0)
}

func (b *x11Backend) Scroll(dx, dy int) error {
	click := func(btn byte, n int) error {
		for i := 0; i < n; i++ {
			if err := b.fake(4, btn, 0, 0); err != nil {
				return err
			}
			if err := b.fake(5, btn, 0, 0); err != nil {
				return err
			}
		}
		return nil
	}
	// X11 convention: 4 = up, 5 = down, 6 = left, 7 = right (positive dy = up, like pynput)
	if dy > 0 {
		if err := click(4, dy); err != nil {
			return err
		}
	} else if dy < 0 {
		if err := click(5, -dy); err != nil {
			return err
		}
	}
	if dx > 0 {
		return click(7, dx)
	} else if dx < 0 {
		return click(6, -dx)
	}
	return nil
}

// x11Keysyms maps protocol key names to X keysyms.
var x11Keysyms = func() map[string]uint32 {
	m := map[string]uint32{
		"alt": 0xffe9, "alt_l": 0xffe9, "alt_r": 0xffea, "alt_gr": 0xfe03, "backspace": 0xff08,
		"caps_lock": 0xffe5, "cmd": 0xffeb, "cmd_l": 0xffeb, "cmd_r": 0xffec, "ctrl": 0xffe3, "ctrl_l": 0xffe3,
		"ctrl_r": 0xffe4, "delete": 0xffff, "down": 0xff54, "end": 0xff57, "enter": 0xff0d, "esc": 0xff1b,
		"home": 0xff50, "left": 0xff51, "page_down": 0xff56, "page_up": 0xff55, "right": 0xff53,
		"shift": 0xffe1, "shift_l": 0xffe1, "shift_r": 0xffe2, "space": 0x20, "tab": 0xff09, "up": 0xff52,
		"insert": 0xff63, "menu": 0xff67, "num_lock": 0xff7f, "pause": 0xff13, "print_screen": 0xff61,
		"scroll_lock": 0xff14, "media_play_pause": 0x1008ff14, "media_volume_mute": 0x1008ff12,
		"media_volume_down": 0x1008ff11, "media_volume_up": 0x1008ff13, "media_previous": 0x1008ff16,
		"media_next": 0x1008ff17,
	}
	for i := 0; i < 20; i++ {
		m[fmt.Sprintf("f%d", i+1)] = 0xffbe + uint32(i)
	}
	return m
}()

func runeKeysym(r rune) uint32 {
	switch {
	case r == '\n' || r == '\r':
		return 0xff0d
	case r == '\t':
		return 0xff09
	case r == '\b':
		return 0xff08
	case (r >= 0x20 && r <= 0x7e) || (r >= 0xa0 && r <= 0xff):
		return uint32(r)
	}
	return 0x01000000 | uint32(r)
}

// lookup finds the keycode producing keysym; shift=true if it is on the shifted level.
// Caller holds b.inMu.
func (b *x11Backend) lookup(sym uint32) (byte, bool, error) {
	if b.keymap == nil {
		b.x.mu.Lock()
		km, err := b.x.keyboardMapping()
		b.x.mu.Unlock()
		if err != nil {
			return 0, false, err
		}
		b.keymap = km
		for i := len(km) - 1; i >= 0; i-- { // unused keycodes, highest first
			empty := true
			for _, s := range km[i] {
				empty = empty && s == 0
			}
			if empty {
				b.spare = append(b.spare, b.x.minKey+byte(i))
			}
		}
	}
	for level := 0; level < 2; level++ {
		for i, syms := range b.keymap {
			if len(syms) > level && syms[level] == sym {
				return b.x.minKey + byte(i), level == 1, nil
			}
		}
	}
	if sym >= 'A' && sym <= 'Z' { // letters are often listed only in lower case
		for i, syms := range b.keymap {
			if len(syms) > 0 && syms[0] == sym+32 {
				return b.x.minKey + byte(i), true, nil
			}
		}
	}
	if code, ok := b.bound[sym]; ok {
		return code, false, nil
	}
	// not on the keyboard layout: temporarily bind it to an unused keycode
	if len(b.spare) == 0 {
		return 0, false, fmt.Errorf("keysym 0x%x is not on the keyboard layout", sym)
	}
	code := b.spare[b.nextSp%len(b.spare)]
	b.nextSp++
	for s, c := range b.bound {
		if c == code {
			delete(b.bound, s)
		}
	}
	b.x.mu.Lock()
	err := b.x.changeKeyboardMapping(code, sym)
	if err == nil {
		err = b.x.sync()
	}
	b.x.mu.Unlock()
	if err != nil {
		return 0, false, err
	}
	b.bound[sym] = code
	time.Sleep(20 * time.Millisecond) // give clients time to process MappingNotify
	return code, false, nil
}

func (b *x11Backend) keyEvent(code byte, down bool) error {
	typ := byte(3)
	if down {
		typ = 2
		b.pressed[code] = true
	} else {
		delete(b.pressed, code)
	}
	return b.fake(typ, code, 0, 0)
}

func (b *x11Backend) Key(name string, down bool) error {
	b.inMu.Lock()
	defer b.inMu.Unlock()
	sym, ok := x11Keysyms[name]
	if !ok {
		r := []rune(name)
		if len(r) != 1 {
			return fmt.Errorf("unknown key %q", name)
		}
		sym = runeKeysym(r[0])
	}
	code, _, err := b.lookup(sym)
	if err != nil {
		return err
	}
	return b.keyEvent(code, down)
}

func (b *x11Backend) Text(text string) error {
	b.inMu.Lock()
	defer b.inMu.Unlock()
	text = strings.ReplaceAll(text, "\r\n", "\n")
	var shiftCode byte
	for _, r := range text {
		code, shift, err := b.lookup(runeKeysym(r))
		if err != nil {
			return err
		}
		if shift && shiftCode == 0 {
			if shiftCode, _, err = b.lookup(0xffe1); err != nil {
				return err
			}
		}
		if shift {
			_ = b.keyEvent(shiftCode, true)
		}
		_ = b.keyEvent(code, true)
		_ = b.keyEvent(code, false)
		if shift {
			_ = b.keyEvent(shiftCode, false)
		}
	}
	b.x.mu.Lock()
	defer b.x.mu.Unlock()
	return b.x.sync()
}

// ---------------------------------------------------------------------------- clipboard

func clipboardGet() (string, error) {
	for _, c := range [][]string{{"wl-paste", "-n"}, {"xclip", "-selection", "clipboard", "-o"}, {"xsel", "-b", "-o"}} {
		if _, err := exec.LookPath(c[0]); err != nil {
			continue
		}
		cmd := exec.Command(c[0], c[1:]...)
		var out bytes.Buffer
		cmd.Stdout = &out
		if err := runTimeout(cmd, 5*time.Second); err == nil {
			return strings.ToValidUTF8(out.String(), "\uFFFD"), nil
		}
	}
	return "", errors.New("no clipboard tool available (install xclip, xsel or wl-clipboard)")
}

func clipboardSet(text string) error {
	for _, c := range [][]string{{"wl-copy"}, {"xclip", "-selection", "clipboard"}, {"xsel", "-b", "-i"}} {
		if _, err := exec.LookPath(c[0]); err != nil {
			continue
		}
		// xclip/xsel fork a daemon that owns the selection: do not capture its output
		cmd := exec.Command(c[0], c[1:]...)
		cmd.Stdin = strings.NewReader(text)
		if err := runTimeout(cmd, 5*time.Second); err == nil {
			return nil
		}
	}
	return errors.New("no clipboard tool available (install xclip, xsel or wl-clipboard)")
}

func runTimeout(cmd *exec.Cmd, d time.Duration) error {
	if err := cmd.Start(); err != nil {
		return err
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		return err
	case <-time.After(d):
		_ = cmd.Process.Kill()
		return errors.New("timeout")
	}
}
