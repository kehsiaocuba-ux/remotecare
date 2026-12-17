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
