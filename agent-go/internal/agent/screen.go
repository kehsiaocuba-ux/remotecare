package agent

// Remote desktop: screen streaming (view) and input injection (control).
//
// Same wire behaviour as the Python agent (remotecare/agent/handlers/screen.py):
//   * a frame identical to the previous one is not sent at all;
//   * otherwise the frame is diffed against the previous one in 64-pixel bands and only the
//     changed rectangles (aligned to 8 px) are JPEG-encoded ("dirty rects");
//   * at most maxInflight frames may be un-acknowledged by the console, so a slow link lowers
//     the frame rate instead of building up latency.
//
// The Go agent additionally encodes big rectangles as several horizontal strips in parallel
// (one goroutine per CPU core), which keeps full-HD key frames fast.
//
// Per-OS backends (screen_<os>.go) implement screenBackend.

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"image"
	"image/jpeg"
	"log"
	"runtime"
	"sort"
	"sync"
	"sync/atomic"
	"time"
)

const (
	maxInflight = 2
	dirtyBand   = 64
)

// monitorInfo is a monitor rectangle in the OS input coordinate space.
type monitorInfo struct {
	Left, Top, Width, Height int
	Primary                  bool
}

// frameBuf is a captured image: 4 bytes per pixel, B,G,R,X order, stride W*4.
type frameBuf struct {
	W, H int
	Pix  []byte
}

func (f *frameBuf) resize(w, h int) {
	f.W, f.H = w, h
	if n := w * h * 4; cap(f.Pix) >= n {
		f.Pix = f.Pix[:n]
	} else {
		f.Pix = make([]byte, n)
	}
}

// screenBackend captures the screen and injects input on one platform.
type screenBackend interface {
	// Monitors returns the physical monitors.
	Monitors() ([]monitorInfo, error)
	// Capture grabs the rectangle (OS input coordinates) into dst; the captured image may be
	// larger than the rectangle (macOS Retina: pixels vs. points).
	Capture(r monitorInfo, dst *frameBuf) error
	// CursorPos returns the mouse position in OS input coordinates.
	CursorPos() (x, y int, ok bool)
	// ControlError is nil when input injection is available.
	ControlError() error
	MouseMove(x, y int) error
	MouseButton(button string, down bool) error
	Scroll(dx, dy int) error
	Key(name string, down bool) error
	Text(text string) error
	Close()
}

// allMonitors returns [virtual bounding box, monitor 1, monitor 2, ...] like mss (primary first).
func allMonitors(be screenBackend) ([]monitorInfo, error) {
	mons, err := be.Monitors()
	if err != nil {
		return nil, err
	}
	if len(mons) == 0 {
		return nil, errors.New("no monitor found")
	}
	sort.SliceStable(mons, func(i, j int) bool { return mons[i].Primary && !mons[j].Primary })
	l, t, r, b := mons[0].Left, mons[0].Top, mons[0].Left+mons[0].Width, mons[0].Top+mons[0].Height
	for _, m := range mons[1:] {
		l, t = min(l, m.Left), min(t, m.Top)
		r, b = max(r, m.Left+m.Width), max(b, m.Top+m.Height)
	}
	return append([]monitorInfo{{Left: l, Top: t, Width: r - l, Height: b - t}}, mons...), nil
}

func monitorList(be screenBackend) (M, error) {
	mons, err := allMonitors(be)
	if err != nil {
		return nil, err
	}
	out := make([]any, 0, len(mons))
	for i, m := range mons {
		label := "All monitors"
		if i > 0 {
			label = fmt.Sprintf("Monitor %d (%dx%d)", i, m.Width, m.Height)
		}
		out = append(out, M{"index": i, "left": m.Left, "top": m.Top, "width": m.Width, "height": m.Height,
			"label": label})
	}
	return M{"monitors": out, "warning": nilIfEmpty(screenWarning())}, nil
}

func nilIfEmpty(s string) any {
	if s == "" {
		return nil
	}
	return s
}

