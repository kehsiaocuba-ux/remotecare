#!/bin/sh
# Installs the RemoteCare agent as a per-user LaunchAgent (runs in the GUI session).
#   ./install-agent-macos.sh RC1-....     |   ./install-agent-macos.sh --uninstall
#
# IMPORTANT - macOS privacy permissions (one time, by the local user or via MDM/PPPC profile):
#   System Settings > Privacy & Security > Screen Recording  -> enable remotecare-agent
#   System Settings > Privacy & Security > Accessibility     -> enable remotecare-agent  (control)
#   System Settings > Privacy & Security > Full Disk Access  -> optional, for all files
set -e
APP_DIR="$HOME/Library/Application Support/RemoteCare"
BIN="$APP_DIR/remotecare-agent"
CFG="$APP_DIR/agent/agent.json"
PLIST="$HOME/Library/LaunchAgents/com.remotecare.agent.plist"
HERE="$(cd "$(dirname "$0")" && pwd)"

if [ "$1" = "--uninstall" ]; then
  launchctl unload "$PLIST" 2>/dev/null || true
  rm -f "$PLIST"; rm -rf "$APP_DIR"; echo "Removed."; exit 0
fi
mkdir -p "$APP_DIR/agent" "$HOME/Library/LaunchAgents"
install -m 755 "$HERE/remotecare-agent" "$BIN"
if [ -n "$1" ]; then
  "$BIN" --enroll "$1" --save "$CFG" --no-run
fi
[ -f "$CFG" ] || { echo "No config: pass the enrollment code from the console"; exit 1; }
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.remotecare.agent</string>
  <key>ProgramArguments</key><array>
    <string>$BIN</string><string>--config</string><string>$CFG</string>
    <string>--log</string><string>$APP_DIR/agent/agent.log</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
PL
launchctl unload "$PLIST" 2>/dev/null || true
launchctl load "$PLIST"
echo "Installed. Now grant Screen Recording + Accessibility to $BIN (see comments in this script)."
