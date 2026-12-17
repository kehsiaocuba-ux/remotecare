//go:build windows

package agent

import (
	"fmt"
	"os"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

type osVersionInfoEx struct {
	size                      uint32
	major, minor, build, plat uint32
	csd                       [128]uint16
	spMajor, spMinor          uint16
	suiteMask                 uint16
	productType               byte
	reserved                  byte
}

func windowsVersion() (major, minor, build uint32) {
	var v osVersionInfoEx
	v.size = uint32(unsafe.Sizeof(v))
	procRtlGetVersion.Call(uintptr(unsafe.Pointer(&v)))
	return v.major, v.minor, v.build
}

func osVersionString() string {
	major, _, build := windowsVersion()
	name := fmt.Sprint(major)
	if major == 10 && build >= 22000 {
		name = "11"
	}
	return "Windows-" + name
}

func platformInfo() (string, string, string, string) {
	major, minor, build := windowsVersion()
	release := fmt.Sprint(major)
	if major == 10 && build >= 22000 {
		release = "11"
	}
	product := regString(`SOFTWARE\Microsoft\Windows NT\CurrentVersion`, "ProductName")
	display := regString(`SOFTWARE\Microsoft\Windows NT\CurrentVersion`, "DisplayVersion")
	version := fmt.Sprintf("%d.%d.%d", major, minor, build)
	platform := fmt.Sprintf("Windows-%s-%s", release, version)
	if product != "" {
		platform += " (" + strings.TrimSpace(product+" "+display) + ")"
	}
	return platform, "Windows", release, version
}

func cpuInfo() (string, int, int, float64) {
	key := `HARDWARE\DESCRIPTION\System\CentralProcessor\0`
	model := strings.TrimSpace(regString(key, "ProcessorNameString"))
	if model == "" {
		model = os.Getenv("PROCESSOR_IDENTIFIER")
	}
	mhz := float64(regDWORD(key, "~MHz"))
	n := runtime.NumCPU()
	return model, n, n, mhz
}

var cpuSample struct {
	sync.Mutex
	idle, total uint64
	valid       bool
}

func readCPUTimes() (idle, total uint64) {
	var i, k, u syscall.Filetime
	procGetSystemTimes.Call(uintptr(unsafe.Pointer(&i)), uintptr(unsafe.Pointer(&k)), uintptr(unsafe.Pointer(&u)))
	idle = filetimeToUint64(i)
	total = filetimeToUint64(k) + filetimeToUint64(u) // kernel time includes idle time
	return
}

func cpuPercent(sample bool) float64 {
	cpuSample.Lock()
	defer cpuSample.Unlock()
	idle, total := readCPUTimes()
	if !cpuSample.valid && sample {
		time.Sleep(200 * time.Millisecond)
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

type memoryStatusEx struct {
	length, memoryLoad                       uint32
	totalPhys, availPhys                     uint64
	totalPageFile, availPageFile             uint64
	totalVirtual, availVirtual, availExtVirt uint64
}

func memInfo() (total, avail, swapTotal, swapUsed uint64) {
	var m memoryStatusEx
	m.length = uint32(unsafe.Sizeof(m))
	procGlobalMemoryStatusEx.Call(uintptr(unsafe.Pointer(&m)))
	total, avail = m.totalPhys, m.availPhys
	if m.totalPageFile > m.totalPhys {
		swapTotal = m.totalPageFile - m.totalPhys
		usedCommit := m.totalPageFile - m.availPageFile
		usedPhys := m.totalPhys - m.availPhys
		if usedCommit > usedPhys {
			swapUsed = usedCommit - usedPhys
		}
	}
	return
}

func bootTime() float64 {
	ms, _, _ := procGetTickCount64.Call()
	return float64(time.Now().UnixMilli()-int64(ms)) / 1000
}

func diskList() []M {
	out := []M{}
	buf := make([]uint16, 512)
	n, _, _ := procGetLogicalDriveStringsW.Call(uintptr(len(buf)), uintptr(unsafe.Pointer(&buf[0])))
	for _, root := range strings.Split(syscall.UTF16ToString(nullsToSep(buf[:n])), "|") {
		if root == "" {
			continue
		}
		p := utf16Ptr(root)
		dtype, _, _ := procGetDriveTypeW.Call(uintptr(unsafe.Pointer(p)))
		if dtype == 5 || dtype == 1 { // CD-ROM / no root dir
			continue
		}
		var freeAvail, total, totalFree uint64
		r, _, _ := procGetDiskFreeSpaceExW.Call(uintptr(unsafe.Pointer(p)), uintptr(unsafe.Pointer(&freeAvail)),
			uintptr(unsafe.Pointer(&total)), uintptr(unsafe.Pointer(&totalFree)))
		if r == 0 || total == 0 {
			continue
		}
		fs := make([]uint16, 64)
		procGetVolumeInformationW.Call(uintptr(unsafe.Pointer(p)), 0, 0, 0, 0, 0,
			uintptr(unsafe.Pointer(&fs[0])), uintptr(len(fs)))
		used := total - totalFree
		out = append(out, M{"device": root, "mount": root, "fstype": syscall.UTF16ToString(fs),
			"total": total, "used": used, "free": freeAvail, "percent": round1(100 * float64(used) / float64(total))})
	}
	return out
}

// nullsToSep turns a double-NUL terminated list into a "|"-separated UTF-16 string.
func nullsToSep(b []uint16) []uint16 {
	out := make([]uint16, len(b))
	for i, c := range b {
		if c == 0 {
			out[i] = '|'
		} else {
			out[i] = c
		}
	}
	return append(out, 0)
}

func loggedUsers() []M {
	return []M{{"name": currentUser(), "terminal": "console", "host": "", "started": bootTime()}}
}

type systemPowerStatus struct {
	acLine, batteryFlag, batteryPercent, systemStatus byte
	lifeTime, fullLifeTime                            uint32
}

func batteryInfo() M {
	var s systemPowerStatus
	if r, _, _ := procGetSystemPowerStatus.Call(uintptr(unsafe.Pointer(&s))); r == 0 {
		return nil
	}
	if s.batteryFlag&128 != 0 || s.batteryPercent == 255 {
		return nil
	}
	return M{"percent": float64(s.batteryPercent), "plugged": s.acLine == 1}
}
