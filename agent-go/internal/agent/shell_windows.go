//go:build windows

package agent

import (
	"os"
	"os/exec"
	"strconv"
	"syscall"
)

const createNewProcessGroup = 0x00000200

// startShell runs cmd.exe with pipes. "chcp 65001" switches the (hidden) console to UTF-8
// so output is UTF-8 regardless of the system code page.
func startShell(shell string, cols, rows int) (*shellProc, error) {
	if shell == "" {
		shell = os.Getenv("COMSPEC")
		if shell == "" {
			shell = "cmd.exe"
		}
	}
	cmd := exec.Command(shell)
	cmd.SysProcAttr = &syscall.SysProcAttr{
		CmdLine:       `"` + shell + `" /k chcp 65001>nul`,
		HideWindow:    true,
		CreationFlags: createNoWindow | createNewProcessGroup,
	}
	home, _ := os.UserHomeDir()
	cmd.Dir = home
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	// one OS pipe for stdout+stderr: reads hit EOF when the shell (and its children) exit
	r, w, err := os.Pipe()
	if err != nil {
		return nil, err
	}
	cmd.Stdout, cmd.Stderr = w, w
	if err := cmd.Start(); err != nil {
		r.Close()
		w.Close()
		return nil, err
	}
	w.Close() // the child has its own handle
	pid := cmd.Process.Pid
	return &shellProc{
		cmd: cmd, out: r, in: stdin, crlf: true, encoding: "utf-8",
		resize:    func(int, int) {},
		interrupt: func() {}, // no terminal on Windows pipes: use "Restart shell" in the console
		kill: func() {
			k := exec.Command("taskkill", "/F", "/T", "/PID", strconv.Itoa(pid))
			hideWindow(k)
			_ = k.Run()
		},
		closeIO: func() { _ = stdin.Close(); _ = r.Close() },
	}, nil
}
