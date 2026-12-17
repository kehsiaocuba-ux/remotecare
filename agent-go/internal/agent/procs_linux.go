//go:build linux

package agent

import (
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"os"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

const clockTicks = 100.0 // sysconf(_SC_CLK_TCK) is 100 on every mainstream Linux

var statusNames = map[byte]string{'R': "running", 'S': "sleeping", 'D': "disk-sleep", 'Z': "zombie",
	'T': "stopped", 't': "tracing-stop", 'I': "idle", 'X': "dead", 'W': "waking", 'P': "parked"}

var userCache sync.Map

func uidName(uid string) string {
	if v, ok := userCache.Load(uid); ok {
		return v.(string)
	}
	name := uid
	if u, err := user.LookupId(uid); err == nil {
		name = u.Username
	}
	userCache.Store(uid, name)
	return name
}

type procStat struct {
	pid, ppid, threads, nice int
	comm                     string
	state                    byte
	utime, stime             float64
	start                    float64 // unix seconds
	rss                      uint64  // bytes
}

func readStat(pid int) (*procStat, error) {
	data, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return nil, err
	}
	s := string(data)
	lp, rp := strings.IndexByte(s, '('), strings.LastIndexByte(s, ')')
	if lp < 0 || rp < lp {
		return nil, errors.New("bad stat")
	}
	f := strings.Fields(s[rp+2:])
	if len(f) < 22 {
		return nil, errors.New("bad stat")
	}
	num := func(i int) float64 { v, _ := strconv.ParseFloat(f[i], 64); return v }
	st := &procStat{pid: pid, comm: s[lp+1 : rp], state: f[0][0]}
	st.ppid = int(num(1))
	st.utime, st.stime = num(11)/clockTicks, num(12)/clockTicks
	st.nice = int(num(16))
	st.threads = int(num(17))
	st.start = bootTime() + num(19)/clockTicks
	st.rss = uint64(num(21)) * uint64(os.Getpagesize())
	return st, nil
}

func procUID(pid int) string {
	for _, line := range strings.Split(readFile(fmt.Sprintf("/proc/%d/status", pid)), "\n") {
		if strings.HasPrefix(line, "Uid:") {
			if f := strings.Fields(line[4:]); len(f) > 0 {
				return f[0]
			}
		}
	}
	return ""
}

func procCmdline(pid int) []string {
	raw := strings.TrimRight(readFile(fmt.Sprintf("/proc/%d/cmdline", pid)), "\x00")
	if raw == "" {
		return []string{}
	}
	return strings.Split(raw, "\x00")
}

func shellQuote(args []string) string {
	out := make([]string, len(args))
	for i, a := range args {
		if a == "" || strings.ContainsAny(a, " \t\n'\"\\$`*?[]{}()<>|&;!#~") {
			a = "'" + strings.ReplaceAll(a, "'", `'"'"'`) + "'"
		}
		out[i] = a
	}
	return strings.Join(out, " ")
}

func pids() []int {
	entries, _ := os.ReadDir("/proc")
	out := make([]int, 0, len(entries))
	for _, e := range entries {
		if pid, err := strconv.Atoi(e.Name()); err == nil {
			out = append(out, pid)
		}
	}
	return out
}

func listProcs(t *procTracker) ([]M, error) {
	total, _, _, _ := memInfo()
	now := time.Now()
	t.mu.Lock()
	defer t.mu.Unlock()
	seen := map[int]bool{}
	rows := []M{}
	for _, pid := range pids() {
		st, err := readStat(pid)
		if err != nil {
			continue
		}
		exe, _ := os.Readlink(fmt.Sprintf("/proc/%d/exe", pid))
		memPct := 0.0
		if total > 0 {
			memPct = float64(int64(10000*float64(st.rss)/float64(total))) / 100
		}
		name := st.comm
		if cl := procCmdline(pid); len(cl) > 0 && strings.HasPrefix(filepath.Base(cl[0]), name) {
			name = filepath.Base(cl[0])
		}
		rows = append(rows, M{
			"pid": pid, "ppid": st.ppid, "name": name, "user": uidName(procUID(pid)),
			"cpu": t.percent(pid, st.utime+st.stime, now, seen),
			"rss": st.rss, "mem": memPct, "status": statusNames[st.state],
			"started": st.start, "exe": exe, "cmdline": shellQuote(procCmdline(pid)),
			"threads": st.threads, "nice": st.nice,
		})
	}
	t.forget(seen)
	return rows, nil
}

