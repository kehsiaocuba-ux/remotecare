package agent

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"
)

// Per-OS functions (procs_<os>.go):
//   listProcs(t *procTracker) ([]M, error)   rows: pid ppid name user cpu rss mem status started exe cmdline threads nice
//   procDetails(pid int) (M, error)
//   killProc(pid int, force bool) error
//   suspendProc(pid int) error / resumeProc(pid int) error
//   setPriority(pid int, level string) error
//   procAlive(pid int) bool
//   configureStart(cmd *exec.Cmd, command string, hidden bool)

// procTracker turns cumulative CPU times into a percentage between two listings.
type procTracker struct {
	mu   sync.Mutex
	prev map[int]cpuMark
}

type cpuMark struct {
	cpu float64 // seconds of CPU time used so far
	at  time.Time
}

func newProcTracker() *procTracker { return &procTracker{prev: map[int]cpuMark{}} }

// percent returns CPU usage normalised to the whole machine (0..100), like the Python agent.
func (t *procTracker) percent(pid int, cpuSeconds float64, now time.Time, seen map[int]bool) float64 {
	seen[pid] = true
	p, ok := t.prev[pid]
	t.prev[pid] = cpuMark{cpuSeconds, now}
	if !ok {
		return 0
	}
	dt := now.Sub(p.at).Seconds()
	if dt <= 0 || cpuSeconds < p.cpu {
		return 0
	}
	v := 100 * (cpuSeconds - p.cpu) / dt / float64(runtime.NumCPU())
	if v > 100 {
		v = 100
	}
	return round1(v)
}

func (t *procTracker) forget(seen map[int]bool) {
	for pid := range t.prev {
		if !seen[pid] {
			delete(t.prev, pid)
		}
	}
}

var priorityLevels = []string{"idle", "below_normal", "normal", "above_normal", "high", "realtime"}

func descendants(rows []M, root int) []int {
	children := map[int][]int{}
	for _, r := range rows {
		pid, _ := r["pid"].(int)
		ppid, _ := r["ppid"].(int)
		if pid != ppid {
			children[ppid] = append(children[ppid], pid)
		}
	}
	var out []int
	var walk func(int)
	walk = func(p int) {
		for _, c := range children[p] {
			out = append(out, c)
			walk(c)
		}
	}
	walk(root)
	return out
}

func killTree(a *Agent, pid int, force, tree bool) (M, error) {
	if pid == os.Getpid() {
		return nil, errors.New("refusing to kill the agent itself (use the agent service instead)")
	}
	if !procAlive(pid) {
		return nil, fmt.Errorf("NoSuchProcess: process %d not found", pid)
	}
	targets := []int{}
	if tree {
		rows, err := listProcs(a.procs)
		if err == nil {
			targets = append(targets, descendants(rows, pid)...)
		}
	}
	targets = append(targets, pid)
	var firstErr error
	for _, p := range targets {
		if err := killProc(p, force); err != nil && firstErr == nil && p == pid {
			firstErr = err
		}
	}
	deadline := time.Now().Add(3 * time.Second)
	alive := []int{}
	for {
		alive = alive[:0]
		for _, p := range targets {
			if procAlive(p) {
				alive = append(alive, p)
			}
		}
		if len(alive) == 0 || time.Now().After(deadline) {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if len(alive) > 0 && firstErr != nil {
		return nil, firstErr
	}
	killed := []int{}
	for _, p := range targets {
		if !containsInt(alive, p) {
			killed = append(killed, p)
		}
	}
	return M{"killed": killed, "alive": append([]int{}, alive...)}, nil
}

func containsInt(list []int, v int) bool {
	for _, x := range list {
		if x == v {
			return true
		}
	}
	return false
}

func startProcess(command, cwd string, hidden bool) (M, error) {
	cmd := &exec.Cmd{}
	configureStart(cmd, command, hidden)
	if cwd != "" {
		cmd.Dir = cwd
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	pid := cmd.Process.Pid
	go func() { _ = cmd.Wait() }() // reap it when it exits
	return M{"pid": pid}, nil
}

func registerProcesses(a *Agent) {
	guard := func(s *Session, p M) error { return s.Require("processes", operatorOf(p)) }
	pidOf := func(p M) int { return int(pInt(p, "pid", -1)) }

	a.Method("proc.list", "processes", func(s *Session, p M, _ []byte) (M, []byte, error) {
		if err := guard(s, p); err != nil {
			return nil, nil, err
		}
		rows, err := listProcs(a.procs)
		if err != nil {
			return nil, nil, err
		}
		sort.Slice(rows, func(i, j int) bool { return rows[i]["pid"].(int) < rows[j]["pid"].(int) })
		return M{"processes": rows, "cpu_count": runtime.NumCPU(), "self_pid": os.Getpid()}, nil, nil
	})
	a.Method("proc.details", "", func(s *Session, p M, _ []byte) (M, []byte, error) {
		if err := guard(s, p); err != nil {
			return nil, nil, err
		}
		d, err := procDetails(pidOf(p))
		return d, nil, err
	})
	a.Method("proc.kill", "", func(s *Session, p M, _ []byte) (M, []byte, error) {
		if err := guard(s, p); err != nil {
			return nil, nil, err
		}
		r, err := killTree(a, pidOf(p), pBool(p, "force"), pBool(p, "tree"))
		return r, nil, err
	})
	a.Method("proc.suspend", "", func(s *Session, p M, _ []byte) (M, []byte, error) {
		if err := guard(s, p); err != nil {
			return nil, nil, err
		}
		return M{}, nil, suspendProc(pidOf(p))
	})
	a.Method("proc.resume", "", func(s *Session, p M, _ []byte) (M, []byte, error) {
		if err := guard(s, p); err != nil {
			return nil, nil, err
		}
		return M{}, nil, resumeProc(pidOf(p))
	})
	a.Method("proc.priority", "", func(s *Session, p M, _ []byte) (M, []byte, error) {
		if err := guard(s, p); err != nil {
			return nil, nil, err
		}
		level := pStr(p, "level", "")
		if !contains(priorityLevels, level) {
			return nil, nil, fmt.Errorf("unknown priority '%s', use one of %s", level, strings.Join(priorityLevels, ", "))
		}
		return M{}, nil, setPriority(pidOf(p), level)
	})
	a.Method("proc.start", "", func(s *Session, p M, _ []byte) (M, []byte, error) {
		if err := guard(s, p); err != nil {
			return nil, nil, err
		}
		command := pStr(p, "command", "")
		if strings.TrimSpace(command) == "" {
			return nil, nil, errors.New("empty command")
		}
		r, err := startProcess(command, pStr(p, "cwd", ""), pBool(p, "hidden"))
		return r, nil, err
	})
}
