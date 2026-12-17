# ===== PART 8: Go agent (2 of 2) + conformance tests =====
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

W 'agent-go\internal\agent\procs.go' @'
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
'@

W 'agent-go\internal\agent\procs_unix.go' @'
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
'@

W 'agent-go\internal\agent\procs_linux.go' @'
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
'@

W 'agent-go\internal\agent\procs_windows.go' @'
//go:build windows

package agent

import (
	"errors"
	"fmt"
	"os/exec"
	"path/filepath"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

const (
	processTerminate               = 0x0001
	processSetInformation          = 0x0200
	processSuspendResume           = 0x0800
	processQueryLimitedInformation = 0x1000
	synchronize                    = 0x00100000
	th32csSnapProcess              = 0x00000002
	statusInfoLengthMismatch       = 0xC0000004
	processCommandLineInformation  = 60
)

var winPriority = map[string]uint32{"idle": 0x40, "below_normal": 0x4000, "normal": 0x20,
	"above_normal": 0x8000, "high": 0x80, "realtime": 0x100}

type processMemoryCounters struct {
	cb                         uint32
	pageFaultCount             uint32
	peakWorkingSetSize         uintptr
	workingSetSize             uintptr
	quotaPeakPagedPoolUsage    uintptr
	quotaPagedPoolUsage        uintptr
	quotaPeakNonPagedPoolUsage uintptr
	quotaNonPagedPoolUsage     uintptr
	pagefileUsage              uintptr
	peakPagefileUsage          uintptr
}

type unicodeString struct {
	length, maximumLength uint16
	buffer                uintptr
}

type procEntry struct {
	pid, ppid, threads int
	name               string
}

func snapshot() ([]procEntry, error) {
	h, err := syscall.CreateToolhelp32Snapshot(th32csSnapProcess, 0)
	if err != nil {
		return nil, err
	}
	defer syscall.CloseHandle(h)
	var e syscall.ProcessEntry32
	e.Size = uint32(unsafe.Sizeof(e))
	out := []procEntry{}
	for err = syscall.Process32First(h, &e); err == nil; err = syscall.Process32Next(h, &e) {
		out = append(out, procEntry{pid: int(e.ProcessID), ppid: int(e.ParentProcessID),
			threads: int(e.Threads), name: syscall.UTF16ToString(e.ExeFile[:])})
	}
	return out, nil
}

func openProcess(access uint32, pid int) (syscall.Handle, error) {
	return syscall.OpenProcess(access, false, uint32(pid))
}

func processImage(h syscall.Handle) string {
	buf := make([]uint16, 1024)
	n := uint32(len(buf))
	r, _, _ := procQueryFullProcessImageName.Call(uintptr(h), 0, uintptr(unsafe.Pointer(&buf[0])), uintptr(unsafe.Pointer(&n)))
	if r == 0 {
		return ""
	}
	return syscall.UTF16ToString(buf[:n])
}

// processCommandLine uses NtQueryInformationProcess(ProcessCommandLineInformation), Windows 8.1+.
func processCommandLine(h syscall.Handle) string {
	proc := ntdll.NewProc("NtQueryInformationProcess")
	size := uint32(2048)
	for tries := 0; tries < 4; tries++ {
		buf := make([]byte, size)
		var ret uint32
		st, _, _ := proc.Call(uintptr(h), processCommandLineInformation, uintptr(unsafe.Pointer(&buf[0])),
			uintptr(size), uintptr(unsafe.Pointer(&ret)))
		if uint32(st) == statusInfoLengthMismatch {
			size = ret + 64
			continue
		}
		if st != 0 {
			return ""
		}
		// UNICODE_STRING { USHORT Length; USHORT MaximumLength; PWSTR Buffer; } at the start of buf;
		// Buffer points inside buf, so read the text by offset instead of through a raw pointer.
		us := (*unicodeString)(unsafe.Pointer(&buf[0]))
		off := int(us.buffer - uintptr(unsafe.Pointer(&buf[0])))
		if us.length == 0 || off < 0 || off+int(us.length) > len(buf) {
			return ""
		}
		u16 := make([]uint16, us.length/2)
		for i := range u16 {
			u16[i] = uint16(buf[off+2*i]) | uint16(buf[off+2*i+1])<<8
		}
		return syscall.UTF16ToString(u16)
	}
	return ""
}

var sidNames sync.Map

func processUser(h syscall.Handle) string {
	var tok syscall.Token
	if syscall.OpenProcessToken(h, syscall.TOKEN_QUERY, &tok) != nil {
		return ""
	}
	defer tok.Close()
	tu, err := tok.GetTokenUser()
	if err != nil {
		return ""
	}
	sidStr, err := tu.User.Sid.String()
	if err != nil {
		return ""
	}
	if v, ok := sidNames.Load(sidStr); ok {
		return v.(string)
	}
	name := sidStr
	if acc, dom, _, err := tu.User.Sid.LookupAccount(""); err == nil {
		name = dom + `\` + acc
	}
	sidNames.Store(sidStr, name)
	return name
}

type procTimes struct {
	created  float64 // unix seconds
	cpu      float64 // seconds
	user, ks float64
}

func processTimes(h syscall.Handle) (procTimes, bool) {
	var c, e, k, u syscall.Filetime
	if syscall.GetProcessTimes(h, &c, &e, &k, &u) != nil {
		return procTimes{}, false
	}
	kernel := float64(filetimeToUint64(k)) / 1e7
	user := float64(filetimeToUint64(u)) / 1e7
	return procTimes{created: float64(c.Nanoseconds()) / 1e9, cpu: kernel + user, user: user, ks: kernel}, true
}

func processRSS(h syscall.Handle) uint64 {
	var m processMemoryCounters
	m.cb = uint32(unsafe.Sizeof(m))
	if r, _, _ := procGetProcessMemoryInfo.Call(uintptr(h), uintptr(unsafe.Pointer(&m)), uintptr(m.cb)); r == 0 {
		return 0
	}
	return uint64(m.workingSetSize)
}

func priorityName(cls uint32) any {
	for k, v := range winPriority {
		if v == cls {
			return k
		}
	}
	return nil
}

func listProcs(t *procTracker) ([]M, error) {
	entries, err := snapshot()
	if err != nil {
		return nil, err
	}
	total, _, _, _ := memInfo()
	now := time.Now()
	t.mu.Lock()
	defer t.mu.Unlock()
	seen := map[int]bool{}
	rows := make([]M, 0, len(entries))
	for _, e := range entries {
		row := M{"pid": e.pid, "ppid": e.ppid, "name": e.name, "user": "", "cpu": 0.0, "rss": uint64(0),
			"mem": 0.0, "status": "running", "started": nil, "exe": "", "cmdline": "", "threads": e.threads, "nice": nil}
		if h, err := openProcess(processQueryLimitedInformation, e.pid); err == nil {
			if pt, ok := processTimes(h); ok {
				row["cpu"] = t.percent(e.pid, pt.cpu, now, seen)
				if pt.created > 0 {
					row["started"] = pt.created
				}
			}
			rss := processRSS(h)
			row["rss"] = rss
			if total > 0 {
				row["mem"] = float64(int64(10000*float64(rss)/float64(total))) / 100
			}
			row["exe"] = processImage(h)
			row["cmdline"] = processCommandLine(h)
			row["user"] = processUser(h)
			if cls, _, _ := procGetPriorityClass.Call(uintptr(h)); cls != 0 {
				row["nice"] = int(cls)
			}
			syscall.CloseHandle(h)
		}
		rows = append(rows, row)
	}
	t.forget(seen)
	return rows, nil
}

func procDetails(pid int) (M, error) {
	entries, err := snapshot()
	if err != nil {
		return nil, err
	}
	var me *procEntry
	children := []int{}
	for i := range entries {
		if entries[i].pid == pid {
			me = &entries[i]
		}
		if entries[i].ppid == pid && entries[i].pid != pid {
			children = append(children, entries[i].pid)
		}
	}
	if me == nil {
		return nil, fmt.Errorf("NoSuchProcess: process %d not found", pid)
	}
	d := M{"pid": pid, "name": me.name, "ppid": me.ppid, "threads": me.threads, "children": children,
		"status": "running", "cwd": "<not available on Windows>", "environ": "<not available on Windows>",
		"open_files": "<not available on Windows>", "connections": "<use 'netstat -ano' in the terminal>"}
	h, err := openProcess(processQueryLimitedInformation, pid)
	if err != nil {
		d["exe"], d["user"] = "<AccessDenied>", "<AccessDenied>"
		return d, nil
	}
	defer syscall.CloseHandle(h)
	d["exe"] = processImage(h)
	d["cmdline"] = processCommandLine(h)
	d["user"] = processUser(h)
	if pt, ok := processTimes(h); ok {
		d["started"] = pt.created
		d["cpu_times"] = M{"user": pt.user, "system": pt.ks}
	}
	d["memory"] = M{"rss": processRSS(h)}
	if cls, _, _ := procGetPriorityClass.Call(uintptr(h)); cls != 0 {
		d["priority"] = priorityName(uint32(cls))
	}
	if d["exe"] == "" {
		d["exe"] = filepath.Base(me.name)
	}
	return d, nil
}

func killProc(pid int, force bool) error {
	h, err := openProcess(processTerminate, pid)
	if err != nil {
		return fmt.Errorf("AccessDenied: %w", err)
	}
	defer syscall.CloseHandle(h)
	return syscall.TerminateProcess(h, 1)
}

func procAlive(pid int) bool {
	h, err := openProcess(synchronize|processQueryLimitedInformation, pid)
	if err != nil {
		return errors.Is(err, syscall.ERROR_ACCESS_DENIED) // exists but protected
	}
	defer syscall.CloseHandle(h)
	ev, _ := syscall.WaitForSingleObject(h, 0)
	return ev == syscall.WAIT_TIMEOUT
}

func suspendResume(pid int, proc *syscall.LazyProc) error {
	h, err := openProcess(processSuspendResume, pid)
	if err != nil {
		return fmt.Errorf("AccessDenied: %w", err)
	}
	defer syscall.CloseHandle(h)
	if st, _, _ := proc.Call(uintptr(h)); st != 0 {
		return fmt.Errorf("NTSTATUS 0x%08X", uint32(st))
	}
	return nil
}

func suspendProc(pid int) error { return suspendResume(pid, procNtSuspendProcess) }
func resumeProc(pid int) error  { return suspendResume(pid, procNtResumeProcess) }

func setPriority(pid int, level string) error {
	h, err := openProcess(processSetInformation, pid)
	if err != nil {
		return fmt.Errorf("AccessDenied: %w", err)
	}
	defer syscall.CloseHandle(h)
	if r, _, e := procSetPriorityClass.Call(uintptr(h), uintptr(winPriority[level])); r == 0 {
		return e
	}
	return nil
}

func configureStart(cmd *exec.Cmd, command string, hidden bool) {
	comspec := "cmd.exe"
	if p, err := exec.LookPath("cmd.exe"); err == nil {
		comspec = p
	}
	cmd.Path = comspec
	cmd.Args = []string{comspec}
	flags := uint32(createNewProcessGroup)
	if hidden {
		flags |= createNoWindow
	}
	// same quoting as Python's subprocess(shell=True): cmd.exe /c "<command>"
	cmd.SysProcAttr = &syscall.SysProcAttr{CmdLine: `cmd.exe /c "` + command + `"`, HideWindow: hidden, CreationFlags: flags}
}
'@

W 'agent-go\internal\agent\procs_darwin.go' @'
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
'@

W 'agent-go\internal\agent\files.go' @'
package agent

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"time"
)

const (
	maxChunk = 4 * 1024 * 1024
	maxWalk  = 200000
)

func expandPath(p string) (string, error) {
	if p == "" {
		return "", errors.New("empty path")
	}
	if p == "~" || strings.HasPrefix(p, "~/") || strings.HasPrefix(p, `~\`) {
		home, _ := os.UserHomeDir()
		p = filepath.Join(home, p[1:])
	}
	return filepath.Abs(p)
}

func fileEntry(dir, name string) M {
	full := filepath.Join(dir, name)
	lst, err := os.Lstat(full)
	if err != nil {
		return M{"name": name, "dir": false, "size": 0, "mtime": 0, "mode": "?", "link": false,
			"hidden": strings.HasPrefix(name, "."), "error": err.Error()}
	}
	st := lst
	isLink := lst.Mode()&fs.ModeSymlink != 0
	if isLink {
		if s2, err := os.Stat(full); err == nil {
			st = s2
		}
	}
	hidden := strings.HasPrefix(name, ".") || isHiddenAttr(st)
	return M{"name": name, "dir": st.IsDir(), "size": st.Size(),
		"mtime": float64(st.ModTime().UnixNano()) / 1e9, "mode": modeString(st.Mode()),
		"link": isLink, "hidden": hidden}
}

// modeString renders like Python's stat.filemode(): "drwxr-xr-x", "-rw-r--r--".
func modeString(m fs.FileMode) string {
	s := m.Perm().String() // "-rwxr-xr-x"
	if m.IsDir() {
		return "d" + s[1:]
	}
	if m&fs.ModeSymlink != 0 {
		return "l" + s[1:]
	}
	return s
}

func rootsList() M {
	home, _ := os.UserHomeDir()
	out := []M{{"path": home, "label": "Home (" + home + ")"}}
	if runtime.GOOS == "windows" {
		for _, d := range diskList() {
			out = append(out, M{"path": d["mount"], "label": fmt.Sprintf("%v (%v)", d["mount"], d["fstype"])})
		}
	} else {
		out = append(out, M{"path": "/", "label": "/"})
		for _, d := range diskList() {
			m, _ := d["mount"].(string)
			if m != "/" && !strings.HasPrefix(m, "/snap") && !strings.HasPrefix(m, "/boot/efi") &&
				!strings.HasPrefix(m, "/System/Volumes") {
				out = append(out, M{"path": m, "label": m})
			}
		}
	}
	return M{"roots": out, "home": home, "sep": string(os.PathSeparator)}
}

func listDir(path string) (M, error) {
	p, err := expandPath(path)
	if err != nil {
		return nil, err
	}
	f, err := os.Open(p)
	if err != nil {
		return nil, err
	}
	names, err := f.Readdirnames(-1)
	f.Close()
	if err != nil {
		return nil, err
	}
	entries := make([]M, 0, len(names))
	for _, n := range names {
		entries = append(entries, fileEntry(p, n))
	}
	sort.SliceStable(entries, func(i, j int) bool {
		di, dj := entries[i]["dir"].(bool), entries[j]["dir"].(bool)
		if di != dj {
			return di
		}
		return strings.ToLower(entries[i]["name"].(string)) < strings.ToLower(entries[j]["name"].(string))
	})
	parent := filepath.Dir(p)
	return M{"path": p, "parent": parent, "entries": entries}, nil
}

func readChunk(path string, offset, length int64) (M, []byte, error) {
	p, err := expandPath(path)
	if err != nil {
		return nil, nil, err
	}
	if length < 0 {
		length = 0
	}
	if length > maxChunk {
		length = maxChunk
	}
	f, err := os.Open(p)
	if err != nil {
		return nil, nil, err
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return nil, nil, err
	}
	buf := make([]byte, length)
	n, err := f.ReadAt(buf, offset)
	if err != nil && err != io.EOF {
		return nil, nil, err
	}
	return M{"size": st.Size(), "offset": offset, "eof": offset+int64(n) >= st.Size()}, buf[:n], nil
}

func writeChunk(path string, offset int64, data []byte, truncate bool, mtime float64) (M, error) {
	p, err := expandPath(path)
	if err != nil {
		return nil, err
	}
	var f *os.File
	if truncate && offset == 0 {
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			return nil, err
		}
		f, err = os.Create(p)
	} else {
		f, err = os.OpenFile(p, os.O_WRONLY, 0)
	}
	if err != nil {
		return nil, err
	}
	if _, err := f.WriteAt(data, offset); err != nil {
		f.Close()
		return nil, err
	}
	if err := f.Close(); err != nil {
		return nil, err
	}
	if mtime > 0 {
		t := time.Unix(0, int64(mtime*1e9))
		_ = os.Chtimes(p, t, t)
	}
	return M{"written": len(data)}, nil
}

func walkDir(path string) (M, error) {
	root, err := expandPath(path)
	if err != nil {
		return nil, err
	}
	files, dirs := []M{}, []string{}
	err = filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil || p == root {
			return nil // skip unreadable entries, like os.walk
		}
		rel, _ := filepath.Rel(root, p)
		rel = filepath.ToSlash(rel)
		if d.IsDir() {
			dirs = append(dirs, rel)
			return nil
		}
		if !d.Type().IsRegular() {
			return nil
		}
		info, err := d.Info()
		if err != nil {
			return nil
		}
		files = append(files, M{"rel": rel, "size": info.Size()})
		if len(files) > maxWalk {
			return errors.New("too many files to transfer as a folder")
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return M{"path": root, "files": files, "dirs": dirs}, nil
}

func deletePath(path string, recursive bool) error {
	p, err := expandPath(path)
	if err != nil {
		return err
	}
	st, err := os.Lstat(p)
	if err != nil {
		return err
	}
	if st.IsDir() && recursive {
		return os.RemoveAll(p)
	}
	return os.Remove(p)
}

func fileHash(path string) (M, error) {
	p, err := expandPath(path)
	if err != nil {
		return nil, err
	}
	f, err := os.Open(p)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return nil, err
	}
	return M{"sha256": hex.EncodeToString(h.Sum(nil))}, nil
}

func movePath(src, dst string) error {
	s, err := expandPath(src)
	if err != nil {
		return err
	}
	d, err := expandPath(dst)
	if err != nil {
		return err
	}
	if st, err := os.Stat(d); err == nil && st.IsDir() {
		d = filepath.Join(d, filepath.Base(s)) // like shutil.move into a directory
	}
	return os.Rename(s, d)
}

func registerFiles(a *Agent) {
	guarded := func(capability, name string, fn func(p M, payload []byte) (M, []byte, error)) {
		a.Method(name, capability, func(s *Session, p M, payload []byte) (M, []byte, error) {
			if err := s.Require("files", operatorOf(p)); err != nil {
				return nil, nil, err
			}
			return fn(p, payload)
		})
	}
	guarded("files", "fs.roots", func(p M, _ []byte) (M, []byte, error) { return rootsList(), nil, nil })
	guarded("", "fs.list", func(p M, _ []byte) (M, []byte, error) {
		r, err := listDir(pStr(p, "path", ""))
		return r, nil, err
	})
	guarded("", "fs.stat", func(p M, _ []byte) (M, []byte, error) {
		full, err := expandPath(pStr(p, "path", ""))
		if err != nil {
			return nil, nil, err
		}
		e := fileEntry(filepath.Dir(full), filepath.Base(full))
		if msg, bad := e["error"].(string); bad {
			return nil, nil, errors.New(msg)
		}
		return e, nil, nil
	})
	guarded("", "fs.read", func(p M, _ []byte) (M, []byte, error) {
		return readChunk(pStr(p, "path", ""), pInt(p, "offset", 0), pInt(p, "length", 512*1024))
	})
	guarded("", "fs.write", func(p M, payload []byte) (M, []byte, error) {
		r, err := writeChunk(pStr(p, "path", ""), pInt(p, "offset", 0), payload, pBool(p, "truncate"), pFloat(p, "mtime", 0))
		return r, nil, err
	})
	guarded("", "fs.mkdir", func(p M, _ []byte) (M, []byte, error) {
		full, err := expandPath(pStr(p, "path", ""))
		if err != nil {
			return nil, nil, err
		}
		return M{}, nil, os.MkdirAll(full, 0o755)
	})
	guarded("", "fs.delete", func(p M, _ []byte) (M, []byte, error) {
		return M{}, nil, deletePath(pStr(p, "path", ""), pBool(p, "recursive"))
	})
	guarded("", "fs.rename", func(p M, _ []byte) (M, []byte, error) {
		return M{}, nil, movePath(pStr(p, "src", ""), pStr(p, "dst", ""))
	})
	guarded("", "fs.walk", func(p M, _ []byte) (M, []byte, error) {
		r, err := walkDir(pStr(p, "path", ""))
		return r, nil, err
	})
	guarded("", "fs.hash", func(p M, _ []byte) (M, []byte, error) {
		r, err := fileHash(pStr(p, "path", ""))
		return r, nil, err
	})
}
'@

W 'agent-go\internal\agent\fileattr_windows.go' @'
//go:build windows

package agent

import (
	"io/fs"
	"syscall"
)

func isHiddenAttr(st fs.FileInfo) bool {
	if d, ok := st.Sys().(*syscall.Win32FileAttributeData); ok {
		return d.FileAttributes&syscall.FILE_ATTRIBUTE_HIDDEN != 0
	}
	return false
}
'@

W 'agent-go\internal\agent\fileattr_other.go' @'
//go:build !windows

package agent

import "io/fs"

func isHiddenAttr(st fs.FileInfo) bool { return false }
'@

W 'agent-go\internal\agent\shell.go' @'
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
'@

W 'agent-go\internal\agent\shell_unix.go' @'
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
'@

W 'agent-go\internal\agent\shell_windows.go' @'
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
'@

W 'agent-go\internal\agent\pty_linux.go' @'
//go:build linux

package agent

import (
	"fmt"
	"os"
	"syscall"
	"unsafe"
)

// openPTY allocates a pseudo-terminal pair through /dev/ptmx (no cgo).
func openPTY() (*os.File, *os.File, error) {
	master, err := os.OpenFile("/dev/ptmx", os.O_RDWR|syscall.O_NOCTTY|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, nil, err
	}
	var n uint32
	if err := ioctl(master.Fd(), syscall.TIOCGPTN, uintptr(unsafe.Pointer(&n))); err != nil {
		master.Close()
		return nil, nil, err
	}
	var unlock int32
	if err := ioctl(master.Fd(), syscall.TIOCSPTLCK, uintptr(unsafe.Pointer(&unlock))); err != nil {
		master.Close()
		return nil, nil, err
	}
	slave, err := os.OpenFile(fmt.Sprintf("/dev/pts/%d", n), os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		master.Close()
		return nil, nil, err
	}
	return master, slave, nil
}
'@

W 'agent-go\internal\agent\pty_darwin.go' @'
//go:build darwin

package agent

import (
	"bytes"
	"os"
	"syscall"
	"unsafe"
)

// macOS pseudo-terminal ioctls (from <sys/ttycom.h>).
const (
	tiocptygrant = 0x20007454
	tiocptyunlk  = 0x20007452
	tiocptygname = 0x40807453
)

// openPTY allocates a pseudo-terminal pair through /dev/ptmx (no cgo).
func openPTY() (*os.File, *os.File, error) {
	master, err := os.OpenFile("/dev/ptmx", os.O_RDWR|syscall.O_NOCTTY|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, nil, err
	}
	if err := ioctl(master.Fd(), tiocptygrant, 0); err != nil {
		master.Close()
		return nil, nil, err
	}
	if err := ioctl(master.Fd(), tiocptyunlk, 0); err != nil {
		master.Close()
		return nil, nil, err
	}
	name := make([]byte, 128)
	if err := ioctl(master.Fd(), tiocptygname, uintptr(unsafe.Pointer(&name[0]))); err != nil {
		master.Close()
		return nil, nil, err
	}
	if i := bytes.IndexByte(name, 0); i >= 0 {
		name = name[:i]
	}
	slave, err := os.OpenFile(string(name), os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		master.Close()
		return nil, nil, err
	}
	return master, slave, nil
}
'@

W 'tests\test_conformance.py' @'
"""Protocol conformance tests: the same checks against every agent implementation.

Each agent runs as a real subprocess (exactly as deployed) and talks TLS to a real
ConsoleServer.  Agents tested:
  * python : python -m remotecare.agent                     (always)
  * go     : agent-go/dist/remotecare-agent-<os>-<arch>[.exe] or $RC_GO_AGENT   (if built)

Build the Go agent first:   cd agent-go && go build -o dist/<name> ./cmd/remotecare-agent
"""
import asyncio
import contextlib
import json
import os
import platform
import subprocess
import sys
import time
from pathlib import Path

import pytest

from remotecare.common.enroll import make_code
from remotecare.common.protocol import RemoteError
from remotecare.console import transfers
from remotecare.console.server import ConsoleServer
from remotecare.console.settings import ConsoleSettings

ROOT = Path(__file__).resolve().parents[1]


def go_agent_path():
    if os.environ.get("RC_GO_AGENT"):
        return Path(os.environ["RC_GO_AGENT"])
    arch = {"x86_64": "amd64", "amd64": "amd64", "aarch64": "arm64", "arm64": "arm64"}.get(
        platform.machine().lower(), platform.machine().lower())
    osname = {"win32": "windows", "darwin": "macos"}.get(sys.platform, "linux")
    dist = ROOT / "agent-go" / "dist"
    candidates = [dist / ("remotecare-agent.exe" if osname == "windows" else f"remotecare-agent-{osname}-{arch}"),
                  dist / f"remotecare-agent-{osname}-{arch}.exe", dist / "remotecare-agent"]
    return next((c for c in candidates if c.exists()), None)


AGENTS = ["python"] + (["go"] if go_agent_path() else [])


def agent_argv(kind):
    if kind == "python":
        return [sys.executable, "-m", "remotecare.agent"]
    return [str(go_agent_path())]


@contextlib.asynccontextmanager
async def running(tmp_path, kind, extra_args=(), config=None, env_extra=None):
    settings = ConsoleSettings.load_or_create(tmp_path / "console")
    settings.port, settings.bind = 0, "127.0.0.1"
    server = ConsoleServer(tmp_path / "console", settings)
    await server.start()
    connected = asyncio.Event()
    server.on_connect.append(lambda c: connected.set())
    home = tmp_path / "home"
    home.mkdir(exist_ok=True)
    env = dict(os.environ, PYTHONPATH=str(ROOT), XDG_CONFIG_HOME=str(home / ".config"),
               LOCALAPPDATA=str(home / "AppData"), REMOTECARE_CONSENT=os.environ.get("REMOTECARE_CONSENT", "allow"))
    env.update(env_extra or {})
    # with an explicit config, the code must not carry a consent list (it would override the config)
    code = make_code(f"127.0.0.1:{server.port}", server.fingerprint, settings.secret,
                     None if config is not None else [], "Conformance")
    argv = agent_argv(kind) + ["--enroll", code, "--name", f"conf-{kind}"]
    if config is not None:
        cfg_path = tmp_path / "agent.json"
        cfg_path.write_text(json.dumps(config))
        argv += ["--config", str(cfg_path)]
    argv += list(extra_args)
    log = open(tmp_path / f"agent-{kind}.log", "w")
    proc = subprocess.Popen(argv, env=env, cwd=str(ROOT), stdout=log, stderr=subprocess.STDOUT)
    try:
        yield server, connected, proc
    finally:
        proc.terminate()
        try:
            proc.wait(10)
        except subprocess.TimeoutExpired:
            proc.kill()
        log.close()
        await server.stop()


async def connect(server, connected):
    await asyncio.wait_for(connected.wait(), 20)
    return next(iter(server.agents.values()))


def run(coro):
    return asyncio.run(asyncio.wait_for(coro, 120))


@pytest.mark.parametrize("kind", AGENTS)
def test_handshake_info_and_identity(tmp_path, kind):
    async def main():
        async with running(tmp_path, kind) as (server, connected, proc):
            conn = await connect(server, connected)
            info = conn.info
            assert info["name"] == f"conf-{kind}"
            assert info["group"] == "Conformance"
            assert info["protocol"] == 1
            assert {"sysinfo", "processes", "files", "shell"} <= set(info["capabilities"])
            assert set(info["policy"]) >= {"processes", "files", "shell", "view", "control", "consent_for"}
            assert server.known.token(conn.id), "console must have issued an identity token"
            first_id = conn.id
            # identity token persisted -> reconnecting as the same machine works
            await conn.close()
            connected.clear()
            conn2 = await connect(server, connected)
            assert conn2.id == first_id
            # status events arrive
            for _ in range(100):
                if conn2.status:
                    break
                await asyncio.sleep(0.1)
            assert {"mem", "uptime", "users"} <= set(conn2.status)
    run(main())


@pytest.mark.parametrize("kind", AGENTS)
def test_sysinfo_shape(tmp_path, kind):
    async def main():
        async with running(tmp_path, kind) as (server, connected, proc):
            conn = await connect(server, connected)
            info, _ = await conn.request("sys.info")
            for key in ("hostname", "platform", "system", "machine", "processor", "cpu_logical", "mem_total",
                        "mem_used", "mem_percent", "boot_time", "disks", "network", "users", "agent_version",
                        "agent_pid"):
                assert key in info, key
            assert info["cpu_logical"] >= 1 and info["mem_total"] > 0
            assert 0 < info["boot_time"] <= time.time()
            assert isinstance(info["disks"], list) and info["disks"], "at least one disk"
            assert {"device", "mount", "total", "free", "percent"} <= set(info["disks"][0])
            assert any(n["addresses"] for n in info["network"])
            pong, _ = await conn.request("agent.ping")
            assert abs(pong["time"] - time.time()) < 60
    run(main())


@pytest.mark.parametrize("kind", AGENTS)
def test_processes(tmp_path, kind):
    import psutil

    async def main():
        async with running(tmp_path, kind) as (server, connected, proc):
            conn = await connect(server, connected)
            res, _ = await conn.request("proc.list")
            rows = res["processes"]
            assert any(r["pid"] == os.getpid() for r in rows), "the test process must be listed"
            me = next(r for r in rows if r["pid"] == os.getpid())
            assert "python" in me["name"].lower()
            assert me["rss"] > 0 and me["ppid"] > 0 or sys.platform == "win32"
            assert res["self_pid"] == proc.pid
            # start a child, suspend/resume/priority/details/kill it
            cmd = f'"{sys.executable}" -c "import time; time.sleep(60)"'
            started, _ = await conn.request("proc.start", {"command": cmd})
            await asyncio.sleep(1.0)
            pid = started["pid"]
            kids = psutil.Process(pid).children(recursive=True)
            target = kids[0].pid if kids else pid
            await conn.request("proc.suspend", {"pid": target})
            if sys.platform != "win32":
                for _ in range(40):
                    if psutil.Process(target).status() == psutil.STATUS_STOPPED:
                        break
                    await asyncio.sleep(0.05)
                assert psutil.Process(target).status() == psutil.STATUS_STOPPED
            await conn.request("proc.resume", {"pid": target})
            await conn.request("proc.priority", {"pid": target, "level": "below_normal"})
            expected = psutil.BELOW_NORMAL_PRIORITY_CLASS if sys.platform == "win32" else 10
            assert psutil.Process(target).nice() == expected
            with pytest.raises(RemoteError):
                await conn.request("proc.priority", {"pid": target, "level": "ludicrous"})
            det, _ = await conn.request("proc.details", {"pid": target})
            assert "python" in str(det["name"]).lower() and det["pid"] == target
            res, _ = await conn.request("proc.kill", {"pid": pid, "tree": True})
            assert not res["alive"] and pid in res["killed"]
            assert not psutil.pid_exists(target) or psutil.Process(target).status() == psutil.STATUS_ZOMBIE
            with pytest.raises(RemoteError):
                await conn.request("proc.kill", {"pid": 999999999})
            with pytest.raises(RemoteError, match="itself"):
                await conn.request("proc.kill", {"pid": proc.pid})
    run(main())


@pytest.mark.parametrize("kind", AGENTS)
def test_files(tmp_path, kind):
    async def main():
        async with running(tmp_path, kind) as (server, connected, proc):
            conn = await connect(server, connected)
            roots, _ = await conn.request("fs.roots")
            assert roots["roots"] and roots["sep"] == os.sep and roots["home"]
            remote = tmp_path / "remote"
            await conn.request("fs.mkdir", {"path": str(remote / "sub")})
            big = tmp_path / "big.bin"
            big.write_bytes(os.urandom(3 * 1024 * 1024 + 12345))
            await transfers.upload_file(conn, big, str(remote / "sub" / "big.bin"))
            assert (remote / "sub" / "big.bin").read_bytes() == big.read_bytes()
            assert abs((remote / "sub" / "big.bin").stat().st_mtime - big.stat().st_mtime) < 2
            back = tmp_path / "back.bin"
            await transfers.download_file(conn, str(remote / "sub" / "big.bin"), back)
            assert back.read_bytes() == big.read_bytes()
            (remote / "empty.txt").write_bytes(b"")
            (remote / ".hidden").write_text("x")
            listing, _ = await conn.request("fs.list", {"path": str(remote)})
            names = [e["name"] for e in listing["entries"]]
            assert names[0] == "sub" and set(names) == {"sub", "empty.txt", ".hidden"}
            ent = {e["name"]: e for e in listing["entries"]}
            assert ent["sub"]["dir"] and not ent["empty.txt"]["dir"] and ent[".hidden"]["hidden"]
            assert ent["sub"]["mode"].startswith("d")
            st, _ = await conn.request("fs.stat", {"path": str(remote / "sub" / "big.bin")})
            assert st["size"] == big.stat().st_size
            h, _ = await conn.request("fs.hash", {"path": str(remote / "sub" / "big.bin")})
            import hashlib
            assert h["sha256"] == hashlib.sha256(big.read_bytes()).hexdigest()
            await transfers.download_tree(conn, str(remote), tmp_path / "tree", os.sep)
            assert (tmp_path / "tree" / "sub" / "big.bin").read_bytes() == big.read_bytes()
            await conn.request("fs.rename", {"src": str(remote / "empty.txt"), "dst": str(remote / "renamed.txt")})
            assert (remote / "renamed.txt").exists()
            await conn.request("fs.delete", {"path": str(remote), "recursive": True})
            assert not remote.exists()
            with pytest.raises(RemoteError):
                await conn.request("fs.list", {"path": str(remote)})
    run(main())


@pytest.mark.parametrize("kind", AGENTS)
def test_shell(tmp_path, kind):
    async def main():
        async with running(tmp_path, kind) as (server, connected, proc):
            conn = await connect(server, connected)
            out, got, exited = [], asyncio.Event(), asyncio.Event()

            def on_evt(c, ev, data, payload):
                if ev == "shell.output":
                    out.append(payload.decode("utf-8"))
                    if "HELLO_42" in "".join(out):
                        got.set()
                elif ev == "shell.exit":
                    exited.set()
            server.on_event.append(on_evt)
            res, _ = await conn.request("shell.open", {"cols": 80, "rows": 24})
            cmd = b"echo HELLO_%COMPUTERNAME:~0,0%42\n" if sys.platform == "win32" else b"echo HELLO_$((40+2))\n"
            await conn.notify("shell.input", {"session": res["session"]}, cmd)
            await asyncio.wait_for(got.wait(), 15)
            await conn.notify("shell.input", {"session": res["session"]}, b"exit\n")
            await asyncio.wait_for(exited.wait(), 15)
    run(main())


@pytest.mark.parametrize("kind", AGENTS)
def test_policy_enforced_by_agent(tmp_path, kind):
    config = {"policy": {"allow_processes": True, "allow_files": True, "allow_shell": False,
                         "allow_view": True, "allow_control": True, "consent_for": ["files"],
                         "consent_timeout": 5, "consent_fallback": "deny", "notify_user": False}}

    async def main():
        async with running(tmp_path, kind, config=config, env_extra={"REMOTECARE_CONSENT": "deny"}) as (
                server, connected, proc):
            conn = await connect(server, connected)
            assert conn.info["policy"]["shell"] is False
            with pytest.raises(RemoteError, match="disabled"):
                await conn.request("shell.open")
            with pytest.raises(RemoteError, match="denied"):
                await conn.request("fs.roots")
            await conn.request("proc.list")      # not in consent_for -> allowed
    run(main())


@pytest.mark.parametrize("kind", AGENTS)
def test_heartbeat(tmp_path, kind, monkeypatch):
    import remotecare.console.server as srvmod
    monkeypatch.setattr(srvmod, "PING_INTERVAL", 0.3)
    monkeypatch.setattr(srvmod, "IDLE_TIMEOUT", 1.5)

    async def main():
        async with running(tmp_path, kind) as (server, connected, proc):
            conn = await connect(server, connected)
            await asyncio.sleep(3.0)            # agent must answer pings to stay connected
            assert conn.id in server.agents and server.agents[conn.id] is conn
    run(main())


@pytest.mark.parametrize("kind", AGENTS)
def test_wrong_pin_refused(tmp_path, kind):
    async def main():
        settings = ConsoleSettings.load_or_create(tmp_path / "console")
        settings.port, settings.bind = 0, "127.0.0.1"
        server = ConsoleServer(tmp_path / "console", settings)
        await server.start()
        env = dict(os.environ, PYTHONPATH=str(ROOT), XDG_CONFIG_HOME=str(tmp_path / "cfg"),
                   LOCALAPPDATA=str(tmp_path / "cfg"))
        code = make_code(f"127.0.0.1:{server.port}", "AA:" * 31 + "AA", settings.secret, [])
        p = subprocess.Popen(agent_argv(kind) + ["--enroll", code], env=env, cwd=str(ROOT),
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        await asyncio.sleep(3)
        assert not server.agents
        p.terminate()
        out = p.communicate(timeout=10)[0].decode(errors="replace")
        assert "fingerprint" in out.lower(), out
        await server.stop()
    run(main())
'@

Write-Host "PART 8: Go agent (2 of 2) + conformance tests - done" -ForegroundColor Green
