# ===== PART 9a: Go agent remote desktop (engine, Windows, Linux, tests) =====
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

W 'agent-go\internal\agent\screen.go' @'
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
'@

W 'agent-go\internal\agent\screen_windows.go' @'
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
'@

W 'agent-go\internal\agent\screen_linux.go' @'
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
'@

W 'agent-go\internal\agent\x11_linux.go' @'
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
'@

W 'agent-go\internal\agent\screen_test.go' @'
package agent

import (
	"bytes"
	"image/jpeg"
	"math/rand"
	"testing"
)

func testFrame(w, h int, seed int64) *frameBuf {
	f := &frameBuf{}
	f.resize(w, h)
	r := rand.New(rand.NewSource(seed))
	// smooth-ish content (like a desktop), not pure noise
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			i := (y*w + x) * 4
			f.Pix[i], f.Pix[i+1], f.Pix[i+2] = byte(x), byte(y), byte((x+y)/4)
		}
	}
	for k := 0; k < 200; k++ { // some "text"
		x, y := r.Intn(w-10), r.Intn(h-10)
		for j := 0; j < 8; j++ {
			f.Pix[((y+j)*w+x+j)*4] = 255
		}
	}
	return f
}

func TestDirtyRects(t *testing.T) {
	a := testFrame(400, 300, 1)
	b := &frameBuf{}
	b.resize(400, 300)
	copy(b.Pix, a.Pix)
	if r := dirtyRects(a.Pix, b.Pix, 400, 300); len(r) != 0 {
		t.Fatalf("identical frames: %v", r)
	}
	set := func(x, y int) { b.Pix[(y*400+x)*4+1] ^= 0xFF }
	for y := 10; y <= 20; y++ {
		set(10, y)
		set(20, y)
	}
	set(305, 255)
	r := dirtyRects(a.Pix, b.Pix, 400, 300)
	if len(r) != 2 {
		t.Fatalf("want 2 rects, got %v", r)
	}
	if r[0] != [4]int{8, 8, 24, 24} {
		t.Fatalf("first rect %v", r[0])
	}
	if r[1][0] > 305 || r[1][2] <= 305 || r[1][1] > 255 || r[1][3] <= 255 || r[1][0]%8 != 0 || r[1][1]%8 != 0 {
		t.Fatalf("second rect %v", r[1])
	}
	// a change spanning two bands is merged into one rectangle
	copy(b.Pix, a.Pix)
	for y := 60; y < 70; y++ {
		set(100, y)
	}
	if r := dirtyRects(a.Pix, b.Pix, 400, 300); len(r) != 1 || r[0][1] != 56 || r[0][3] != 72 {
		t.Fatalf("merged rect %v", r)
	}
	// right edge is clamped to the frame
	copy(b.Pix, a.Pix)
	set(399, 299)
	if r := dirtyRects(a.Pix, b.Pix, 400, 300); len(r) != 1 || r[0][2] != 400 || r[0][3] != 300 {
		t.Fatalf("edge rect %v", r)
	}
}

func TestDownscale(t *testing.T) {
	src := &frameBuf{}
	src.resize(4, 2)
	for i := range src.Pix {
		src.Pix[i] = byte(i % 4 * 60)
	}
	src.Pix[0] = 0
	src.Pix[4] = 200 // pixel (1,0) blue
	dst := &frameBuf{}
	downscale(src, dst, 2, 1)
	if dst.W != 2 || dst.H != 1 || len(dst.Pix) != 8 {
		t.Fatalf("size %dx%d", dst.W, dst.H)
	}
	if dst.Pix[0] != 50 { // average of 0,200,0,0
		t.Fatalf("blue %d", dst.Pix[0])
	}
}

func TestEncodeRects(t *testing.T) {
	f := testFrame(1000, 600, 2)
	meta, payload, err := encodeRects(f, [][4]int{{0, 0, 1000, 600}, {8, 8, 64, 64}}, 70)
	if err != nil {
		t.Fatal(err)
	}
	area, off := 0, 0
	for _, m := range meta {
		r := m.([]int)
		img, err := jpeg.Decode(bytes.NewReader(payload[off : off+r[4]]))
		if err != nil {
			t.Fatal(err)
		}
		if img.Bounds().Dx() != r[2] || img.Bounds().Dy() != r[3] {
			t.Fatalf("tile size %v vs %v", img.Bounds(), r)
		}
		off += r[4]
		area += r[2] * r[3]
	}
	if off != len(payload) || area != 1000*600+56*56 {
		t.Fatalf("coverage %d, payload %d/%d", area, off, len(payload))
	}
}