type screenSession struct {
	id      string
	s       *Session
	be      screenBackend
	control atomic.Bool
	closed  atomic.Bool

	cfgMu   sync.Mutex
	monitor int
	fps     float64
	quality int
	scale   float64
	reGeom  bool // re-read the monitor list before the next capture

	forceKey atomic.Bool
	inflight atomic.Int32
	ackCh    chan struct{}
	stopCh   chan struct{}
	inputCh  chan func()

	geomMu sync.Mutex
	geom   monitorInfo
	valid  bool

	// capture goroutine only
	seq        int64
	raw        frameBuf
	cur, prev  frameBuf
	havePrev   bool
	lastCursor any

	// input goroutine only
	pressedKeys    map[string]bool
	pressedButtons map[string]bool
}

func newScreenSession(s *Session, be screenBackend, p M, control bool) *screenSession {
	ss := &screenSession{
		id: newID(), s: s, be: be,
		monitor: 1, fps: 15, quality: 70, scale: 1,
		ackCh: make(chan struct{}, 16), stopCh: make(chan struct{}), inputCh: make(chan func(), 512),
		pressedKeys: map[string]bool{}, pressedButtons: map[string]bool{}, reGeom: true,
	}
	ss.control.Store(control)
	ss.configure(p)
	return ss
}

func (ss *screenSession) configure(p M) {
	ss.cfgMu.Lock()
	if pHas(p, "fps") {
		ss.fps = clampF(pFloat(p, "fps", 15), 0.5, 60)
	}
	if pHas(p, "quality") {
		ss.quality = int(clampF(float64(pInt(p, "quality", 70)), 5, 95))
	}
	if pHas(p, "scale") {
		ss.scale = clampF(pFloat(p, "scale", 1), 0.1, 1)
	}
	if pHas(p, "monitor") {
		ss.monitor = int(pInt(p, "monitor", 1))
		ss.reGeom = true
	}
	ss.cfgMu.Unlock()
	ss.forceKey.Store(true)
}

func clampF(v, lo, hi float64) float64 { return max(lo, min(hi, v)) }

func (ss *screenSession) start() {
	go ss.inputLoop()
	go ss.captureLoop()
}

func (ss *screenSession) captureLoop() {
	// Fixed OS thread, never unlocked: on Windows the thread may be attached to another desktop
	// (UAC prompt, lock screen), so Go must discard it when the goroutine ends.
	runtime.LockOSThread()
	defer ss.Close()
	failures, good := 0, false
	for !ss.closed.Load() {
		t0 := time.Now()
		if ss.inflight.Load() >= maxInflight {
			select {
			case <-ss.ackCh:
			case <-ss.stopCh:
				return
			case <-time.After(3 * time.Second):
				ss.inflight.Store(0) // console stalled; resync with a key frame
				ss.forceKey.Store(true)
			}
			continue
		}
		hdr, payload, err := ss.grab()
		if ss.closed.Load() {
			return
		}
		if err != nil {
			failures++
			debugf("screen capture failed: %v", err)
			// A locked workstation / UAC prompt (secure desktop) makes capture fail for a while:
			// keep trying. Give up only if capture never worked at all.
			if !good && failures >= 10 {
				_ = ss.s.SendEvent("screen.stopped", M{"session": ss.id, "reason": err.Error()}, nil)
				return
			}
			ss.cfgMu.Lock()
			ss.reGeom = true
			ss.cfgMu.Unlock()
			ss.sleep(500 * time.Millisecond)
			continue
		}
		failures, good = 0, true
		if hdr != nil {
			ss.seq++
			hdr["session"], hdr["seq"] = ss.id, ss.seq
			if ss.s.SendEvent("screen.frame", hdr, payload) != nil {
				return
			}
			if len(payload) > 0 {
				ss.inflight.Add(1)
			}
		}
		ss.cfgMu.Lock()
		fps := ss.fps
		ss.cfgMu.Unlock()
		delay := time.Duration(float64(time.Second)/max(fps, 0.5)) - time.Since(t0)
		ss.sleep(max(delay, time.Millisecond))
	}
}

