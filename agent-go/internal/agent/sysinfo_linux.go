//go:build linux

package agent

import (
	"bytes"
	"encoding/binary"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

func readFile(p string) string {
	b, err := os.ReadFile(p)
	if err != nil {
		return ""
	}
	return string(b)
}

func osRelease() (name, version, pretty string) {
	for _, line := range strings.Split(readFile("/etc/os-release"), "\n") {
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		v = strings.Trim(v, `"`)
		switch k {
		case "NAME":
			name = v
		case "VERSION_ID":
			version = v
		case "PRETTY_NAME":
			pretty = v
		}
	}
	return
}

func utsField(f [65]int8) string {
	b := make([]byte, 0, 65)
	for _, c := range f {
		if c == 0 {
			break
		}
		b = append(b, byte(c))
	}
	return string(b)
}

func uname() (release, version, machine string) {
	var u syscall.Utsname
	if err := syscall.Uname(&u); err != nil {
		return "", "", ""
	}
	return utsField(u.Release), utsField(u.Version), utsField(u.Machine)
}

func osVersionString() string {
	_, _, pretty := osRelease()
	rel, _, _ := uname()
	if pretty != "" {
		return pretty + " (Linux " + rel + ")"
	}
	return "Linux-" + rel
}

func platformInfo() (string, string, string, string) {
	rel, ver, mach := uname()
	platform := "Linux-" + rel + "-" + mach
	if _, _, pretty := osRelease(); pretty != "" {
		platform += " (" + pretty + ")"
	}
	return platform, "Linux", rel, ver
}

func cpuInfo() (string, int, int, float64) {
	model := ""
	mhz := 0.0
	cores := map[string]bool{}
	phys, core := "", ""
	for _, line := range strings.Split(readFile("/proc/cpuinfo"), "\n") {
		k, v, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		k, v = strings.TrimSpace(k), strings.TrimSpace(v)
		switch k {
		case "model name", "Model", "Hardware":
			if model == "" {
				model = v
			}
		case "cpu MHz":
			if mhz == 0 {
				mhz, _ = strconv.ParseFloat(v, 64)
			}
		case "physical id":
			phys = v
		case "core id":
			core = v
			cores[phys+"/"+core] = true
		}
	}
	logical := countCPUs()
	physical := len(cores)
	if physical == 0 {
		physical = logical
	}
	if model == "" {
		_, _, model = uname()
	}
	return model, logical, physical, mhz
}

func countCPUs() int {
	n := 0
	for _, line := range strings.Split(readFile("/proc/stat"), "\n") {
		if strings.HasPrefix(line, "cpu") && len(line) > 3 && line[3] >= '0' && line[3] <= '9' {
			n++
		}
	}
	if n == 0 {
		n = 1
	}
	return n
}

var cpuSample struct {
	sync.Mutex
	idle, total uint64
	valid       bool
}

func readCPUTimes() (idle, total uint64) {
	line, _, _ := strings.Cut(readFile("/proc/stat"), "\n")
	fields := strings.Fields(line)
	for i, f := range fields[1:] {
		v, _ := strconv.ParseUint(f, 10, 64)
		total += v
		if i == 3 || i == 4 { // idle + iowait
			idle += v
		}
	}
	return
}

func cpuPercent(sample bool) float64 {
	cpuSample.Lock()
	defer cpuSample.Unlock()
	idle, total := readCPUTimes()
	if !cpuSample.valid && sample {
		cpuSample.Unlock()
		time.Sleep(200 * time.Millisecond)
		cpuSample.Lock()
		i2, t2 := readCPUTimes()
		cpuSample.idle, cpuSample.total, cpuSample.valid = i2, t2, true
		if t2 > total {
			return 100 * (1 - float64(i2-idle)/float64(t2-total))
		}
		return 0
	}
	pi, pt, valid := cpuSample.idle, cpuSample.total, cpuSample.valid
	cpuSample.idle, cpuSample.total, cpuSample.valid = idle, total, true
	if !valid || total <= pt {
		return 0
	}
	return 100 * (1 - float64(idle-pi)/float64(total-pt))
}

func memInfo() (total, avail, swapTotal, swapUsed uint64) {
	vals := map[string]uint64{}
	for _, line := range strings.Split(readFile("/proc/meminfo"), "\n") {
		k, v, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		f := strings.Fields(v)
		if len(f) == 0 {
			continue
		}
		n, _ := strconv.ParseUint(f[0], 10, 64)
		vals[k] = n * 1024
	}
	total = vals["MemTotal"]
	avail = vals["MemAvailable"]
	if avail == 0 {
		avail = vals["MemFree"] + vals["Buffers"] + vals["Cached"]
	}
	swapTotal = vals["SwapTotal"]
	swapUsed = swapTotal - vals["SwapFree"]
	return
}

var bootOnce struct {
	sync.Once
	t float64
}

func bootTime() float64 {
	bootOnce.Do(func() {
		for _, line := range strings.Split(readFile("/proc/stat"), "\n") {
			if strings.HasPrefix(line, "btime ") {
				v, _ := strconv.ParseFloat(strings.TrimSpace(line[6:]), 64)
				bootOnce.t = v
			}
		}
	})
	return bootOnce.t
}

func diskList() []M {
	nodev := map[string]bool{}
	for _, line := range strings.Split(readFile("/proc/filesystems"), "\n") {
		if strings.HasPrefix(line, "nodev") {
			nodev[strings.TrimSpace(line[5:])] = true
		}
	}
	out := []M{}
	seen := map[string]bool{}
	for _, line := range strings.Split(readFile("/proc/mounts"), "\n") {
		f := strings.Fields(line)
		if len(f) < 3 || nodev[f[2]] || seen[f[1]] || f[2] == "squashfs" {
			continue
		}
		mount := strings.ReplaceAll(f[1], `\040`, " ")
		var st syscall.Statfs_t
		if syscall.Statfs(mount, &st) != nil || st.Blocks == 0 {
			continue
		}
		seen[f[1]] = true
		bs := uint64(st.Bsize)
		total, free := st.Blocks*bs, st.Bavail*bs
		used := (st.Blocks - st.Bfree) * bs
		pct := 0.0
		if used+free > 0 {
			pct = round1(100 * float64(used) / float64(used+free))
		}
		out = append(out, M{"device": f[0], "mount": mount, "fstype": f[2], "total": total,
			"used": used, "free": free, "percent": pct})
	}
	return out
}

// utmp record layout on glibc (x86_64 and aarch64): 384 bytes.
func loggedUsers() []M {
	out := []M{}
	data, err := os.ReadFile("/var/run/utmp")
	if err != nil {
		return out
	}
	const size = 384
	cstr := func(b []byte) string {
		if i := bytes.IndexByte(b, 0); i >= 0 {
			b = b[:i]
		}
		return string(b)
	}
	for off := 0; off+size <= len(data); off += size {
		rec := data[off : off+size]
		if int32(binary.LittleEndian.Uint32(rec[0:4])) != 7 { // USER_PROCESS
			continue
		}
		out = append(out, M{
			"name":     cstr(rec[44:76]),
			"terminal": cstr(rec[8:40]),
			"host":     cstr(rec[76:332]),
			"started":  float64(int32(binary.LittleEndian.Uint32(rec[340:344]))),
		})
	}
	return out
}

func batteryInfo() M {
	matches, _ := filepath.Glob("/sys/class/power_supply/BAT*/capacity")
	if len(matches) == 0 {
		return nil
	}
	capa, err := strconv.ParseFloat(strings.TrimSpace(readFile(matches[0])), 64)
	if err != nil {
		return nil
	}
	status := strings.TrimSpace(readFile(filepath.Join(filepath.Dir(matches[0]), "status")))
	return M{"percent": capa, "plugged": status != "Discharging"}
}