func TestAllMonitors(t *testing.T) {
	be := &fakeBackend{mons: []monitorInfo{{Left: 1920, Width: 1280, Height: 1024}, {Width: 1920, Height: 1080, Primary: true}}}
	m, err := allMonitors(be)
	if err != nil {
		t.Fatal(err)
	}
	if len(m) != 3 || m[0] != (monitorInfo{Width: 3200, Height: 1080}) || !m[1].Primary || m[2].Left != 1920 {
		t.Fatalf("%+v", m)
	}
}

type fakeBackend struct{ mons []monitorInfo }

func (f *fakeBackend) Monitors() ([]monitorInfo, error) {
	return append([]monitorInfo{}, f.mons...), nil
}
func (f *fakeBackend) Capture(r monitorInfo, dst *frameBuf) error {
	dst.resize(r.Width, r.Height)
	return nil
}
func (f *fakeBackend) CursorPos() (int, int, bool)    { return 0, 0, false }
func (f *fakeBackend) ControlError() error            { return nil }
func (f *fakeBackend) MouseMove(x, y int) error       { return nil }
func (f *fakeBackend) MouseButton(string, bool) error { return nil }
func (f *fakeBackend) Scroll(dx, dy int) error        { return nil }
func (f *fakeBackend) Key(string, bool) error         { return nil }
func (f *fakeBackend) Text(string) error              { return nil }
func (f *fakeBackend) Close()                         {}

func BenchmarkKeyFrame1080p(b *testing.B) {
	f := testFrame(1920, 1080, 3)
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if _, _, err := encodeRects(f, [][4]int{{0, 0, 1920, 1080}}, 70); err != nil {
			b.Fatal(err)
		}
	}
}

func BenchmarkDiff1080p(b *testing.B) {
	f1, f2 := testFrame(1920, 1080, 4), testFrame(1920, 1080, 4)
	f2.Pix[(500*1920+700)*4] ^= 1
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		dirtyRects(f1.Pix, f2.Pix, 1920, 1080)
	}
}

func BenchmarkDownscale1080pHalf(b *testing.B) {
	f := testFrame(1920, 1080, 5)
	dst := &frameBuf{}
	for i := 0; i < b.N; i++ {
		downscale(f, dst, 960, 540)
	}
}
'@

$o = @'
Version = "0.2.0"
'@
$n = @'
Version = "0.3.0"
'@
PatchFile 'agent-go\internal\agent\agent.go' $o $n

$o = @'
        except (FileNotFoundError, subprocess.TimeoutExpired):
'@
$n = @'
        except (OSError, subprocess.TimeoutExpired):
'@
PatchFile 'remotecare\agent\handlers\screen.py' $o $n

$o = @'
        assert "fingerprint" in out.lower(), out
        await server.stop()
    run(main())
'@
$n = @'
        assert "fingerprint" in out.lower(), out
        await server.stop()
    run(main())


# ----------------------------------------------------------------------------- remote desktop
HAS_DISPLAY = not sys.platform.startswith("linux") or bool(os.environ.get("DISPLAY"))


class FrameSink:
    """Collects screen.frame events, acknowledges them and rebuilds the remote framebuffer."""

    def __init__(self, server):
        from PIL import Image
        self.Image = Image
        self.frames, self.fb, self.new = [], None, asyncio.Event()
        server.on_event.append(self.on_evt)

    def on_evt(self, c, ev, data, payload):
        if ev != "screen.frame":
            return
        import io
        if data.get("w") and (self.fb is None or self.fb.size != (data["w"], data["h"])):
            self.fb = self.Image.new("RGB", (data["w"], data["h"]))
        off = 0
        for x, y, w, h, n in data.get("rects", []):
            tile = self.Image.open(io.BytesIO(payload[off:off + n]))
            assert tile.size == (w, h)
            self.fb.paste(tile, (x, y))
            off += n
        assert off == len(payload)
        self.frames.append((data, len(payload)))
        self.new.set()
        if payload:
            asyncio.ensure_future(c.notify("screen.ack", {"session": data["session"], "seq": data["seq"]}))

    async def wait(self, pred, timeout=15):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            for data, n in self.frames:
                if pred(data, n):
                    return data
            self.new.clear()
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(self.new.wait(), 0.5)
        raise AssertionError("expected frame not received")