func (ss *screenSession) sleep(d time.Duration) {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ss.stopCh:
	case <-t.C:
	}
}

// grab captures one frame and returns (header, payload); (nil, nil, nil) means "nothing new".
func (ss *screenSession) grab() (M, []byte, error) {
	ss.cfgMu.Lock()
	monIdx, scale, quality, reGeom := ss.monitor, ss.scale, ss.quality, ss.reGeom
	ss.reGeom = false
	ss.cfgMu.Unlock()

	ss.geomMu.Lock()
	geom, valid := ss.geom, ss.valid
	ss.geomMu.Unlock()
	if reGeom || !valid {
		mons, err := allMonitors(ss.be)
		if err != nil {
			return nil, nil, err
		}
		if monIdx < 0 || monIdx >= len(mons) {
			monIdx = 0
			if len(mons) > 1 {
				monIdx = 1
			}
		}
		geom = mons[monIdx]
		ss.geomMu.Lock()
		ss.geom, ss.valid = geom, true
		ss.geomMu.Unlock()
	}
	if err := ss.be.Capture(geom, &ss.raw); err != nil {
		return nil, nil, err
	}
	cursor := ss.cursor(geom)
	key := ss.forceKey.Load()

	// scale (box filter) into ss.cur; the previous frame is kept in ss.prev
	ss.prev, ss.cur = ss.cur, ss.prev
	if scale < 0.999 {
		downscale(&ss.raw, &ss.cur, max(1, int(float64(ss.raw.W)*scale)), max(1, int(float64(ss.raw.H)*scale)))
	} else {
		ss.cur.resize(ss.raw.W, ss.raw.H)
		copy(ss.cur.Pix, ss.raw.Pix)
	}
	w, h := ss.cur.W, ss.cur.H
	var rects [][4]int
	if key || !ss.havePrev || ss.prev.W != w || ss.prev.H != h {
		key = true
		rects = [][4]int{{0, 0, w, h}}
	} else {
		if bytes.Equal(ss.cur.Pix, ss.prev.Pix) {
			if !sameCursor(cursor, ss.lastCursor) {
				ss.lastCursor = cursor
				return M{"cursor": cursor, "rects": []any{}}, nil, nil
			}
			return nil, nil, nil
		}
		rects = dirtyRects(ss.prev.Pix, ss.cur.Pix, w, h)
		if len(rects) == 0 {
			ss.lastCursor = cursor
			return M{"cursor": cursor, "rects": []any{}}, nil, nil
		}
	}
	ss.havePrev = true
	ss.forceKey.Store(false)
	ss.lastCursor = cursor
	meta, payload, err := encodeRects(&ss.cur, rects, quality)
	if err != nil {
		return nil, nil, err
	}
	return M{"w": w, "h": h, "rects": meta, "key": key, "cursor": cursor}, payload, nil
}

// cursor returns [nx, ny] (0..1 within the captured monitor) or nil.
func (ss *screenSession) cursor(g monitorInfo) any {
	x, y, ok := ss.be.CursorPos()
	if !ok || g.Width <= 0 || g.Height <= 0 {
		return nil
	}
	nx := float64(x-g.Left) / float64(g.Width)
	ny := float64(y-g.Top) / float64(g.Height)
	if nx < 0 || nx > 1 || ny < 0 || ny > 1 {
		return nil
	}
	return []float64{round5(nx), round5(ny)}
}

func round5(v float64) float64 { return float64(int64(v*100000+0.5)) / 100000 }

func sameCursor(a, b any) bool {
	fa, _ := a.([]float64)
	fb, _ := b.([]float64)
	if fa == nil || fb == nil {
		return fa == nil && fb == nil
	}
	return fa[0] == fb[0] && fa[1] == fb[1]
}

