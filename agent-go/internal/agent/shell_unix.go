//go:build linux || darwin

package agent

import (
	"os"
	"os/exec"
	"syscall"
	"time"
	"unsafe"
)

func ioctl(fd, req, arg uintptr) error {
	if _, _, e := syscall.Syscall(syscall.SYS_IOCTL, fd, req, arg); e != 0 {
		return e
	}
	return nil
}

type winsize struct{ rows, cols, x, y uint16 }

func setWinsize(f *os.File, cols, rows int) {
	ws := winsize{rows: uint16(rows), cols: uint16(cols)}
	_ = ioctl(f.Fd(), syscall.TIOCSWINSZ, uintptr(unsafe.Pointer(&ws)))
}

func defaultShell() string {
	if s := os.Getenv("SHELL"); s != "" {
		return s
	}
	for _, s := range []string{"/bin/bash", "/bin/zsh", "/bin/sh"} {
		if _, err := os.Stat(s); err == nil {
			return s
		}
	}
	return "/bin/sh"
}

func startShell(shell string, cols, rows int) (*shellProc, error) {
	master, slave, err := openPTY()
	if err != nil {
		return nil, err
	}
	setWinsize(slave, cols, rows)
	if shell == "" {
		shell = defaultShell()
	}
	cmd := exec.Command(shell, "-i")
	home, _ := os.UserHomeDir()
	cmd.Dir = home
	cmd.Env = append(os.Environ(), "TERM=dumb", "PAGER=cat", "GIT_PAGER=cat",
		"COLUMNS="+itoa(cols), "LINES="+itoa(rows))
	cmd.Stdin, cmd.Stdout, cmd.Stderr = slave, slave, slave
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: true, Ctty: 0}
	if err := cmd.Start(); err != nil {
		master.Close()
		slave.Close()
		return nil, err
	}
	slave.Close() // the child keeps its own copy
	pid := cmd.Process.Pid
	return &shellProc{
		cmd: cmd, out: master, in: master, encoding: "utf-8",
		resize:    func(c, r int) { setWinsize(master, c, r) },
		interrupt: func() { _, _ = master.Write([]byte{3}) }, // Ctrl+C through the terminal driver
		kill: func() {
			_ = syscall.Kill(-pid, syscall.SIGHUP)
			go func() {
				time.Sleep(2 * time.Second)
				_ = syscall.Kill(-pid, syscall.SIGKILL)
			}()
		},
		closeIO: func() { _ = master.Close() },
	}, nil
}

func itoa(i int) string {
	if i == 0 {
		return "0"
	}
	neg := i < 0
	if neg {
		i = -i
	}
	var b [20]byte
	n := len(b)
	for i > 0 {
		n--
		b[n] = byte('0' + i%10)
		i /= 10
	}
	if neg {
		n--
		b[n] = '-'
	}
	return string(b[n:])
}