def mss_instance():
    import mss
    return mss.MSS() if hasattr(mss, "MSS") else mss.mss()


def mouse_pos():
    from pynput.mouse import Controller
    return Controller().position


@pytest.mark.skipif(not HAS_DISPLAY, reason="no display")
@pytest.mark.parametrize("kind", AGENTS)
def test_screen(tmp_path, kind):
    import mss
    from PIL import Image, ImageChops, ImageStat

    async def main():
        async with running(tmp_path, kind) as (server, connected, proc):
            conn = await connect(server, connected)
            assert {"screen", "clipboard"} <= set(conn.info["capabilities"])
            res, _ = await conn.request("screen.monitors")
            mons = res["monitors"]
            assert mons[0]["index"] == 0 and mons[0]["label"] == "All monitors" and len(mons) >= 2
            mon = mons[1]
            W, H = mon["width"], mon["height"]
            with mss_instance() as sct:
                assert any((m["left"], m["top"], m["width"], m["height"]) == (mon["left"], mon["top"], W, H)
                           for m in sct.monitors[1:]), (mon, sct.monitors)
            sink = FrameSink(server)
            start, _ = await conn.request("screen.start", {"monitor": 1, "fps": 20, "quality": 80,
                                                           "control": False})
            sid = start["session"]
            key = await sink.wait(lambda d, n: d.get("key"))
            assert (key["w"], key["h"]) == (W, H)
            assert sum(r[2] * r[3] for r in key["rects"]) == W * H, "key frame must cover the screen"
            assert key["seq"] >= 1 and key["session"] == sid
            # the rebuilt framebuffer looks like a local screenshot of the same monitor
            await asyncio.sleep(0.5)
            with mss_instance() as sct:
                shot = sct.grab({"left": mon["left"], "top": mon["top"], "width": W, "height": H})
            local = Image.frombytes("RGB", shot.size, shot.bgra, "raw", "BGRX")
            diff = ImageStat.Stat(ImageChops.difference(local, sink.fb)).mean
            assert max(diff) < 12, diff
            # idle screen -> no full frames are re-sent
            await asyncio.sleep(1.0)
            count = len(sink.frames)
            await asyncio.sleep(1.5)
            full = next(n for d, n in sink.frames if d.get("key"))
            assert sum(n for _, n in sink.frames[count:]) < full / 2
            # view-only: input is ignored
            before = mouse_pos()
            await conn.notify("input.mouse", {"session": sid, "action": "move", "x": 0.9, "y": 0.9})
            await asyncio.sleep(0.5)
            assert mouse_pos() == before
            with pytest.raises(RemoteError):
                await conn.request("clipboard.set", {"session": sid, "text": "x"})
            # control: the mouse moves and the cursor position is reported back
            await conn.request("screen.set_control", {"session": sid, "control": True})
            await conn.notify("input.mouse", {"session": sid, "action": "move", "x": 0.5, "y": 0.25})
            await asyncio.sleep(0.5)
            x, y = mouse_pos()
            ex, ey = mon["left"] + int(0.5 * (W - 1)), mon["top"] + int(0.25 * (H - 1))
            assert abs(x - ex) <= 2 and abs(y - ey) <= 2, ((x, y), (ex, ey))
            cur = await sink.wait(lambda d, n: d.get("cursor") and abs(d["cursor"][0] - 0.5) < 0.01
                                  and abs(d["cursor"][1] - 0.25) < 0.01)
            assert cur
            # scale change -> new key frame with half the size
            await conn.notify("screen.config", {"session": sid, "scale": 0.5, "quality": 50})
            half = await sink.wait(lambda d, n: d.get("key") and d.get("w") == W // 2)
            assert half["h"] == H // 2
            # refresh -> key frame
            n0 = len(sink.frames)
            await conn.notify("screen.refresh", {"session": sid})
            await sink.wait(lambda d, n: d.get("key") and sink.frames.index((d, n)) >= n0)
            # unknown session
            with pytest.raises(RemoteError):
                await conn.request("screen.set_control", {"session": "nope", "control": True})
            await conn.request("screen.stop", {"session": sid})
            await asyncio.sleep(0.5)
            n1 = len(sink.frames)
            await asyncio.sleep(1.0)
            assert len(sink.frames) == n1, "frames after screen.stop"
    run(main())


def clipboard_tool_available():
    if not sys.platform.startswith("linux"):
        return True
    import shutil
    return any(shutil.which(t) for t in ("xclip", "xsel", "wl-copy"))


@pytest.mark.skipif(not HAS_DISPLAY or not clipboard_tool_available(), reason="no display / clipboard tool")
@pytest.mark.parametrize("kind", AGENTS)
def test_clipboard(tmp_path, kind):
    async def main():
        async with running(tmp_path, kind) as (server, connected, proc):
            conn = await connect(server, connected)
            start, _ = await conn.request("screen.start", {"monitor": 1, "fps": 2, "control": True})
            sid = start["session"]
            text = "RemoteCare clipboard \u00e9\u00e8 \u4e2d\u6587 " + str(time.time())
            await conn.request("clipboard.set", {"session": sid, "text": text})
            got, _ = await conn.request("clipboard.get", {"session": sid})
            assert got["text"] == text
            await conn.request("screen.stop", {"session": sid})
            with pytest.raises(RemoteError):
                await conn.request("clipboard.get", {"session": sid})
    run(main())


@pytest.mark.skipif(not sys.platform.startswith("linux") or not os.environ.get("DISPLAY"), reason="X11 only")
@pytest.mark.parametrize("kind", AGENTS)
def test_keyboard_x11(tmp_path, kind):
    """Types into an `xev` window and checks the key events it reports."""
    import shutil
    if not shutil.which("xev"):
        pytest.skip("xev not installed")

    async def main():
        async with running(tmp_path, kind) as (server, connected, proc):
            conn = await connect(server, connected)
            sink = FrameSink(server)
            start, _ = await conn.request("screen.start", {"monitor": 1, "fps": 10, "control": True})
            sid = start["session"]
            await sink.wait(lambda d, n: d.get("key"))
            xev = subprocess.Popen(["xev", "-geometry", "300x200+0+0", "-event", "keyboard"],
                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
            try:
                # the new window shows up as a dirty rectangle near the top-left corner
                await sink.wait(lambda d, n: n and not d.get("key") and any(r[0] < 320 and r[1] < 220
                                                                           for r in d["rects"]))
                await conn.notify("input.mouse", {"session": sid, "action": "click", "button": "left",
                                                  "x": 100 / sink.fb.width, "y": 100 / sink.fb.height})
                await asyncio.sleep(0.5)
                await conn.notify("input.text", {"session": sid, "text": "aZ9!\u00e9"})
                await conn.notify("input.key", {"session": sid, "key": "f5", "down": True})
                await conn.notify("input.key", {"session": sid, "key": "f5", "down": False})
                await conn.notify("input.combo", {"session": sid, "keys": ["ctrl", "c"]})
                await asyncio.sleep(1.5)
            finally:
                xev.terminate()
                out = xev.communicate(timeout=10)[0]
            pressed = [line.split("keysym 0x")[1].split(",")[1].strip().rstrip(")")
                       for line in out.splitlines() if "keysym 0x" in line]
            print("xev keysyms:", pressed)
            for sym in ("a", "Z", "9", "exclam", "eacute", "F5", "Control_L", "c"):
                assert sym in pressed, (sym, pressed)
            await conn.request("screen.stop", {"session": sid})
    run(main())
'@
PatchFile 'tests\test_conformance.py' $o $n

Write-Host "PART 9a: Go agent remote desktop (engine, Windows, Linux, tests) - done" -ForegroundColor Green
