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