// dirtyRects returns the changed areas [x0, y0, x1, y1) between two frames of equal size.
func dirtyRects(prev, cur []byte, w, h int) [][4]int {
	stride := w * 4
	var out [][4]int
	var open *[4]int
	for y0 := 0; y0 < h; y0 += dirtyBand {
		y1 := min(h, y0+dirtyBand)
		minX, maxX, minY, maxY := w, -1, -1, -1
		for y := y0; y < y1; y++ {
			a, b := prev[y*stride:(y+1)*stride], cur[y*stride:(y+1)*stride]
			if bytes.Equal(a, b) {
				continue
			}
			l, r := firstDiff(a, b)/4, lastDiff(a, b)/4
			minX, maxX = min(minX, l), max(maxX, r)
			if minY < 0 {
				minY = y
			}
			maxY = y
		}
		if maxX >= 0 {
			r := [4]int{minX, minY, maxX + 1, maxY + 1}
			if open != nil && open[3] >= y0 { // touches the previous band -> merge
				open = &[4]int{min(open[0], r[0]), open[1], max(open[2], r[2]), r[3]}
			} else {
				if open != nil {
					out = append(out, *open)
				}
				open = &r
			}
		} else if open != nil {
			out = append(out, *open)
			open = nil
		}
	}
	if open != nil {
		out = append(out, *open)
	}
	for i, r := range out { // align to 8 px (JPEG blocks) to avoid seams
		out[i] = [4]int{r[0] - r[0]%8, r[1] - r[1]%8, min(w, (r[2]+7)/8*8), min(h, (r[3]+7)/8*8)}
	}
	return out
}

func firstDiff(a, b []byte) int {
	i := 0
	for ; i+8 <= len(a); i += 8 {
		if binary.LittleEndian.Uint64(a[i:]) != binary.LittleEndian.Uint64(b[i:]) {
			break
		}
	}
	for ; i < len(a); i++ {
		if a[i] != b[i] {
			return i
		}
	}
	return len(a) - 1
}

func lastDiff(a, b []byte) int {
	i := len(a)
	for ; i >= 8; i -= 8 {
		if binary.LittleEndian.Uint64(a[i-8:]) != binary.LittleEndian.Uint64(b[i-8:]) {
			break
		}
	}
	for i--; i >= 0; i-- {
		if a[i] != b[i] {
			return i
		}
	}
	return 0
}

// downscale resizes src into dst with a box filter (good quality for text when shrinking).
func downscale(src, dst *frameBuf, w, h int) {
	dst.resize(w, h)
	xs := make([]int, w+1)
	for x := 0; x <= w; x++ {
		xs[x] = x * src.W / w
	}
	ss := src.W * 4
	parallelRows(h, func(yA, yB int) {
		for y := yA; y < yB; y++ {
			sy0, sy1 := y*src.H/h, (y+1)*src.H/h
			if sy1 <= sy0 {
				sy1 = sy0 + 1
			}
			drow := dst.Pix[y*w*4:]
			for x := 0; x < w; x++ {
				sx0, sx1 := xs[x], xs[x+1]
				if sx1 <= sx0 {
					sx1 = sx0 + 1
				}
				var b, g, r, n uint32
				for sy := sy0; sy < sy1; sy++ {
					row := src.Pix[sy*ss+sx0*4 : sy*ss+sx1*4]
					for i := 0; i+3 < len(row); i += 4 {
						b += uint32(row[i])
						g += uint32(row[i+1])
						r += uint32(row[i+2])
						n++
					}
				}
				d := drow[x*4 : x*4+4]
				d[0], d[1], d[2], d[3] = byte(b/n), byte(g/n), byte(r/n), 0
			}
		}
	})
}

// parallelRows splits [0,h) between the CPU cores.
func parallelRows(h int, fn func(a, b int)) {
	n := min(runtime.NumCPU(), 8, max(1, h/32))
	if n <= 1 {
		fn(0, h)
		return
	}
	var wg sync.WaitGroup
	step := (h + n - 1) / n
	for a := 0; a < h; a += step {
		wg.Add(1)
		go func(a, b int) {
			defer wg.Done()
			fn(a, b)
		}(a, min(h, a+step))
	}
	wg.Wait()
}