func procAlive(pid int) bool {
	st, err := readStat(pid)
	return err == nil && st.state != 'Z' && st.state != 'X'
}

// socketTable maps socket inodes to connection descriptions from /proc/net.
func socketTable() map[string]M {
	out := map[string]M{}
	states := map[string]string{"01": "ESTABLISHED", "02": "SYN_SENT", "03": "SYN_RECV", "04": "FIN_WAIT1",
		"05": "FIN_WAIT2", "06": "TIME_WAIT", "07": "CLOSE", "08": "CLOSE_WAIT", "09": "LAST_ACK",
		"0A": "LISTEN", "0B": "CLOSING"}
	decode := func(s string) string {
		host, port, ok := strings.Cut(s, ":")
		if !ok {
			return s
		}
		b, err := hex.DecodeString(host)
		if err != nil {
			return s
		}
		for i := 0; i+4 <= len(b); i += 4 { // kernel stores each 32-bit word little-endian
			b[i], b[i+1], b[i+2], b[i+3] = b[i+3], b[i+2], b[i+1], b[i]
		}
		p, _ := strconv.ParseUint(port, 16, 16)
		return net.JoinHostPort(net.IP(b).String(), strconv.Itoa(int(p)))
	}
	for _, kind := range []string{"tcp", "tcp6", "udp", "udp6"} {
		lines := strings.Split(readFile("/proc/net/"+kind), "\n")
		for _, line := range lines[min(1, len(lines)):] {
			f := strings.Fields(line)
			if len(f) < 10 {
				continue
			}
			st := states[f[3]]
			if strings.HasPrefix(kind, "udp") {
				st = "NONE"
			}
			out[f[9]] = M{"type": kind, "laddr": decode(f[1]), "raddr": decode(f[2]), "status": st}
		}
	}
	return out
}

func procDetails(pid int) (M, error) {
	st, err := readStat(pid)
	if err != nil {
		return nil, fmt.Errorf("NoSuchProcess: process %d not found", pid)
	}
	d := M{"pid": pid, "name": st.comm, "status": statusNames[st.state], "ppid": st.ppid,
		"threads": st.threads, "started": st.start, "user": uidName(procUID(pid)),
		"cmdline":   procCmdline(pid),
		"memory":    M{"rss": st.rss},
		"cpu_times": M{"user": st.utime, "system": st.stime}}
	if exe, err := os.Readlink(fmt.Sprintf("/proc/%d/exe", pid)); err == nil {
		d["exe"] = exe
	} else {
		d["exe"] = "<AccessDenied>"
	}
	if cwd, err := os.Readlink(fmt.Sprintf("/proc/%d/cwd", pid)); err == nil {
		d["cwd"] = cwd
	} else {
		d["cwd"] = "<AccessDenied>"
	}
	children := []int{}
	for _, p := range pids() {
		if s2, err := readStat(p); err == nil && s2.ppid == pid {
			children = append(children, p)
		}
	}
	d["children"] = children
	files, conns := []string{}, []M{}
	fdDir := fmt.Sprintf("/proc/%d/fd", pid)
	if entries, err := os.ReadDir(fdDir); err == nil {
		var socks map[string]M
		for _, e := range entries {
			target, err := os.Readlink(filepath.Join(fdDir, e.Name()))
			if err != nil {
				continue
			}
			if strings.HasPrefix(target, "/") && len(files) < 500 {
				files = append(files, target)
			} else if strings.HasPrefix(target, "socket:[") {
				if socks == nil {
					socks = socketTable()
				}
				if c, ok := socks[strings.Trim(target[7:], "[]")]; ok && len(conns) < 500 {
					conns = append(conns, c)
				}
			}
		}
		d["open_files"], d["connections"] = files, conns
	} else {
		d["open_files"], d["connections"] = "<AccessDenied>", "<AccessDenied>"
	}
	env := M{}
	if raw := readFile(fmt.Sprintf("/proc/%d/environ", pid)); raw != "" {
		for i, kv := range strings.Split(strings.TrimRight(raw, "\x00"), "\x00") {
			if i >= 300 {
				break
			}
			if k, v, ok := strings.Cut(kv, "="); ok {
				env[k] = v
			}
		}
		d["environ"] = env
	} else {
		d["environ"] = "<AccessDenied>"
	}
	return d, nil
}
