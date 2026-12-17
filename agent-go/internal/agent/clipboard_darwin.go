//go:build darwin

package agent

import (
	"os"
	"os/exec"
	"strings"
)

// pbcopy/pbpaste pick the text encoding from the locale: force UTF-8 (agents started by
// launchd often have no LANG at all).
func pbEnv() []string { return append(os.Environ(), "LANG=en_US.UTF-8", "LC_ALL=en_US.UTF-8") }

func clipboardGet() (string, error) {
	cmd := exec.Command("pbpaste")
	cmd.Env = pbEnv()
	out, err := cmd.Output()
	if err != nil {
		return "", err
	}
	return strings.ToValidUTF8(string(out), "\uFFFD"), nil
}

func clipboardSet(text string) error {
	cmd := exec.Command("pbcopy")
	cmd.Env = pbEnv()
	cmd.Stdin = strings.NewReader(text)
	return cmd.Run()
}
