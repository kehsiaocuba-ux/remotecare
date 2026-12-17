//go:build windows

package agent

import (
	"syscall"
	"unsafe"
)

// Win32 entry points used by the agent (standard library only, no x/sys dependency).
var (
	kernel32 = syscall.NewLazyDLL("kernel32.dll")
	ntdll    = syscall.NewLazyDLL("ntdll.dll")
	psapi    = syscall.NewLazyDLL("psapi.dll")
	user32   = syscall.NewLazyDLL("user32.dll")
	gdi32    = syscall.NewLazyDLL("gdi32.dll")

	procGlobalMemoryStatusEx      = kernel32.NewProc("GlobalMemoryStatusEx")
	procGetSystemTimes            = kernel32.NewProc("GetSystemTimes")
	procGetTickCount64            = kernel32.NewProc("GetTickCount64")
	procGetLogicalDriveStringsW   = kernel32.NewProc("GetLogicalDriveStringsW")
	procGetDiskFreeSpaceExW       = kernel32.NewProc("GetDiskFreeSpaceExW")
	procGetVolumeInformationW     = kernel32.NewProc("GetVolumeInformationW")
	procGetDriveTypeW             = kernel32.NewProc("GetDriveTypeW")
	procGetSystemPowerStatus      = kernel32.NewProc("GetSystemPowerStatus")
	procQueryFullProcessImageName = kernel32.NewProc("QueryFullProcessImageNameW")
	procGetPriorityClass          = kernel32.NewProc("GetPriorityClass")
	procSetPriorityClass          = kernel32.NewProc("SetPriorityClass")
	procGetOEMCP                  = kernel32.NewProc("GetOEMCP")
	procRtlGetVersion             = ntdll.NewProc("RtlGetVersion")
	procNtSuspendProcess          = ntdll.NewProc("NtSuspendProcess")
	procNtResumeProcess           = ntdll.NewProc("NtResumeProcess")
	procGetProcessMemoryInfo      = psapi.NewProc("GetProcessMemoryInfo")
)

func utf16Ptr(s string) *uint16 {
	p, _ := syscall.UTF16PtrFromString(s)
	return p
}

// regString reads a REG_SZ value from HKEY_LOCAL_MACHINE.
func regString(path, name string) string {
	var h syscall.Handle
	if syscall.RegOpenKeyEx(syscall.HKEY_LOCAL_MACHINE, utf16Ptr(path), 0, syscall.KEY_READ, &h) != nil {
		return ""
	}
	defer syscall.RegCloseKey(h)
	var typ, n uint32
	if syscall.RegQueryValueEx(h, utf16Ptr(name), nil, &typ, nil, &n) != nil || n == 0 {
		return ""
	}
	buf := make([]uint16, n/2+1)
	if syscall.RegQueryValueEx(h, utf16Ptr(name), nil, &typ, (*byte)(unsafe.Pointer(&buf[0])), &n) != nil {
		return ""
	}
	if typ == syscall.REG_DWORD && n == 4 {
		return ""
	}
	return syscall.UTF16ToString(buf)
}

// regDWORD reads a REG_DWORD value from HKEY_LOCAL_MACHINE.
func regDWORD(path, name string) uint32 {
	var h syscall.Handle
	if syscall.RegOpenKeyEx(syscall.HKEY_LOCAL_MACHINE, utf16Ptr(path), 0, syscall.KEY_READ, &h) != nil {
		return 0
	}
	defer syscall.RegCloseKey(h)
	var typ, v uint32
	n := uint32(4)
	if syscall.RegQueryValueEx(h, utf16Ptr(name), nil, &typ, (*byte)(unsafe.Pointer(&v)), &n) != nil {
		return 0
	}
	return v
}

func filetimeToUint64(ft syscall.Filetime) uint64 {
	return uint64(ft.HighDateTime)<<32 | uint64(ft.LowDateTime)
}
