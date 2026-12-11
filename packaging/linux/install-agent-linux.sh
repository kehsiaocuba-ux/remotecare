#!/bin/sh
# Installs the RemoteCare agent for the current Linux user.
#   ./install-agent-linux.sh RC1-....        # enroll + autostart in the graphical session
#   ./install-agent-linux.sh --headless RC1-...  # servers without a desktop (system service, root)
#   ./install-agent-linux.sh --uninstall
# Screen sharing needs an X11 session ("Ubuntu on Xorg" etc.); on Wayland only
# processes/files/shell work.  Optional: apt install xclip (clipboard), zenity (consent dialogs).
set -e
BIN="$HOME/.local/bin/remotecare-agent"
CFG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/remotecare-agent"
HERE="$(cd "$(dirname "$0")" && pwd)"

if [ "$1" = "--uninstall" ]; then
  systemctl --user disable --now remotecare-agent.service 2>/dev/null || true
  rm -f "$HOME/.config/systemd/user/remotecare-agent.service" "$HOME/.config/autostart/remotecare-agent.desktop" "$BIN"
  echo "Removed (config kept in $CFG_DIR)."; exit 0
fi

if [ "$1" = "--headless" ]; then
  CODE="$2"
  [ "$(id -u)" = 0 ] || { echo "run as root for --headless"; exit 1; }
  install -m 755 "$HERE/remotecare-agent" /usr/local/bin/remotecare-agent
  mkdir -p /etc/remotecare
  /usr/local/bin/remotecare-agent --enroll "$CODE" --consent none --save /etc/remotecare/agent.json --no-run
  cat > /etc/systemd/system/remotecare-agent.service <<UNIT
[Unit]
Description=RemoteCare agent (headless)
After=network-online.target
Wants=network-online.target
[Service]
ExecStart=/usr/local/bin/remotecare-agent --config /etc/remotecare/agent.json
Environment=XDG_CONFIG_HOME=/var/lib
Restart=always
RestartSec=10
[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload && systemctl enable --now remotecare-agent.service
  echo "Headless agent installed (systemctl status remotecare-agent)."; exit 0
fi

CODE="$1"
mkdir -p "$(dirname "$BIN")" "$CFG_DIR" "$HOME/.config/autostart"
install -m 755 "$HERE/remotecare-agent" "$BIN"
if [ -n "$CODE" ]; then
  "$BIN" --enroll "$CODE" --save "$CFG_DIR/agent.json" --no-run
fi
[ -f "$CFG_DIR/agent.json" ] || { echo "No config: pass the enrollment code from the console"; exit 1; }
# XDG autostart: started by the desktop session, so DISPLAY/XAUTHORITY are right.
cat > "$HOME/.config/autostart/remotecare-agent.desktop" <<DESK
[Desktop Entry]
Type=Application
Name=RemoteCare Agent
Exec=$BIN --config $CFG_DIR/agent.json --log $CFG_DIR/agent.log
X-GNOME-Autostart-enabled=true
NoDisplay=true
DESK
nohup "$BIN" --config "$CFG_DIR/agent.json" --log "$CFG_DIR/agent.log" >/dev/null 2>&1 &
echo "RemoteCare agent installed and started (log: $CFG_DIR/agent.log)."