// encodeRects JPEG-encodes the rectangles (big ones split into strips, in parallel) and
// returns the protocol metadata [[x, y, w, h, nbytes], ...] plus the concatenated JPEGs.
func encodeRects(f *frameBuf, rects [][4]int, quality int) ([]any, []byte, error) {
	var jobs [][4]int
	cores := min(runtime.NumCPU(), 8)
	for _, r := range rects {
		rw, rh := r[2]-r[0], r[3]-r[1]
		parts := 1
		if cores > 1 && rw*rh >= 256*256 && rh >= 64 {
			parts = min(cores, rh/32)
		}
		step := ((rh+parts-1)/parts + 15) / 16 * 16 // strips aligned to 16 rows (JPEG MCU)
		for y := r[1]; y < r[3]; y += step {
			jobs = append(jobs, [4]int{r[0], y, r[2], min(r[3], y+step)})
		}
	}
	outs := make([][]byte, len(jobs))
	errs := make([]error, len(jobs))
	sem := make(chan struct{}, max(1, cores))
	var wg sync.WaitGroup
	for i, j := range jobs {
		wg.Add(1)
		sem <- struct{}{}
		go func(i int, j [4]int) {
			defer func() { <-sem; wg.Done() }()
			outs[i], errs[i] = encodeJPEG(f, j, quality)
		}(i, j)
	}
	wg.Wait()
	meta := make([]any, 0, len(jobs))
	var payload []byte
	for i, j := range jobs {
		if errs[i] != nil {
			return nil, nil, errs[i]
		}
		meta = append(meta, []int{j[0], j[1], j[2] - j[0], j[3] - j[1], len(outs[i])})
		payload = append(payload, outs[i]...)
	}
	return meta, payload, nil
}

func encodeJPEG(f *frameBuf, r [4]int, quality int) ([]byte, error) {
	w, h := r[2]-r[0], r[3]-r[1]
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		src := f.Pix[((r[1]+y)*f.W+r[0])*4 : ((r[1]+y)*f.W+r[2])*4]
		dst := img.Pix[y*img.Stride : y*img.Stride+w*4]
		for i := 0; i < len(src); i += 4 {
			dst[i], dst[i+1], dst[i+2], dst[i+3] = src[i+2], src[i+1], src[i], 0xFF
		}
	}
	var buf bytes.Buffer
	buf.Grow(w * h / 4)
	if err := jpeg.Encode(&buf, img, &jpeg.Options{Quality: quality}); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

func (ss *screenSession) ack() {
	if ss.inflight.Add(-1) < 0 {
		ss.inflight.Store(0)
	}
	select {
	case ss.ackCh <- struct{}{}:
	default:
	}
}

// ------------------------------------------------------------------------------ input

func (ss *screenSession) abs(nx, ny float64) (int, int) {
	ss.geomMu.Lock()
	g := ss.geom
	ss.geomMu.Unlock()
	nx, ny = clampF(nx, 0, 1), clampF(ny, 0, 1)
	return g.Left + int(nx*float64(g.Width-1)), g.Top + int(ny*float64(g.Height-1))
}

func (ss *screenSession) input(kind string, p M) error {
	if !ss.control.Load() {
		return denied("session is view-only")
	}
	ss.geomMu.Lock()
	valid := ss.valid
	ss.geomMu.Unlock()
	if !valid {
		return nil
	}
	job := func() {
		if err := ss.doInput(kind, p); err != nil {
			debugf("input.%s failed: %v", kind, err)
		}
	}
	select {
	case ss.inputCh <- job:
		return nil
	default:
		return errors.New("input queue full")
	}
}

func (ss *screenSession) inputLoop() {
	runtime.LockOSThread() // never unlocked, see captureLoop
	for {
		select {
		case job := <-ss.inputCh:
			job()
		case <-ss.stopCh:
			ss.releaseAll()
			return
		}
	}
}

