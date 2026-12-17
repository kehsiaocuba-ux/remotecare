//go:build !windows

package agent

import "io/fs"

func isHiddenAttr(st fs.FileInfo) bool { return false }
