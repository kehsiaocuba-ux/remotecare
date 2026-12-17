//go:build darwin

package agent

import (
	"os/exec"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
)

func cmdOut(name string, args ...string) string {
	out, err := exec.Command(name, args...).Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

func sysctl(name string) string { return cmdOut("sysctl", "-n", name) }

func osVersionString() string {
	return "macOS " + cmdOut("sw_vers", "-productVersion")
}

func platformInfo() (string, string, string, string) {
	ver := cmdOut("sw_vers", "-productVersion")
	rel := sysctl("kern.osrelease")
	return "macOS-" + ver + "-" + machineArch(), "Darwin", rel, sysctl("kern.version")
}

func cpuInfo() (string, int, int, float64) {
	model := sysctl("machdep.cpu.brand_string")
	logical, _ := strconv.Atoi(sysctl("hw.logicalcpu"))
	physical, _ := strconv.Atoi(sysctl("hw.physicalcpu"))
	if logical == 0 {
		logical = runtime.NumCPU()
	}
	if physical == 0 {
		physical = logical
	}
	hz, _ := strconv.ParseFloat(sysctl("hw.cpufrequency"), 64)
	return model, logical, physical, hz / 1e6
}

// cpuPercent sums per-process CPU usage from ps (no cgo needed).
func cpuPercent(sample bool) float64 {
	total := 0.0
	for _, f := range strings.Fields(cmdOut("ps", "-A", "-o", "%cpu=")) {
		v, _ := strconv.ParseFloat(strings.ReplaceAll(f, ",", "."), 64)
		total += v
	}
	n := float64(runtime.NumCPU())
	if v := total / n; v < 100 {
		return v
	}
	return 100
}

var pageRe = regexp.MustCompile(`page size of (\d+) bytes`)

func memInfo() (total, avail, swapTotal, swapUsed uint64) {
	total, _ = strconv.ParseUint(sysctl("hw.memsize"), 10, 64)
	vm := cmdOut("vm_stat")
	page := uint64(4096)
	if m := pageRe.FindStringSubmatch(vm); m != nil {
		page, _ = strconv.ParseUint(m[1], 10, 64)
	}
	pages := map[string]uint64{}
	for _, line := range strings.Split(vm, "\n") {
		k, v, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		n, _ := strconv.ParseUint(strings.TrimSuffix(strings.TrimSpace(v), "."), 10, 64)
		pages[strings.TrimSpace(k)] = n
	}
	used := (pages["Pages active"] + pages["Pages wired down"] + pages["Pages occupied by compressor"]) * page
	if used < total {
		avail = total - used
	}
	// vm.swapusage: "total = 1024.00M  used = 512.00M  free = ..."
	sw := sysctl("vm.swapusage")
	parse := func(key string) uint64 {
		i := strings.Index(sw, key+" = ")
		if i < 0 {
			return 0
		}
		f := strings.Fields(sw[i+len(key)+3:])
		if len(f) == 0 {
			return 0
		}
		s := f[0]
		mult := 1.0
		switch {
		case strings.HasSuffix(s, "M"):
			mult = 1 << 20
		case strings.HasSuffix(s, "G"):
			mult = 1 << 30
		case strings.HasSuffix(s, "K"):
			mult = 1 << 10
		}
		v, _ := strconv.ParseFloat(strings.TrimRight(s, "KMG"), 64)
		return uint64(v * mult)
	}
	swapTotal, swapUsed = parse("total"), parse("used")
	return
}

var bootOnce struct {
	sync.Once
	t float64
}

var bootRe = regexp.MustCompile(`sec = (\d+)`)

func bootTime() float64 {
	bootOnce.Do(func() {
		if m := bootRe.FindStringSubmatch(sysctl("kern.boottime")); m != nil {
			bootOnce.t, _ = strconv.ParseFloat(m[1], 64)
		} else {
			bootOnce.t = float64(time.Now().Unix())
		}
	})
	return bootOnce.t
}

func diskList() []M {
	out := []M{}
	lines := strings.Split(cmdOut("df", "-k", "-P"), "\n")
	for _, line := range lines[min(1, len(lines)):] {
		f := strings.Fields(line)
		if len(f) < 6 || !strings.HasPrefix(f[0], "/dev/") {
			continue
		}
		mount := strings.Join(f[5:], " ")
		if strings.HasPrefix(mount, "/System/Volumes/") && mount != "/System/Volumes/Data" {
			continue
		}
		totalK, _ := strconv.ParseUint(f[1], 10, 64)
		usedK, _ := strconv.ParseUint(f[2], 10, 64)
		availK, _ := strconv.ParseUint(f[3], 10, 64)
		pct := 0.0
		if usedK+availK > 0 {
			pct = round1(100 * float64(usedK) / float64(usedK+availK))
		}
		out = append(out, M{"device": f[0], "mount": mount, "fstype": "apfs", "total": totalK * 1024,
			"used": usedK * 1024, "free": availK * 1024, "percent": pct})
	}
	return out
}

func loggedUsers() []M {
	out := []M{}
	for _, line := range strings.Split(cmdOut("who"), "\n") {
		f := strings.Fields(line)
		if len(f) >= 2 {
			out = append(out, M{"name": f[0], "terminal": f[1], "host": "", "started": nil})
		}
	}
	return out
}

var battRe = regexp.MustCompile(`(\d+)%`)

func batteryInfo() M {
	out := cmdOut("pmset", "-g", "batt")
	m := battRe.FindStringSubmatch(out)
	if m == nil {
		return nil
	}
	pct, _ := strconv.ParseFloat(m[1], 64)
	return M{"percent": pct, "plugged": strings.Contains(out, "AC Power")}
}
