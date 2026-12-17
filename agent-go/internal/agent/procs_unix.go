//go:build linux || darwin

package agent

import (
	"os/exec"
	"syscall"
)

var unixNice = map[string]int{"idle": 19, "below_normal": 10, "normal": 0, "above_normal": -5, "high": -10, "realtime": -20}

func killProc(pid int, force bool) error {
	sig := syscall.SIGTERM
	if force {
		sig = syscall.SIGKILL
	}
	return syscall.Kill(pid, sig)
}

func suspendProc(pid int) error { return syscall.Kill(pid, syscall.SIGSTOP) }
func resumeProc(pid int) error  { return syscall.Kill(pid, syscall.SIGCONT) }

func setPriority(pid int, level string) error {
	return syscall.Setpriority(syscall.PRIO_PROCESS, pid, unixNice[level])
}

func configureStart(cmd *exec.Cmd, command string, hidden bool) {
	cmd.Path = "/bin/sh"
	cmd.Args = []string{"/bin/sh", "-c", command}
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
}
