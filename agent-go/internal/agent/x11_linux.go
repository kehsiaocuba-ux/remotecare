package agent

// Minimal X11 client (standard library only): just what remote desktop needs.
//   core protocol: GetImage, QueryPointer, GetKeyboardMapping, ChangeKeyboardMapping,
//                  GetInputFocus (sync), QueryExtension
//   extensions:    XTEST FakeInput (input injection), RANDR 1.5 GetMonitors / XINERAMA (monitors)
// Authentication: MIT-MAGIC-COOKIE-1 from $XAUTHORITY or ~/.Xauthority.

import (
	"bufio"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

var le = binary.LittleEndian

type x11Conn struct {
	mu        sync.Mutex
	c         net.Conn
	r         *bufio.Reader
	seq       uint16
	root      uint32
	rootW     int
	rootH     int
	depth     byte
	bpp       int
	msbFirst  bool
	minKey    byte
	maxKey    byte
	exts      map[string]byte // extension name -> major opcode (0 = absent)
	redMask   uint32
	greenMask uint32
	blueMask  uint32
}

type xError struct {
	code  byte
	major byte
}

func (e *xError) Error() string {
	return fmt.Sprintf("X11 error %d (request %d)", e.code, e.major)
}

func pad4(n int) int { return (4 - n%4) % 4 }

// parseDisplay splits DISPLAY ("[host]:num[.screen]") into (host, number, screen).
func parseDisplay(d string) (string, int, int, error) {
	i := strings.LastIndex(d, ":")
	if i < 0 {
		return "", 0, 0, fmt.Errorf("invalid DISPLAY %q", d)
	}
	host, rest := d[:i], d[i+1:]
	scr := 0
	if j := strings.Index(rest, "."); j >= 0 {
		scr, _ = strconv.Atoi(rest[j+1:])
		rest = rest[:j]
	}
	num, err := strconv.Atoi(rest)
	if err != nil {
		return "", 0, 0, fmt.Errorf("invalid DISPLAY %q", d)
	}
	return host, num, scr, nil
}

// xauthCookie finds the MIT-MAGIC-COOKIE-1 for the display in the Xauthority file.
func xauthCookie(host string, num int) (string, []byte) {
	path := os.Getenv("XAUTHORITY")
	if path == "" {
		home, _ := os.UserHomeDir()
		path = filepath.Join(home, ".Xauthority")
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return "", nil
	}
	hostname, _ := os.Hostname()
	if host == "" || host == "unix" || host == "localhost" || host == "127.0.0.1" {
		host = hostname
	}
	want := strconv.Itoa(num)
	rd := func(b []byte) ([]byte, []byte, bool) {
		if len(b) < 2 {
			return nil, nil, false
		}
		n := int(binary.BigEndian.Uint16(b))
		if len(b) < 2+n {
			return nil, nil, false
		}
		return b[2 : 2+n], b[2+n:], true
	}
	b := data
	for len(b) >= 2 {
		family := binary.BigEndian.Uint16(b)
		var addr, number, name, cookie []byte
		var ok bool
		if addr, b, ok = rd(b[2:]); !ok {
			break
		}
		if number, b, ok = rd(b); !ok {
			break
		}
		if name, b, ok = rd(b); !ok {
			break
		}
		if cookie, b, ok = rd(b); !ok {
			break
		}
		if string(name) != "MIT-MAGIC-COOKIE-1" || (len(number) > 0 && string(number) != want) {
			continue
		}
		// 256 = FamilyLocal (address = hostname), 65535 = FamilyWild
		if family == 65535 || (family == 256 && string(addr) == host) {
			return string(name), cookie
		}
	}
	return "", nil
}

func x11Open() (*x11Conn, error) {
	disp := os.Getenv("DISPLAY")
	if disp == "" {
		if os.Getenv("WAYLAND_DISPLAY") != "" {
			return nil, errors.New("this Linux session uses Wayland without XWayland: remote desktop needs an X11 ('Xorg') session")
		}
		return nil, errors.New("no graphical display (DISPLAY is not set): the agent must run inside the user's desktop session")
	}
	host, num, scr, err := parseDisplay(disp)
	if err != nil {
		return nil, err
	}
	var c net.Conn
	if host == "" || host == "unix" {
		path := fmt.Sprintf("/tmp/.X11-unix/X%d", num)
		if c, err = net.DialTimeout("unix", path, 5*time.Second); err != nil {
			c, err = net.DialTimeout("unix", "@"+path, 5*time.Second) // abstract socket
		}
	} else {
		c, err = net.DialTimeout("tcp", net.JoinHostPort(host, strconv.Itoa(6000+num)), 5*time.Second)
	}
	if err != nil {
		return nil, fmt.Errorf("cannot connect to the X server %s: %v", disp, err)
	}
	x := &x11Conn{c: c, r: bufio.NewReaderSize(c, 1<<16), exts: map[string]byte{}}
	if err := x.setup(host, num, scr); err != nil {
		c.Close()
		return nil, err
	}
	return x, nil
}

func (x *x11Conn) setup(host string, num, scr int) error {
	authName, authData := xauthCookie(host, num)
	req := []byte{'l', 0, 11, 0, 0, 0, 0, 0, 0, 0, 0, 0}
	le.PutUint16(req[6:], uint16(len(authName)))
	le.PutUint16(req[8:], uint16(len(authData)))
	req = append(req, authName...)
	req = append(req, make([]byte, pad4(len(authName)))...)
	req = append(req, authData...)
	req = append(req, make([]byte, pad4(len(authData)))...)
	_ = x.c.SetDeadline(time.Now().Add(10 * time.Second))
	defer x.c.SetDeadline(time.Time{})
	if _, err := x.c.Write(req); err != nil {
		return err
	}
	hdr := make([]byte, 8)
	if _, err := io.ReadFull(x.r, hdr); err != nil {
		return fmt.Errorf("X11 setup: %v", err)
	}
	data := make([]byte, int(le.Uint16(hdr[6:]))*4)
	if _, err := io.ReadFull(x.r, data); err != nil {
		return fmt.Errorf("X11 setup: %v", err)
	}
	if hdr[0] != 1 {
		reason := string(data)
		if hdr[0] == 0 && int(hdr[1]) <= len(data) {
			reason = string(data[:hdr[1]])
		}
		return fmt.Errorf("the X server refused the connection (%s) - is XAUTHORITY set?", strings.TrimSpace(reason))
	}
	if len(data) < 32 {
		return errors.New("X11 setup: short reply")
	}
	vendorLen := int(le.Uint16(data[16:]))
	nRoots, nFormats := int(data[20]), int(data[21])
	x.msbFirst = data[22] == 1
	x.minKey, x.maxKey = data[26], data[27]
	off := 32 + vendorLen + pad4(vendorLen)
	type format struct{ depth, bpp byte }
	var formats []format
	for i := 0; i < nFormats && off+8 <= len(data); i++ {
		formats = append(formats, format{data[off], data[off+1]})
		off += 8
	}
	if scr >= nRoots {
		scr = 0
	}
	for i := 0; i < nRoots; i++ {
		if off+40 > len(data) {
			return errors.New("X11 setup: truncated screen list")
		}
		s := data[off:]
		root, w, h, visual, depth, nDepths := le.Uint32(s), int(le.Uint16(s[20:])), int(le.Uint16(s[22:])),
			le.Uint32(s[32:]), s[38], int(s[39])
		off += 40
		for d := 0; d < nDepths && off+8 <= len(data); d++ {
			nVis := int(le.Uint16(data[off+2:]))
			off += 8
			for v := 0; v < nVis && off+24 <= len(data); v++ {
				if i == scr && le.Uint32(data[off:]) == visual {
					x.redMask, x.greenMask, x.blueMask = le.Uint32(data[off+8:]), le.Uint32(data[off+12:]), le.Uint32(data[off+16:])
				}
				off += 24
			}
		}
		if i == scr {
			x.root, x.rootW, x.rootH, x.depth = root, w, h, depth
		}
	}
	for _, f := range formats {
		if f.depth == x.depth {
			x.bpp = int(f.bpp)
		}
	}
	if x.bpp != 32 && x.bpp != 16 {
		return fmt.Errorf("unsupported X11 pixel format (depth %d, %d bits per pixel)", x.depth, x.bpp)
	}
	return nil
}

// send writes one request (caller holds x.mu) and returns its sequence number.
func (x *x11Conn) send(req []byte) (uint16, error) {
	if len(req)%4 != 0 {
		panic("X11 request not padded")
	}
	le.PutUint16(req[2:], uint16(len(req)/4))
	x.seq++
	_ = x.c.SetWriteDeadline(time.Now().Add(10 * time.Second))
	_, err := x.c.Write(req)
	return x.seq, err
}

// reply waits for the reply to request seq, skipping events and unrelated errors.
func (x *x11Conn) reply(seq uint16) ([]byte, error) {
	_ = x.c.SetReadDeadline(time.Now().Add(15 * time.Second))
	defer x.c.SetReadDeadline(time.Time{})
	head := make([]byte, 32)
	for {
		if _, err := io.ReadFull(x.r, head); err != nil {
			return nil, err
		}
		s := le.Uint16(head[2:])
		switch {
		case head[0] == 0: // error
			if s == seq {
				return nil, &xError{code: head[1], major: head[10]}
			}
			debugf("X11 async error %d for request %d", head[1], head[10])
		case head[0] == 1: // reply
			extra := int(le.Uint32(head[4:])) * 4
			buf := make([]byte, 32+extra)
			copy(buf, head)
			if _, err := io.ReadFull(x.r, buf[32:]); err != nil {
				return nil, err
			}
			if s == seq {
				return buf, nil
			}
		case head[0]&0x7f == 35: // GenericEvent carries extra data
			if _, err := io.CopyN(io.Discard, x.r, int64(le.Uint32(head[4:]))*4); err != nil {
				return nil, err
			}
		}
	}
}

func (x *x11Conn) roundTrip(req []byte) ([]byte, error) {
	seq, err := x.send(req)
	if err != nil {
		return nil, err
	}
	return x.reply(seq)
}

// sync makes sure every previous request was processed (GetInputFocus round trip).
func (x *x11Conn) sync() error {
	_, err := x.roundTrip([]byte{43, 0, 0, 0})
	return err
}

func (x *x11Conn) extension(name string) byte {
	if op, ok := x.exts[name]; ok {
		return op
	}
	req := make([]byte, 8, 8+len(name)+3)
	req[0] = 98
	le.PutUint16(req[4:], uint16(len(name)))
	req = append(req, name...)
	req = append(req, make([]byte, pad4(len(name)))...)
	var op byte
	if r, err := x.roundTrip(req); err == nil && r[8] == 1 {
		op = r[9]
	}
	x.exts[name] = op
	return op
}

func (x *x11Conn) Close() { x.c.Close() }

// monitors via RANDR 1.5 GetMonitors, then XINERAMA, then the root window.
func (x *x11Conn) monitors() ([]monitorInfo, error) {
	x.mu.Lock()
	defer x.mu.Unlock()
	if op := x.extension("RANDR"); op != 0 {
		req := make([]byte, 12)
		req[0], req[1] = op, 0 // RRQueryVersion 1.5
		le.PutUint32(req[4:], 1)
		le.PutUint32(req[8:], 5)
		if r, err := x.roundTrip(req); err == nil && (le.Uint32(r[8:]) > 1 || le.Uint32(r[12:]) >= 5) {
			req := make([]byte, 12)
			req[0], req[1] = op, 42 // RRGetMonitors(root, get_active=true)
			le.PutUint32(req[4:], x.root)
			req[8] = 1
			if r, err := x.roundTrip(req); err == nil {
				n := int(le.Uint32(r[12:]))
				var out []monitorInfo
				off := 32
				for i := 0; i < n && off+24 <= len(r); i++ {
					m := r[off:]
					out = append(out, monitorInfo{
						Primary: m[4] != 0, Left: int(int16(le.Uint16(m[8:]))), Top: int(int16(le.Uint16(m[10:]))),
						Width: int(le.Uint16(m[12:])), Height: int(le.Uint16(m[14:]))})
					off += 24 + 4*int(le.Uint16(m[6:]))
				}
				if len(out) > 0 {
					return out, nil
				}
			}
		}
	}
	if op := x.extension("XINERAMA"); op != 0 {
		if r, err := x.roundTrip([]byte{op, 5, 0, 0}); err == nil { // XineramaQueryScreens
			n := int(le.Uint32(r[8:]))
			var out []monitorInfo
			for i := 0; i < n && 32+8*i+8 <= len(r); i++ {
				m := r[32+8*i:]
				out = append(out, monitorInfo{Primary: i == 0, Left: int(int16(le.Uint16(m))),
					Top: int(int16(le.Uint16(m[2:]))), Width: int(le.Uint16(m[4:])), Height: int(le.Uint16(m[6:]))})
			}
			if len(out) > 0 {
				return out, nil
			}
		}
	}
	return []monitorInfo{{Width: x.rootW, Height: x.rootH, Primary: true}}, nil
}

// getImage captures a root-window rectangle into dst (BGRX).
func (x *x11Conn) getImage(r monitorInfo, dst *frameBuf) error {
	// clip to the root window (GetImage fails with BadMatch outside of it)
	l, t := max(0, r.Left), max(0, r.Top)
	rr, bb := min(x.rootW, r.Left+r.Width), min(x.rootH, r.Top+r.Height)
	if rr <= l || bb <= t {
		return errors.New("monitor is outside of the X screen")
	}
	w, h := rr-l, bb-t
	dst.resize(w, h)
	// Split into strips of <= 4 MB so replies stay reasonable on huge screens.
	rowBytes := w * x.bpp / 8
	rowsPer := max(1, (4<<20)/max(1, rowBytes))
	x.mu.Lock()
	defer x.mu.Unlock()
	for y := 0; y < h; y += rowsPer {
		n := min(rowsPer, h-y)
		req := make([]byte, 20)
		req[0], req[1] = 73, 2 // GetImage, ZPixmap
		le.PutUint32(req[4:], x.root)
		le.PutUint16(req[8:], uint16(int16(l)))
		le.PutUint16(req[10:], uint16(int16(t+y)))
		le.PutUint16(req[12:], uint16(w))
		le.PutUint16(req[14:], uint16(n))
		le.PutUint32(req[16:], 0xFFFFFFFF)
		rep, err := x.roundTrip(req)
		if err != nil {
			return err
		}
		data := rep[32:]
		stride := len(data) / n
		if stride < rowBytes {
			return errors.New("X11 GetImage: short reply")
		}
		for row := 0; row < n; row++ {
			src := data[row*stride : row*stride+rowBytes]
			out := dst.Pix[(y+row)*w*4 : (y+row+1)*w*4]
			switch {
			case x.bpp == 32 && !x.msbFirst:
				copy(out, src)
			case x.bpp == 32:
				for i := 0; i < w*4; i += 4 {
					out[i], out[i+1], out[i+2], out[i+3] = src[i+3], src[i+2], src[i+1], 0
				}
			default: // 16 bpp RGB565
				for i := 0; i < w; i++ {
					var v uint16
					if x.msbFirst {
						v = binary.BigEndian.Uint16(src[i*2:])
					} else {
						v = le.Uint16(src[i*2:])
					}
					out[i*4] = byte(v&0x1f) << 3
					out[i*4+1] = byte((v>>5)&0x3f) << 2
					out[i*4+2] = byte(v>>11) << 3
					out[i*4+3] = 0
				}
			}
		}
	}
	return nil
}

func (x *x11Conn) queryPointer() (int, int, bool) {
	x.mu.Lock()
	defer x.mu.Unlock()
	req := make([]byte, 8)
	req[0] = 38
	le.PutUint32(req[4:], x.root)
	r, err := x.roundTrip(req)
	if err != nil || r[1] == 0 {
		return 0, 0, false
	}
	return int(int16(le.Uint16(r[16:]))), int(int16(le.Uint16(r[18:]))), true
}

// fakeInput sends an XTEST FakeInput: typ 2/3 key press/release, 4/5 button press/release, 6 motion.
func (x *x11Conn) fakeInput(op byte, typ, detail byte, rx, ry int) error {
	req := make([]byte, 36)
	req[0], req[1] = op, 2
	req[4], req[5] = typ, detail
	if typ == 6 {
		le.PutUint32(req[12:], x.root)
		le.PutUint16(req[24:], uint16(int16(rx)))
		le.PutUint16(req[26:], uint16(int16(ry)))
	}
	_, err := x.send(req)
	return err
}

// keyboardMapping returns keysyms per keycode (index = keycode - minKey).
func (x *x11Conn) keyboardMapping() ([][]uint32, error) {
	count := int(x.maxKey) - int(x.minKey) + 1
	req := make([]byte, 8)
	req[0] = 101
	req[4], req[5] = x.minKey, byte(count)
	r, err := x.roundTrip(req)
	if err != nil {
		return nil, err
	}
	per := int(r[1])
	out := make([][]uint32, count)
	for i := 0; i < count; i++ {
		syms := make([]uint32, per)
		for j := 0; j < per; j++ {
			if off := 32 + (i*per+j)*4; off+4 <= len(r) {
				syms[j] = le.Uint32(r[off:])
			}
		}
		out[i] = syms
	}
	return out, nil
}

// changeKeyboardMapping binds keysym to keycode (both levels) - used to type characters
// that are not on the current keyboard layout.
func (x *x11Conn) changeKeyboardMapping(keycode byte, keysym uint32) error {
	req := make([]byte, 16)
	req[0], req[1] = 100, 1
	req[4], req[5] = keycode, 2
	le.PutUint32(req[8:], keysym)
	le.PutUint32(req[12:], keysym)
	_, err := x.send(req)
	return err
}
