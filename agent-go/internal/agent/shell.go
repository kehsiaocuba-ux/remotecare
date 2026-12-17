package agent

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"io"
	"os/exec"
	"strings"
	"sync/atomic"
	"unicode/utf8"
)

// Per-OS (shell_<os>.go):
//   startShell(shell string, cols, rows int) (*shellProc, error)

type shellProc struct {
	cmd       *exec.Cmd
	out       io.Reader // combined stdout/stderr (or PTY master)
	in        io.Writer // stdin (or PTY master)
	resize    func(cols, rows int)
	interrupt func()
	kill      func() // terminates the whole process tree
	closeIO   func() // closes pipes / PTY
	crlf      bool   // Windows: convert "\n" to "\r\n" on input
	encoding  string
}

type shellSession struct {
	id     string
	s      *Session
	p      *shellProc
	closed atomic.Bool
}

func newID() string {
	var b [6]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

func (sh *shellSession) pump() {
	buf := make([]byte, 64*1024)
	var carry []byte
	for {
		n, err := sh.p.out.Read(buf)
		if n > 0 {
			data := append(carry, buf[:n]...)
			carry = nil
			// keep an incomplete UTF-8 sequence for the next read
			if cut := incompleteUTF8Tail(data); cut > 0 {
				carry = append([]byte{}, data[len(data)-cut:]...)
				data = data[:len(data)-cut]
			}
			text := strings.ToValidUTF8(string(data), "\uFFFD")
			if text != "" {
				if sh.s.SendEvent("shell.output", M{"session": sh.id}, []byte(text)) != nil {
					break
				}
			}
		}
		if err != nil {
			break
		}
	}
	code := 0
	if err := sh.p.cmd.Wait(); err != nil {
		var ee *exec.ExitError
		if errors.As(err, &ee) {
			code = ee.ExitCode()
		} else {
			code = -1
		}
	}
	_ = sh.s.SendEvent("shell.exit", M{"session": sh.id, "code": code}, nil)
	sh.s.popResource("shell:" + sh.id)
	sh.Close()
}

// incompleteUTF8Tail returns how many trailing bytes form an unfinished UTF-8 sequence.
func incompleteUTF8Tail(b []byte) int {
	for i := 1; i <= 3 && i <= len(b); i++ {
		c := b[len(b)-i]
		if c&0xC0 == 0x80 { // continuation byte, keep looking back
			continue
		}
		if c >= 0xC0 && !utf8.FullRune(b[len(b)-i:]) {
			return i
		}
		return 0
	}
	return 0
}

func (sh *shellSession) write(data []byte) error {
	if sh.p.crlf {
		t := strings.ReplaceAll(string(data), "\r\n", "\n")
		data = []byte(strings.ReplaceAll(t, "\n", "\r\n"))
	}
	_, err := sh.p.in.Write(data)
	return err
}

// Close terminates the shell and its children.
func (sh *shellSession) Close() {
	if sh.closed.Swap(true) {
		return
	}
	sh.p.kill()
	sh.p.closeIO()
}

func registerShell(a *Agent) {
	get := func(s *Session, p M) (*shellSession, error) {
		r, ok := s.getResource("shell:" + pStr(p, "session", "")).(*shellSession)
		if !ok || r == nil {
			return nil, errors.New("no such shell session")
		}
		return r, nil
	}
	a.Method("shell.open", "shell", func(s *Session, p M, _ []byte) (M, []byte, error) {
		if err := s.Require("shell", operatorOf(p)); err != nil {
			return nil, nil, err
		}
		proc, err := startShell(pStr(p, "shell", ""), int(pInt(p, "cols", 120)), int(pInt(p, "rows", 40)))
		if err != nil {
			return nil, nil, err
		}
		sh := &shellSession{id: newID(), s: s, p: proc}
		s.addResource("shell:"+sh.id, sh)
		go sh.pump()
		return M{"session": sh.id, "pid": proc.cmd.Process.Pid, "encoding": proc.encoding}, nil, nil
	})
	a.Method("shell.close", "", func(s *Session, p M, _ []byte) (M, []byte, error) {
		if r, ok := s.popResource("shell:" + pStr(p, "session", "")).(*shellSession); ok && r != nil {
			r.Close()
		}
		return M{}, nil, nil
	})
	a.Notification("shell.input", func(s *Session, p M, payload []byte) error {
		sh, err := get(s, p)
		if err != nil {
			return err
		}
		return sh.write(payload)
	})
	a.Notification("shell.interrupt", func(s *Session, p M, _ []byte) error {
		sh, err := get(s, p)
		if err != nil {
			return err
		}
		sh.p.interrupt()
		return nil
	})
	a.Notification("shell.resize", func(s *Session, p M, _ []byte) error {
		sh, err := get(s, p)
		if err != nil {
			return err
		}
		sh.p.resize(int(pInt(p, "cols", 120)), int(pInt(p, "rows", 40)))
		return nil
	})
}
