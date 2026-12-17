package agent

import (
	"net"
	"os"
	"runtime"
	"time"
)

// Per-OS functions (sysinfo_<os>.go):
//   osVersionString() string            short OS description for the computer list
//   platformInfo() (platform, system, release, version string)
//   cpuInfo() (model string, logical, physical int, mhz float64)
//   cpuPercent(sample bool) float64     system CPU usage since the previous call
//   memInfo() (total, avail, swapTotal, swapUsed uint64)
//   bootTime() float64                  unix seconds
//   diskList() []M
//   loggedUsers() []M                   {name, terminal, host, started}
//   batteryInfo() M                     nil if no battery

func quickStatus() M {
	total, avail, _, _ := memInfo()
	memPct := 0.0
	if total > 0 {
		memPct = round1(100 * float64(total-avail) / float64(total))
	}
	names := []string{}
	seen := map[string]bool{}
	for _, u := range loggedUsers() {
		if n, _ := u["name"].(string); n != "" && !seen[n] {
			seen[n] = true
			names = append(names, n)
		}
	}
	return M{
		"cpu":    round1(cpuPercent(false)),
		"mem":    memPct,
		"uptime": int64(float64(time.Now().Unix()) - bootTime()),
		"users":  names,
	}
}

func networkList() []M {
	out := []M{}
	ifs, err := net.Interfaces()
	if err != nil {
		return out
	}
	for _, ifc := range ifs {
		addrs := []string{}
		if as, err := ifc.Addrs(); err == nil {
			for _, a := range as {
				if ipn, ok := a.(*net.IPNet); ok {
					addrs = append(addrs, ipn.IP.String())
				}
			}
		}
		out = append(out, M{
			"name": ifc.Name, "up": ifc.Flags&net.FlagUp != 0,
			"addresses": addrs, "mac": ifc.HardwareAddr.String(),
		})
	}
	return out
}

func fullInfo() M {
	platform, system, release, version := platformInfo()
	model, logical, physical, mhz := cpuInfo()
	total, avail, swapTotal, swapUsed := memInfo()
	host, _ := os.Hostname()
	memPct := 0.0
	if total > 0 {
		memPct = round1(100 * float64(total-avail) / float64(total))
	}
	var freq any
	if mhz > 0 {
		freq = mhz
	}
	var battery any
	if b := batteryInfo(); b != nil {
		battery = b
	}
	return M{
		"hostname":      host,
		"platform":      platform,
		"system":        system,
		"release":       release,
		"version":       version,
		"machine":       machineArch(),
		"processor":     model,
		"cpu_logical":   logical,
		"cpu_physical":  physical,
		"cpu_freq_mhz":  freq,
		"cpu_percent":   round1(cpuPercent(true)),
		"mem_total":     total,
		"mem_used":      total - avail,
		"mem_percent":   memPct,
		"swap_total":    swapTotal,
		"swap_used":     swapUsed,
		"boot_time":     bootTime(),
		"disks":         diskList(),
		"network":       networkList(),
		"users":         loggedUsers(),
		"battery":       battery,
		"python":        "",
		"runtime":       runtime.Version(),
		"agent_version": Version,
		"agent_pid":     os.Getpid(),
	}
}

func round1(v float64) float64 { return float64(int64(v*10+0.5)) / 10 }

func registerSystem(a *Agent) {
	a.Method("sys.info", "sysinfo", func(s *Session, p M, _ []byte) (M, []byte, error) {
		return fullInfo(), nil, nil
	})
	a.Method("agent.ping", "", func(s *Session, p M, _ []byte) (M, []byte, error) {
		return M{"time": float64(time.Now().UnixNano()) / 1e9}, nil, nil
	})
}
