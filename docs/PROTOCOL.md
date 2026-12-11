# RemoteCare wire protocol (v1)

Every agent, whether Python, Kotlin or Swift, speaks this protocol, so a new platform only needs
to implement it.

## Transport

* TCP, **agent connects to the console** (default port 47900).
* TLS >= 1.2. The console uses a self-signed certificate. The agent **pins** it: after the TLS
  handshake it computes `SHA-256(DER certificate)` formatted as `AB:CD:...` (uppercase) and compares
  it with the fingerprint from its configuration. On mismatch it disconnects.

## Framing

~~~
+----------------+-----------------+------------------------+-----------------+
| u32 header_len | u32 payload_len | header (UTF-8 JSON obj) | payload (bytes) |
+----------------+-----------------+------------------------+-----------------+
~~~

Big-endian integers. `header_len` is 1 to 4 MiB and `payload_len` is 0 to 64 MiB. The header always has
a `"t"` field. Binary data (file chunks, JPEG frames, shell output) travels in the payload, never
base64.

| `t` | direction | fields |
|---|---|---|
| `challenge` | console -> agent | `nonce` (hex), `server_version`, `protocol` |
| `hello` | agent -> console | `agent_id`, `hmac`, `token_proof`?, `info` |
| `welcome` | console -> agent | `token`? (issued on first enrollment) |
| `error` | console -> agent | `reason` (then the console closes) |
| `req` | console -> agent | `id`, `method`, `params` (+ payload) |
| `res` | agent -> console | `id`, `ok`, `result` or `error` [+ `code`: `"denied"`] (+ payload) |
| `ntf` | console -> agent | `method`, `params` (no reply) |
| `evt` | agent -> console | `event`, `data` (+ payload) |
| `ping` / `pong` | both | heartbeat |

## Handshake

~~~
console: challenge {nonce}
agent:   hello {agent_id, hmac = HMAC_SHA256(enrollment_secret, nonce + agent_id),
                token_proof = HMAC_SHA256(identity_token, nonce + agent_id)   (if it has a token),
                info}
console: welcome {token?}   |   error {reason}
~~~

* New `agent_id`: `hmac` must be valid for the current enrollment secret. The console then issues a
  random identity `token`, and the agent stores it.
* Known `agent_id`: `token_proof` is **required** and is what authenticates the machine (`hmac` is
  ignored). A leaked enrollment secret cannot impersonate enrolled machines, and rotating the secret
  does not lock them out.

`info` = `{name, group, hostname, os, os_version, arch, user, agent_version, agent_platform,
protocol, capabilities[], policy{processes, files, shell, view, control, consent_for[]}}`.
The console enables UI features according to `capabilities` and `policy`.

## Heartbeat

The console sends `ping` every 20 s and the agent answers `pong`. Either side drops the connection after
60 s of silence, which detects half-open connections after NAT or Wi-Fi drops. The agent also sends an `evt status`
`{cpu, mem, uptime, users}` every 5 s.

## Methods (`req`)

Every request may carry `params.operator` (the admin's name, shown in consent dialogs).

| method | params | result / payload |
|---|---|---|
| `sys.info` | - | inventory dict (hostname, platform, cpu_*, mem_*, disks[], network[], users[], battery...) |
| `agent.ping` | - | `{time}` |
| `proc.list` | - | `{processes:[{pid,ppid,name,user,cpu,rss,mem,status,started,exe,cmdline,threads,nice}], cpu_count, self_pid}` |
| `proc.details` | `pid` | details incl. `open_files`, `connections`, `environ`, `children` |
| `proc.kill` | `pid, force, tree` | `{killed[], alive[]}` |
| `proc.suspend` / `proc.resume` | `pid` | `{}` |
| `proc.priority` | `pid, level` (idle, below_normal, normal, above_normal, high, realtime) | `{}` |
| `proc.start` | `command, cwd?, hidden?` | `{pid}` |
| `fs.roots` | - | `{roots:[{path,label}], home, sep}` |
| `fs.list` | `path` | `{path, parent, entries:[{name,dir,size,mtime,mode,link,hidden}]}` |
| `fs.stat` | `path` | entry |
| `fs.read` | `path, offset, length` (<= 4 MiB) | `{size, offset, eof}` + **payload = bytes** |
| `fs.write` | `path, offset, truncate?, mtime?` + **payload** | `{written}` |
| `fs.mkdir` / `fs.delete` (`recursive`) / `fs.rename` (`src, dst`) | | `{}` |
| `fs.walk` | `path` | `{path, files:[{rel,size}], dirs[]}` (folder transfers; the console rejects `..` paths) |
| `fs.hash` | `path` | `{sha256}` |
| `shell.open` | `cols, rows, shell?` | `{session, pid, encoding}` |
| `shell.close` | `session` | `{}` |
| `screen.monitors` | - | `{monitors:[{index,left,top,width,height,label}], warning}` (index 0 = all) |
| `screen.start` | `monitor, fps, quality, scale, control` | `{session, control, warning}` |
| `screen.set_control` | `session, control` | `{control}` |
| `screen.stop` | `session` | `{}` |
| `clipboard.get` / `clipboard.set` | `session` / `session, text` | `{text}` / `{}` |

## Notifications (`ntf`, console -> agent)

| method | params |
|---|---|
| `shell.input` | `session` + payload (UTF-8 bytes) |
| `shell.interrupt`, `shell.resize` | `session` (+ `cols, rows`) |
| `screen.ack` | `session, seq` (flow control, see below) |
| `screen.config` | `session` + any of `fps, quality, scale, monitor` |
| `screen.refresh` | `session` (forces a key frame) |
| `input.mouse` | `session, action` (move, down, up, click, scroll), `x, y` normalised 0..1, `button`, `dx, dy` |
| `input.key` | `session, key, down`. The key is a single character or a pynput name (`enter`, `ctrl`, `f5`, `page_up`...) |
| `input.text` | `session, text` (typed literally; independent of the keyboard layout) |
| `input.combo` | `session, keys[]` (pressed in order, released in reverse) |
| `input.action` | `session, action` (mobile: `back`, `home`, `recents`, `notifications`, `quick_settings`, `power_dialog`, `lock_screen`, `screenshot`) |

Input is only accepted in sessions started with (or switched to) `control=true`.

## Events (`evt`, agent -> console)

| event | data / payload |
|---|---|
| `status` | `{cpu?, mem, uptime, users[]}` |
| `shell.output` | `{session}` + payload (UTF-8 text) |
| `shell.exit` | `{session, code}` |
| `screen.frame` | `{session, seq, w, h, key, cursor:[x,y]|null, rects:[[x,y,w,h,len],...]}` + payload = concatenated JPEGs |
| `screen.stopped` | `{session, reason}` |

### Screen streaming and flow control

* `w, h` is the full framebuffer size. Each rect is a JPEG placed at `x, y`. A `key` frame covers
  the whole screen.
* The desktop agent only sends **changed** regions (horizontal bands diffed against the previous
  frame, 8-px aligned), and sends nothing at all when the screen is unchanged. A frame with no `rects`
  only updates the cursor.
* The console sends `screen.ack {seq}` for every frame with a payload. The agent keeps at most
  **2 frames in flight**, so a slow link lowers the frame rate instead of building up latency. If
  acks stop for 3 s the agent resynchronises with a key frame.