func (ss *screenSession) doInput(kind string, p M) error {
	be := ss.be
	switch kind {
	case "mouse":
		if pHas(p, "x") && pHas(p, "y") {
			x, y := ss.abs(pFloat(p, "x", 0), pFloat(p, "y", 0))
			if err := be.MouseMove(x, y); err != nil {
				return err
			}
		}
		btn := pStr(p, "button", "left")
		if btn != "left" && btn != "right" && btn != "middle" {
			return fmt.Errorf("unknown button %q", btn)
		}
		switch pStr(p, "action", "move") {
		case "down":
			ss.pressedButtons[btn] = true
			return be.MouseButton(btn, true)
		case "up":
			delete(ss.pressedButtons, btn)
			return be.MouseButton(btn, false)
		case "click":
			for i := int64(0); i < max(1, pInt(p, "count", 1)); i++ {
				if err := be.MouseButton(btn, true); err != nil {
					return err
				}
				if err := be.MouseButton(btn, false); err != nil {
					return err
				}
			}
		case "scroll":
			return be.Scroll(int(pInt(p, "dx", 0)), int(pInt(p, "dy", 0)))
		}
	case "key":
		name := pStr(p, "key", "")
		if !validKeyName(name) {
			return fmt.Errorf("unknown key %q", name)
		}
		down := true
		if v, ok := p["down"].(bool); ok {
			down = v
		}
		if down {
			ss.pressedKeys[name] = true
		} else {
			delete(ss.pressedKeys, name)
		}
		return be.Key(name, down)
	case "text":
		return be.Text(pStr(p, "text", ""))
	case "combo":
		raw, _ := p["keys"].([]any)
		var keys []string
		for _, k := range raw {
			if s, ok := k.(string); ok && validKeyName(s) {
				keys = append(keys, s)
			} else {
				return fmt.Errorf("unknown key %v", k)
			}
		}
		if c, ok := be.(interface{ Combo([]string) bool }); ok && c.Combo(keys) {
			return nil // handled specially (e.g. Ctrl+Alt+Del on Windows)
		}
		for _, k := range keys {
			if err := be.Key(k, true); err != nil {
				return err
			}
		}
		for i := len(keys) - 1; i >= 0; i-- {
			_ = be.Key(keys[i], false)
		}
	}
	return nil
}

func (ss *screenSession) releaseAll() {
	for k := range ss.pressedKeys {
		_ = ss.be.Key(k, false)
	}
	for b := range ss.pressedButtons {
		_ = ss.be.MouseButton(b, false)
	}
	ss.pressedKeys = map[string]bool{}
	ss.pressedButtons = map[string]bool{}
}

// keyNames are the protocol's named keys (pynput Key attribute names).
var keyNames = func() map[string]bool {
	m := map[string]bool{}
	for _, k := range []string{"alt", "alt_l", "alt_r", "alt_gr", "backspace", "caps_lock", "cmd", "cmd_l",
		"cmd_r", "ctrl", "ctrl_l", "ctrl_r", "delete", "down", "end", "enter", "esc", "home", "left",
		"page_down", "page_up", "right", "shift", "shift_l", "shift_r", "space", "tab", "up", "insert", "menu",
		"num_lock", "pause", "print_screen", "scroll_lock", "media_play_pause", "media_volume_mute",
		"media_volume_down", "media_volume_up", "media_previous", "media_next"} {
		m[k] = true
	}
	for i := 1; i <= 20; i++ {
		m[fmt.Sprintf("f%d", i)] = true
	}
	return m
}()

func validKeyName(name string) bool {
	return keyNames[name] || len([]rune(name)) == 1
}

// Close stops the session (idempotent).
func (ss *screenSession) Close() {
	if ss.closed.Swap(true) {
		return
	}
	ss.s.popResource("screen:" + ss.id)
	close(ss.stopCh)
	go func() {
		time.Sleep(300 * time.Millisecond) // let the input goroutine release held keys first
		ss.be.Close()
	}()
	log.Printf("screen session %s stopped", ss.id)
}

