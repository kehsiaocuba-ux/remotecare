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
