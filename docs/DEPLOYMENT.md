# Deployment guide

## 1. Make the console reachable

Agents dial **out** to `console-address:47900/tcp`. Pick one:

| Situation | What to do |
|---|---|
| Same LAN / office | Nothing. Use the console PC's LAN IP in "Add computer". Allow inbound 47900 in the console PC's firewall. |
| Remote clients, you have a VPN | Use the console's VPN address (WireGuard, Tailscale, ZeroTier, OpenVPN...). **Recommended.** |
| Remote clients, no VPN | Forward TCP 47900 on *your* router to the console PC, and use your public IP or a DNS name (set it in Settings -> *Public address*). Restrict by source IP if your router allows. |
| Console on a laptop that moves | Use a dynamic DNS name, or a VPN like Tailscale (stable 100.x address). |

Only the console needs an open port. **Clients never need port forwarding.**

Console firewall rules:
* Windows: `netsh advfirewall firewall add rule name="RemoteCare" dir=in action=allow protocol=TCP localport=47900`
* macOS: allow "RemoteCare Console" when prompted.
* Linux: `sudo ufw allow 47900/tcp`.

## 2. Install the console

From source: `pip install -r requirements-console.txt && python -m remotecare.console`.
Binary: `python packaging/build.py console` on each OS (PyInstaller builds for the OS it runs on).

First start creates the certificate, the enrollment secret and the settings in the data dir (see SECURITY.md).
**Back up the data dir.** If you lose `console-key.pem`, every agent must be re-enrolled.

## 3. Enroll computers

Console -> **Add computer**: choose the address agents should use, an optional group, and which
actions need the user's consent. Then copy the **enrollment code** (`RC1-...`). It contains the address,
the certificate fingerprint and the enrollment secret, so treat it like a password.

### Windows

~~~powershell
# build once (on a Windows machine):  python packaging\build.py agent
# copy remotecare-agent.exe, remotecare-agentw.exe and packaging\windows\install-agent-windows.ps1 to the PC, then:
powershell -ExecutionPolicy Bypass -File install-agent-windows.ps1 -Enroll "RC1-..."
# remove:   ... -Uninstall        all users of the PC (run as admin):  ... -AllUsers
~~~

The installer creates a Scheduled Task **at logon** with *highest privileges*. The agent must run inside
the user's desktop session to see and control the screen (a Windows *service* runs in session 0 and
cannot). With an administrator account it can also manage elevated processes and system files.

Limitations: UAC prompts appear on the *secure desktop* and the sign-in screen belongs to another
session, so neither can be seen or controlled. Have the user accept UAC, or use the terminal or processes tabs.

### macOS

~~~bash
./install-agent-macos.sh RC1-...           # installs a LaunchAgent (~/Library/LaunchAgents)
~~~

Then, once, in **System Settings -> Privacy & Security**, enable `remotecare-agent` under:
* **Screen Recording** (otherwise you only see the wallpaper),
* **Accessibility** (mouse and keyboard control),
* **Full Disk Access** (optional, to browse protected folders).

For a fleet, push a PPPC profile with your MDM. Screen Recording can only be *allowed* by the
user, but Accessibility can be pre-approved for signed binaries.

### Linux

~~~bash
./install-agent-linux.sh RC1-...           # desktop users: XDG autostart in the graphical session
sudo ./install-agent-linux.sh --headless RC1-...   # servers: systemd service (processes/files/shell, no screen)
~~~

* Screen sharing needs **X11**. On Wayland sessions (default on recent Ubuntu/Fedora), log in with
  "Ubuntu on Xorg" / "GNOME on Xorg". The console shows a warning otherwise.
* Optional packages: `xclip` (clipboard), `zenity` (consent dialogs), `notify-send` (notifications).

### Agent options

~~~
remotecare-agent --enroll CODE [--save FILE]        first run
remotecare-agent --config agent.json                normal run (auto-loads the per-user config if present)
  --name NAME  --group GROUP                        display name / group in the console
  --consent view,control,shell,files,processes|none
  --log FILE  -v
~~~

`agent.json` -> `policy` lets the machine owner restrict features:

~~~json
"policy": {
  "allow_processes": true, "allow_files": true, "allow_shell": false,
  "allow_view": true, "allow_control": true,
  "consent_for": ["view", "control"], "consent_timeout": 30,
  "consent_fallback": "deny", "notify_user": true
}
~~~

## 4. Code signing (strongly recommended)

Unsigned remote-control binaries get flagged by SmartScreen, Gatekeeper and antivirus software.
* Windows: sign both exe files with an Authenticode certificate (`signtool sign /fd SHA256 /tr ... /td SHA256`).
* macOS: sign with a Developer ID and notarize (`codesign --options runtime ...`, `xcrun notarytool submit ...`).
* Android: sign the release APK with your own key (Android Studio -> Generate Signed Bundle/APK).

## 5. Operating tips

* **Quality/FPS/Resolution**: over slow links use *Low*, 5-10 FPS and 50%. Idle screens cost
  almost nothing because unchanged frames are never sent.
* **Typing passwords** on a login prompt: *Clipboard -> Type my clipboard text*.
* **Ctrl+Alt+Del, Win key, Alt+Tab**: use *Send keys* (your own OS would otherwise intercept them).
* macOS admins: Cmd is sent as Ctrl, so Cmd+C/Cmd+V copy/paste on Windows/Linux targets.
* Audit log: Console -> **Audit log**, or `audit.log` in the data dir.