// ------------------------------------------------------------------------- handlers

func registerScreen(a *Agent) {
	get := func(s *Session, p M) (*screenSession, error) {
		r, ok := s.getResource("screen:" + pStr(p, "session", "")).(*screenSession)
		if !ok || r == nil {
			return nil, errors.New("no such screen session")
		}
		return r, nil
	}
	a.Method("screen.monitors", "screen", func(s *Session, p M, _ []byte) (M, []byte, error) {
		if !s.agent.Config.Policy.AllowView {
			return nil, nil, denied("screen viewing is disabled by policy")
		}
		be, err := openScreenBackend()
		if err != nil {
			return nil, nil, err
		}
		defer be.Close()
		res, err := monitorList(be)
		return res, nil, err
	})
	a.Method("screen.start", "", func(s *Session, p M, _ []byte) (M, []byte, error) {
		control := pBool(p, "control")
		feature := "view"
		if control {
			feature = "control"
		}
		if err := s.Require(feature, operatorOf(p)); err != nil {
			return nil, nil, err
		}
		be, err := openScreenBackend()
		if err != nil {
			return nil, nil, err
		}
		if control {
			if err := be.ControlError(); err != nil {
				be.Close()
				return nil, nil, err
			}
		}
		ss := newScreenSession(s, be, p, control)
		s.addResource("screen:"+ss.id, ss)
		ss.start()
		log.Printf("screen session %s started (control=%v)", ss.id, control)
		return M{"session": ss.id, "control": control, "warning": nilIfEmpty(screenWarning())}, nil, nil
	})
	a.Method("screen.set_control", "", func(s *Session, p M, _ []byte) (M, []byte, error) {
		ss, err := get(s, p)
		if err != nil {
			return nil, nil, err
		}
		want := pBool(p, "control")
		if want && !ss.control.Load() {
			if err := ss.be.ControlError(); err != nil {
				return nil, nil, err
			}
			if err := s.Require("control", operatorOf(p)); err != nil {
				return nil, nil, err
			}
		}
		ss.control.Store(want)
		if !want {
			select {
			case ss.inputCh <- ss.releaseAll:
			default:
			}
		}
		return M{"control": want}, nil, nil
	})
	a.Method("screen.stop", "", func(s *Session, p M, _ []byte) (M, []byte, error) {
		if ss, err := get(s, p); err == nil {
			ss.Close()
		}
		return M{}, nil, nil
	})
	a.Method("clipboard.get", "clipboard", func(s *Session, p M, _ []byte) (M, []byte, error) {
		if _, err := get(s, p); err != nil { // only within an active screen session
			return nil, nil, err
		}
		text, err := clipboardGet()
		if err != nil {
			return nil, nil, err
		}
		return M{"text": text}, nil, nil
	})
	a.Method("clipboard.set", "", func(s *Session, p M, _ []byte) (M, []byte, error) {
		ss, err := get(s, p)
		if err != nil {
			return nil, nil, err
		}
		if !ss.control.Load() {
			return nil, nil, denied("session is view-only")
		}
		return M{}, nil, clipboardSet(pStr(p, "text", ""))
	})
	a.Notification("screen.ack", func(s *Session, p M, _ []byte) error {
		ss, err := get(s, p)
		if err == nil {
			ss.ack()
		}
		return err
	})
	a.Notification("screen.config", func(s *Session, p M, _ []byte) error {
		ss, err := get(s, p)
		if err == nil {
			ss.configure(p)
		}
		return err
	})
	a.Notification("screen.refresh", func(s *Session, p M, _ []byte) error {
		ss, err := get(s, p)
		if err == nil {
			ss.forceKey.Store(true)
		}
		return err
	})
	for _, kind := range []string{"mouse", "key", "text", "combo"} {
		kind := kind
		a.Notification("input."+kind, func(s *Session, p M, _ []byte) error {
			ss, err := get(s, p)
			if err != nil {
				return err
			}
			return ss.input(kind, p)
		})
	}
}
