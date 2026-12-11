# Security model

A remote administration tool is, by definition, a very powerful thing to have on a network.
RemoteCare is designed so that **only your console** can control your agents, **every agent
decides what it allows**, and **users can see** what is happening.

## Trust chain

| Threat | Mitigation |
|---|---|
| Eavesdropping | TLS >= 1.2 for everything (screen, files, keystrokes, shell). |
| Man-in-the-middle / fake console | Agents **pin** the SHA-256 fingerprint of the console certificate (from the enrollment code). No CA is trusted, so a rogue certificate is rejected even if it is "valid". Verified in the tests and on Android/JVM. |
| Random devices connecting to the console | A **new** machine must answer an HMAC-SHA256 challenge with the **enrollment secret**. A fresh nonce on every connection prevents replay. |
| Leaked enrollment secret -> impersonating an existing machine | On first contact each machine gets a **personal identity token**. From then on it authenticates with that token, and the secret is no longer enough. An impostor with the right secret but without the token is rejected and logged (`identity-mismatch`). |
| Malicious/compromised agent attacking the admin PC | The console treats agent data as untrusted: folder downloads **reject paths escaping the target folder** (`../`, absolute paths), all agent strings are HTML-escaped in the UI, and frame sizes are bounded. |
| Misconfigured or compromised console | **Policy is enforced on the agent** (`allow_processes/files/shell/view/control`). The console cannot exceed it. |
| Silent surveillance | `consent_for` features need the local user's explicit **Allow** (native dialog with a timeout that defaults to deny). Users get a notification when a view/control/shell session starts. Android and iOS add their own mandatory system prompts and indicators. |
| Accountability | The console keeps an **audit log** (`audit.log`) of connections, screen sessions, control switches, shell sessions, process kills/starts, file writes/reads/deletes/renames, with operator and machine. |
| Half-open/stale connections | 20 s heartbeat, 60 s idle timeout on both sides, TCP keepalive. |

## Files that matter

| Where | File | Protect it because... |
|---|---|---|
| Console data dir | `console-key.pem` | It *is* the console's identity. Anyone with it can impersonate your console to agents. |
| Console data dir | `console.json` (secret) | It allows enrolling new machines. |
| Console data dir | `agents.json` (identity tokens) | It allows impersonating enrolled machines to *this* console. |
| Agent state dir | `agent.json`, `agent_token` | It allows impersonating this machine to the console. |

Files are created with mode `0600` on Unix. On Windows they live in the user's profile (`%APPDATA%`, `%LOCALAPPDATA%`).

Console data dir: Windows `%APPDATA%\RemoteCare\console`, macOS `~/Library/Application Support/RemoteCare/console`,
Linux `~/.config/remotecare-console`.

## Recommendations

1. **Don't expose the console port to the whole internet if you can avoid it.** Prefer a VPN
   (WireGuard/Tailscale/ZeroTier) or restrict the port-forward to known source IPs. Because the
   protocol is pinned and authenticated, exposing it is *possible*, but a smaller surface is always better.
2. **Rotate the enrollment secret** (Settings -> Regenerate) when a technician leaves or a code leaks.
   This only invalidates old enrollment codes. Already enrolled machines keep working, because they
   authenticate with their personal identity token. To revoke a single machine, remove it from the
   console list (its token is deleted).
3. Use **consent** (`view`, `control`) for end-user machines and **unattended** (no consent) only for
   servers and machines you own.
4. Run the agent as a normal user unless you need to manage elevated processes/system files. On
   Windows the installer uses "Run with highest privileges" for administrators.
5. Keep the audit log. Ship it to your SIEM if you have one (it is plain text, one line per action).
6. Sign your binaries (Authenticode on Windows, Developer ID + notarization on macOS, your own key
   on Android) so users and antivirus software can trust them.

## Ethics and legality

Only install the agent on devices you own or are explicitly authorised to administer. The agent is
deliberately **not stealthy**: it has a visible notification (Android/iOS), a readable config,
consent prompts, user notifications and a normal process name. Please keep it that way.
