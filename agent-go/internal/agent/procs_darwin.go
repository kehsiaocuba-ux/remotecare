//go:build darwin

package agent

import (
	"fmt"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

var darwinStatus = map[byte]string{'R': "running", 'S': "sleeping", 'I': "idle", 'T': "stopped",
	'U': "disk-sleep", 'Z': "zombie"}

type psRow struct {
	pid, ppid      int
	user, stat     string
	cpu, mem       float64
	rss            uint64
	etime, command string
}

// parseEtime converts ps "[[dd-]hh:]mm:ss" to seconds.
func parseEtime(s string) float64 {
	days := 0.0
	if d, rest, ok := strings.Cut(s, "-"); ok {
		days, _ = strconv.ParseFloat(d, 64)
		s = rest
	}
	parts := strings.Split(s, ":")
	total := 0.0
	for _, p := range parts {
		v, _ := strconv.ParseFloat(p, 64)
		total = total*60 + v
	}
	return days*86400 + total
}

func psList() ([]psRow, map[int]string, error) {
	out, err := exec.Command("ps", "-axww", "-o", "pid=,ppid=,user=,%cpu=,%mem=,rss=,stat=,etime=,command=").Output()
	if err != nil {
		return nil, nil, err
	}
	rows := []psRow{}
	for _, line := range strings.Split(string(out), "\n") {
		f := strings.Fields(line)
		if len(f) < 9 {
			continue
		}
		r := psRow{user: f[2], stat: f[6], etime: f[7], command: strings.Join(f[8:], " ")}
		r.pid, _ = strconv.Atoi(f[0])
		r.ppid, _ = strconv.Atoi(f[1])
		r.cpu, _ = strconv.ParseFloat(strings.ReplaceAll(f[3], ",", "."), 64)
		r.mem, _ = strconv.ParseFloat(strings.ReplaceAll(f[4], ",", "."), 64)
		rss, _ := strconv.ParseUint(f[5], 10, 64)
		r.rss = rss * 1024
		rows = append(rows, r)
	}
	// full executable paths (may contain spaces) from a second, single-column listing
	comm := map[int]string{}
	if out, err := exec.Command("ps", "-axww", "-o", "pid=,comm=").Output(); err == nil {
		for _, line := range strings.Split(string(out), "\n") {
			line = strings.TrimSpace(line)
			pidStr, rest, ok := strings.Cut(line, " ")
			if !ok {
				continue
			}
			if pid, err := strconv.Atoi(pidStr); err == nil {
				comm[pid] = strings.TrimSpace(rest)
			}
		}
	}
	return rows, comm, nil
}

func listProcs(t *procTracker) ([]M, error) {
	rows, comm, err := psList()
	if err != nil {
		return nil, err
	}
	now := float64(time.Now().Unix())
	out := make([]M, 0, len(rows))
	for _, r := range rows {
		exe := comm[r.pid]
		name := filepath.Base(exe)
		if name == "." || name == "" {
			name = r.command
		}
		cpu := r.cpu / float64(numCPU())
		out = append(out, M{
			"pid": r.pid, "ppid": r.ppid, "name": name, "user": r.user, "cpu": round1(cpu), "rss": r.rss,
			"mem": r.mem, "status": darwinStatus[r.stat[0]], "started": now - parseEtime(r.etime),
			"exe": exe, "cmdline": r.command, "threads": nil, "nice": nil,
		})
	}
	return out, nil
}

func numCPU() int {
	_, logical, _, _ := cpuInfo()
	if logical < 1 {
		return 1
	}
	return logical
}

func procAlive(pid int) bool {
	out, err := exec.Command("ps", "-o", "stat=", "-p", strconv.Itoa(pid)).Output()
	s := strings.TrimSpace(string(out))
	return err == nil && s != "" && !strings.HasPrefix(s, "Z")
}

func procDetails(pid int) (M, error) {
	rows, comm, err := psList()
	if err != nil {
		return nil, err
	}
	for _, r := range rows {
		if r.pid != pid {
			continue
		}
		children := []int{}
		for _, c := range rows {
			if c.ppid == pid && c.pid != pid {
				children = append(children, c.pid)
			}
		}
		d := M{"pid": pid, "name": filepath.Base(comm[pid]), "exe": comm[pid], "cmdline": strings.Fields(r.command),
			"user": r.user, "status": darwinStatus[r.stat[0]], "ppid": r.ppid, "children": children,
			"started": float64(time.Now().Unix()) - parseEtime(r.etime), "memory": M{"rss": r.rss},
			"environ": "<not available>"}
		files, conns := []string{}, []string{}
		if out, err := exec.Command("lsof", "-n", "-P", "-p", strconv.Itoa(pid), "-Fn").Output(); err == nil {
			for _, line := range strings.Split(string(out), "\n") {
				if !strings.HasPrefix(line, "n") {
					continue
				}
				v := line[1:]
				if strings.HasPrefix(v, "/") && len(files) < 500 {
					files = append(files, v)
				} else if strings.Contains(v, ":") && len(conns) < 500 {
					conns = append(conns, v)
				}
			}
		}
		d["open_files"], d["connections"] = files, conns
		if cwd, err := exec.Command("lsof", "-a", "-p", strconv.Itoa(pid), "-d", "cwd", "-Fn").Output(); err == nil {
			for _, line := range strings.Split(string(cwd), "\n") {
				if strings.HasPrefix(line, "n") {
					d["cwd"] = line[1:]
				}
			}
		}
		return d, nil
	}
	return nil, fmt.Errorf("NoSuchProcess: process %d not found", pid)
}
