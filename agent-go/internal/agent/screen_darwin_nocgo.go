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
