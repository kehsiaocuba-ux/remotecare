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
