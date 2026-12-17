package agent

import (
	"context"
	"fmt"
	"log"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"time"
)

// Native consent dialogs / notifications - no GUI toolkit needed (same approach as the Python agent).
// Tests / headless deployments can force an answer: REMOTECARE_CONSENT=allow|deny

func forcedConsent() string { return strings.ToLower(os.Getenv("REMOTECARE_CONSENT")) }

func psQuote(s string) string { return "'" + strings.ReplaceAll(s, "'", "''") + "'" }

func asQuote(s string) string {
	s = strings.ReplaceAll(s, `\`, `\\`)
	return `"` + strings.ReplaceAll(s, `"`, `\"`) + `"`
}

// runDialog returns exit code, or -1 if the command could not be run.
func runDialog(timeout int, name string, args ...string) int {
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(timeout+5)*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, name, args...)
	hideWindow(cmd)
	err := cmd.Run()
	if ctx.Err() != nil {
		return 1 // timed out = deny
	}
	if err == nil {
		return 0
	}
	if ee, ok := err.(*exec.ExitError); ok {
		return ee.ExitCode()
	}
	return -1
}

// AskConsent returns (answer, couldAsk).
func AskConsent(title, message string, timeout int) (bool, bool) {
	switch f := forcedConsent(); f {
	case "allow", "deny":
		return f == "allow", true
	}
	var rc int
	switch runtime.GOOS {
	case "windows":
		script := fmt.Sprintf("$r=(New-Object -ComObject WScript.Shell).Popup(%s,%d,%s,4+32+4096); exit ([int]($r -ne 6))",
			psQuote(message), timeout, psQuote(title))
		rc = runDialog(timeout, "powershell", "-NoProfile", "-NonInteractive", "-Command", script)
	case "darwin":
		script := fmt.Sprintf("display dialog %s with title %s buttons {\"Deny\", \"Allow\"} default button \"Deny\" giving up after %d\n"+
			"if gave up of result then error number -128\n"+
			"if button returned of result is not \"Allow\" then error number -128", asQuote(message), asQuote(title), timeout)
		rc = runDialog(timeout, "osascript", "-e", script)
	default:
		if os.Getenv("DISPLAY") == "" && os.Getenv("WAYLAND_DISPLAY") == "" {
			return false, false
		}
		if _, err := exec.LookPath("zenity"); err == nil {
			rc = runDialog(timeout, "zenity", "--question", "--title", title, "--text", message,
				"--ok-label", "Allow", "--cancel-label", "Deny", fmt.Sprintf("--timeout=%d", timeout))
		} else if _, err := exec.LookPath("kdialog"); err == nil {
			rc = runDialog(timeout, "timeout", fmt.Sprint(timeout), "kdialog", "--title", title, "--yesno", message)
		} else {
			return false, false
		}
	}
	if rc < 0 {
		return false, false
	}
	return rc == 0, true
}

// Notify shows a best-effort, non-blocking desktop notification.
func Notify(title, message string) {
	if forcedConsent() != "" {
		log.Printf("notify: %s - %s", title, message)
		return
	}
	var cmd *exec.Cmd
	switch runtime.GOOS {
	case "windows":
		script := "Add-Type -AssemblyName System.Windows.Forms;" +
			"$n=New-Object System.Windows.Forms.NotifyIcon;" +
			"$n.Icon=[System.Drawing.SystemIcons]::Information;$n.Visible=$true;" +
			fmt.Sprintf("$n.ShowBalloonTip(6000,%s,%s,'Info');", psQuote(title), psQuote(message)) +
			"Start-Sleep 7;$n.Dispose()"
		cmd = exec.Command("powershell", "-NoProfile", "-WindowStyle", "Hidden", "-Command", script)
	case "darwin":
		cmd = exec.Command("osascript", "-e", fmt.Sprintf("display notification %s with title %s", asQuote(message), asQuote(title)))
	default:
		if _, err := exec.LookPath("notify-send"); err != nil {
			log.Printf("notify: %s - %s", title, message)
			return
		}
		cmd = exec.Command("notify-send", "-a", "RemoteCare", title, message)
	}
	hideWindow(cmd)
	if err := cmd.Start(); err == nil {
		go func() { _ = cmd.Wait() }()
	}
}
