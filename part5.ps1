# ===== PART 5 of 6: iOS agent =====
# RemoteCare - run from the remotecare folder (PowerShell 5.1 or 7+)
$ErrorActionPreference = "Stop"
function W([string]$Path, [string]$Text) {
    $full = Join-Path (Get-Location) $Path
    $dir = Split-Path $full -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    if ($Text.Length -gt 0) { $Text = $Text.Replace("`r`n", "`n") + "`n" }
    [System.IO.File]::WriteAllText($full, $Text, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "created $Path"
}

W 'mobile\ios\project.yml' @'
# XcodeGen spec:  brew install xcodegen && cd mobile/ios && xcodegen && open RemoteCareAgent.xcodeproj
# Replace com.example / group.com.example with your own identifiers and set your Team in Xcode.
name: RemoteCareAgent
options:
  bundleIdPrefix: com.example.remotecare
  deploymentTarget:
    iOS: "15.0"
packages:
  RemoteCareKit:
    path: RemoteCareKit
targets:
  RemoteCareAgent:
    type: application
    platform: iOS
    sources: [App]
    dependencies:
      - package: RemoteCareKit
      - target: RemoteCareBroadcast
    info:
      path: App/Info.plist
      properties:
        CFBundleDisplayName: RemoteCare
        UILaunchScreen: {}
        UIFileSharingEnabled: true
        LSSupportsOpeningDocumentsInPlace: true
        NSLocalNetworkUsageDescription: Connects to your organisation's RemoteCare support console.
    entitlements:
      path: App/RemoteCareAgent.entitlements
      properties:
        com.apple.security.application-groups: [group.com.example.remotecare]
    settings:
      PRODUCT_BUNDLE_IDENTIFIER: com.example.remotecare.agent
  RemoteCareBroadcast:
    type: app-extension
    platform: iOS
    sources: [BroadcastExtension]
    dependencies:
      - package: RemoteCareKit
      - sdk: ReplayKit.framework
    info:
      path: BroadcastExtension/Info.plist
      properties:
        CFBundleDisplayName: RemoteCare Screen
        NSExtension:
          NSExtensionPointIdentifier: com.apple.broadcast-services-upload
          NSExtensionPrincipalClass: $(PRODUCT_MODULE_NAME).SampleHandler
          RPBroadcastProcessMode: RPBroadcastProcessModeSampleBuffer
    entitlements:
      path: BroadcastExtension/RemoteCareBroadcast.entitlements
      properties:
        com.apple.security.application-groups: [group.com.example.remotecare]
    settings:
      PRODUCT_BUNDLE_IDENTIFIER: com.example.remotecare.agent.broadcast
'@

W 'mobile\ios\RemoteCareKit\Package.swift' @'
// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "RemoteCareKit",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [.library(name: "RemoteCareKit", targets: ["RemoteCareKit"])],
    targets: [.target(name: "RemoteCareKit")]
)
'@

W 'mobile\ios\RemoteCareKit\Sources\RemoteCareKit\Wire.swift' @'
import CryptoKit
import Foundation

/// RemoteCare frame:  u32 header_len | u32 payload_len | JSON header | payload  (big-endian)
public struct Frame {
    public var header: [String: Any]
    public var payload: Data

    public init(header: [String: Any], payload: Data = Data()) {
        self.header = header
        self.payload = payload
    }

    public func encoded() throws -> Data {
        let h = try JSONSerialization.data(withJSONObject: header, options: [])
        var out = Data()
        out.append(Wire.u32(UInt32(h.count)))
        out.append(Wire.u32(UInt32(payload.count)))
        out.append(h)
        out.append(payload)
        return out
    }
}

public enum WireError: Error, LocalizedError {
    case closed, badFrame(String), rejected(String), pinMismatch

    public var errorDescription: String? {
        switch self {
        case .closed: return "connection closed"
        case .badFrame(let s): return "protocol error: \(s)"
        case .rejected(let s): return "console rejected this device: \(s)"
        case .pinMismatch: return "console certificate does not match the pinned fingerprint"
        }
    }
}

public enum Wire {
    static let maxHeader = 4 * 1024 * 1024
    static let maxPayload = 64 * 1024 * 1024

    static func u32(_ v: UInt32) -> Data {
        var be = v.bigEndian
        return withUnsafeBytes(of: &be) { Data($0) }
    }

    static func readU32(_ d: Data, at offset: Int) -> Int {
        let b = [UInt8](d[d.startIndex + offset ..< d.startIndex + offset + 4])
        return Int(UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3]))
    }

    public static func hmacHex(key: String, nonce: String, agentId: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data((nonce + agentId).utf8),
                                                  using: SymmetricKey(data: Data(key.utf8)))
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    public static func fingerprint(_ der: Data) -> String {
        SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    public static func normalize(_ fp: String) -> String {
        let hex = fp.uppercased().filter { "0123456789ABCDEF".contains($0) }
        var parts: [String] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            parts.append(String(hex[i..<j]))
            i = j
        }
        return parts.joined(separator: ":")
    }
}
'@

W 'mobile\ios\RemoteCareKit\Sources\RemoteCareKit\Config.swift' @'
import Foundation

/// Configuration shared between the app and the broadcast extension through an App Group.
public final class AgentConfig {
    /// Change to your own App Group identifier (must match both targets' entitlements).
    public static var appGroup = "group.com.example.remotecare"

    private let defaults: UserDefaults

    public init() {
        defaults = UserDefaults(suiteName: AgentConfig.appGroup) ?? .standard
    }

    public var server: String {
        get { defaults.string(forKey: "server") ?? "" }
        set { defaults.set(newValue, forKey: "server") }
    }
    public var fingerprint: String {
        get { defaults.string(forKey: "fingerprint") ?? "" }
        set { defaults.set(newValue, forKey: "fingerprint") }
    }
    public var secret: String {
        get { defaults.string(forKey: "secret") ?? "" }
        set { defaults.set(newValue, forKey: "secret") }
    }
    public var group: String {
        get { defaults.string(forKey: "group") ?? "" }
        set { defaults.set(newValue, forKey: "group") }
    }
    public var name: String {
        get { defaults.string(forKey: "name") ?? "iOS device" }
        set { defaults.set(newValue, forKey: "name") }
    }
    public var consentFor: [String] {
        get { defaults.stringArray(forKey: "consent_for") ?? ["view"] }
        set { defaults.set(newValue, forKey: "consent_for") }
    }

    public var agentId: String {
        if let id = defaults.string(forKey: "agent_id") { return id }
        let id = UUID().uuidString.lowercased()
        defaults.set(id, forKey: "agent_id")
        return id
    }

    /// Identity token issued by the console, per agent role (app / screen extension).
    public func token(for agentId: String) -> String { defaults.string(forKey: "token." + agentId) ?? "" }
    public func setToken(_ t: String, for agentId: String) { defaults.set(t, forKey: "token." + agentId) }

    public var isConfigured: Bool { !server.isEmpty && !fingerprint.isEmpty && !secret.isEmpty }

    /// Applies an "RC1-..." enrollment code generated by the console.
    public func apply(enrollmentCode code: String) throws {
        let c = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard c.hasPrefix("RC1-") else { throw WireError.badFrame("not a RemoteCare enrollment code") }
        var b64 = String(c.dropFirst(4)).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let raw = Data(base64Encoded: b64),
              let j = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let s = j["s"] as? String, let f = j["f"] as? String, let k = j["k"] as? String
        else { throw WireError.badFrame("invalid enrollment code") }
        server = s
        fingerprint = f
        secret = k
        group = j["g"] as? String ?? ""
        if let cf = j["c"] as? [String] { consentFor = cf }
    }
}
'@

W 'mobile\ios\RemoteCareKit\Sources\RemoteCareKit\AgentClient.swift' @'
import Foundation
import Network

public typealias RequestHandler = (_ params: [String: Any], _ payload: Data) async throws -> ([String: Any], Data)
public typealias NotificationHandler = (_ params: [String: Any], _ payload: Data) -> Void

/// Error returned to the console with code "denied".
public struct Denied: Error, LocalizedError {
    public let message: String
    public init(_ m: String) { message = m }
    public var errorDescription: String? { message }
}

/// Auto-reconnecting connection to the RemoteCare console (TLS with certificate pinning).
/// Mirrors remotecare/agent/core.py and the Android AgentConnection.
public final class AgentClient {
    public enum Role { case app, screenBroadcast }

    public let config: AgentConfig
    public let role: Role
    public var onStatus: ((String) -> Void)?
    private var handlers: [String: RequestHandler] = [:]
    private var notifications: [String: NotificationHandler] = [:]
    public private(set) var capabilities: Set<String> = []
    private var connection: NWConnection?
    private var task: Task<Void, Never>?
    private let queue = DispatchQueue(label: "remotecare.net")

    public init(config: AgentConfig = AgentConfig(), role: Role) {
        self.config = config
        self.role = role
        DeviceInfo.register(on: self)
        if role == .app { SandboxFiles.register(on: self) }
    }

    public var agentId: String { role == .app ? config.agentId : config.agentId + "-screen" }

    public func method(_ name: String, capability: String? = nil, _ h: @escaping RequestHandler) {
        handlers[name] = h
        if let c = capability { capabilities.insert(c) }
    }

    public func notification(_ name: String, _ h: @escaping NotificationHandler) {
        notifications[name] = h
    }

    public func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            var delay: UInt64 = 2
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    try await self.runOnce()
                    delay = 2
                } catch {
                    self.status("Disconnected: \(error.localizedDescription)")
                }
                self.connection?.cancel()
                self.connection = nil
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                delay = min(delay * 2, 60)
            }
        }
    }

    public func stop() {
        task?.cancel()
        task = nil
        connection?.cancel()
        connection = nil
        status("Stopped")
    }

    private func status(_ s: String) {
        DispatchQueue.main.async { self.onStatus?(s) }
    }

    // MARK: - connection

    private func runOnce() async throws {
        guard config.isConfigured else { throw WireError.rejected("not enrolled") }
        let server = config.server
        let idx = server.lastIndex(of: ":")
        let host = idx.map { String(server[..<$0]) } ?? server
        let port = idx.flatMap { UInt16(server[server.index(after: $0)...]) } ?? 47900
        status("Connecting to \(host):\(port)...")

        let expected = Wire.normalize(config.fingerprint)
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        // Pin the console certificate: accept exactly the fingerprint from the enrollment code.
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
                  let leaf = chain.first else { complete(false); return }
            complete(Wire.fingerprint(SecCertificateCopyData(leaf) as Data) == expected)
        }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        let params = NWParameters(tls: tls, tcp: tcp)
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params)
        connection = conn
        try await waitReady(conn)

        let challenge = try await readFrame(conn).header
        guard challenge["t"] as? String == "challenge", let nonce = challenge["nonce"] as? String else {
            throw WireError.badFrame("expected challenge")
        }
        var hello: [String: Any] = [
            "t": "hello", "agent_id": agentId,
            "hmac": Wire.hmacHex(key: config.secret, nonce: nonce, agentId: agentId),
            "info": info(),
        ]
        let token = config.token(for: agentId)
        if !token.isEmpty { hello["token_proof"] = Wire.hmacHex(key: token, nonce: nonce, agentId: agentId) }
        try await send(Frame(header: hello))
        let welcome = try await readFrame(conn).header
        guard welcome["t"] as? String == "welcome" else {
            throw WireError.rejected(welcome["reason"] as? String ?? "unknown")
        }
        if let t = welcome["token"] as? String { config.setToken(t, for: agentId) }
        status("Connected to \(host):\(port)")

        let statusTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await self?.sendEvent("status", DeviceInfo.quickStatus())
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        defer { statusTask.cancel() }
        while !Task.isCancelled {
            let f = try await readFrame(conn)
            switch f.header["t"] as? String {
            case "req":
                Task { await self.handle(f) }
            case "ntf":
                if let m = f.header["method"] as? String, let h = notifications[m] {
                    h(f.header["params"] as? [String: Any] ?? [:], f.payload)
                }
            case "ping":
                try await send(Frame(header: ["t": "pong"]))
            default:
                break
            }
        }
    }

    private func handle(_ f: Frame) async {
        let id = f.header["id"] ?? NSNull()
        let method = f.header["method"] as? String ?? ""
        var resp: [String: Any] = ["t": "res", "id": id]
        var payload = Data()
        do {
            guard let h = handlers[method] else { throw WireError.badFrame("unknown method '\(method)'") }
            let (result, data) = try await h(f.header["params"] as? [String: Any] ?? [:], f.payload)
            resp["ok"] = true
            resp["result"] = result
            payload = data
        } catch let d as Denied {
            resp["ok"] = false
            resp["error"] = d.message
            resp["code"] = "denied"
        } catch {
            resp["ok"] = false
            resp["error"] = error.localizedDescription
        }
        try? await send(Frame(header: resp, payload: payload))
    }

    public func sendEvent(_ event: String, _ data: [String: Any], payload: Data = Data()) async throws {
        try await send(Frame(header: ["t": "evt", "event": event, "data": data], payload: payload))
    }

    /// Each frame goes out in a single send() call, so concurrent senders never interleave.
    public func send(_ frame: Frame) async throws {
        guard let conn = connection else { throw WireError.closed }
        let data = try frame.encoded()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    private func waitReady(_ conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var resumed = false
            conn.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    cont.resume()
                case .failed(let e), .waiting(let e):
                    resumed = true
                    cont.resume(throwing: e)
                case .cancelled:
                    resumed = true
                    cont.resume(throwing: WireError.closed)
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
    }

    private func readExactly(_ conn: NWConnection, _ n: Int) async throws -> Data {
        var buf = Data()
        while buf.count < n {
            let want = n - buf.count
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                conn.receive(minimumIncompleteLength: 1, maximumLength: want) { data, _, isComplete, error in
                    if let error {
                        cont.resume(throwing: error)
                    } else if let data, !data.isEmpty {
                        cont.resume(returning: data)
                    } else if isComplete {
                        cont.resume(throwing: WireError.closed)
                    } else {
                        cont.resume(returning: Data())
                    }
                }
            }
            buf.append(chunk)
        }
        return buf
    }

    private func readFrame(_ conn: NWConnection) async throws -> Frame {
        let head = try await readExactly(conn, 8)
        let hlen = Wire.readU32(head, at: 0)
        let plen = Wire.readU32(head, at: 4)
        guard hlen > 0, hlen <= Wire.maxHeader, plen <= Wire.maxPayload else {
            throw WireError.badFrame("invalid frame sizes")
        }
        let h = try await readExactly(conn, hlen)
        guard let header = try JSONSerialization.jsonObject(with: h) as? [String: Any] else {
            throw WireError.badFrame("header is not an object")
        }
        var payload = Data()
        if plen > 0 {
            payload = try await readExactly(conn, plen)
        }
        return Frame(header: header, payload: payload)
    }

    private func info() -> [String: Any] {
        let screenOnly = role == .screenBroadcast
        return [
            "name": screenOnly ? "\(config.name) (screen broadcast)" : config.name,
            "group": config.group,
            "hostname": DeviceInfo.modelIdentifier(),
            "os": "iOS",
            "os_version": "iOS " + ProcessInfo.processInfo.operatingSystemVersionString,
            "arch": "arm64",
            "user": "",
            "agent_version": "0.1.0",
            "agent_platform": screenOnly ? "ios-broadcast" : "ios",
            "protocol": 1,
            "capabilities": Array(capabilities).sorted(),
            "policy": [
                "processes": false, "files": !screenOnly, "shell": false,
                "view": screenOnly, "control": false, "consent_for": [String](),
            ] as [String: Any],
        ]
    }
}
'@

W 'mobile\ios\RemoteCareKit\Sources\RemoteCareKit\Handlers.swift' @'
import Foundation

/// sys.info / status (no UIKit so it also works inside the broadcast extension).
enum DeviceInfo {
    static func modelIdentifier() -> String {
        var u = utsname()
        uname(&u)
        return withUnsafeBytes(of: &u.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }

    static func quickStatus() -> [String: Any] {
        ["uptime": Int(ProcessInfo.processInfo.systemUptime), "users": [String]()]
    }

    static func register(on c: AgentClient) {
        c.method("sys.info", capability: "sysinfo") { _, _ in
            let pi = ProcessInfo.processInfo
            var disks: [[String: Any]] = []
            if let a = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()),
               let total = (a[.systemSize] as? NSNumber)?.int64Value,
               let free = (a[.systemFreeSize] as? NSNumber)?.int64Value {
                disks.append(["device": "internal", "mount": "/", "fstype": "apfs", "total": total,
                              "used": total - free, "free": free,
                              "percent": total > 0 ? Double(total - free) * 100 / Double(total) : 0])
            }
            let boot = Date().timeIntervalSince1970 - pi.systemUptime
            let result: [String: Any] = [
                "hostname": modelIdentifier(), "platform": "iOS " + pi.operatingSystemVersionString,
                "system": "iOS", "release": pi.operatingSystemVersionString, "version": "",
                "machine": modelIdentifier(), "processor": "Apple silicon",
                "cpu_logical": pi.processorCount, "cpu_physical": pi.processorCount,
                "cpu_freq_mhz": NSNull(), "cpu_percent": 0,
                "mem_total": pi.physicalMemory, "mem_used": 0, "mem_percent": 0,
                "swap_total": 0, "swap_used": 0, "boot_time": boot, "disks": disks,
                "network": [[String: Any]](), "users": [[String: Any]](), "battery": NSNull(),
                "python": "", "agent_version": "0.1.0", "agent_pid": Int(pi.processIdentifier),
            ]
            return (result, Data())
        }
        c.method("agent.ping") { _, _ in (["time": Date().timeIntervalSince1970], Data()) }
    }
}

/// fs.* limited to the app's Documents folder (visible to the user in the Files app).
enum SandboxFiles {
    static var root: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    static func url(_ params: [String: Any], _ key: String = "path") throws -> URL {
        guard let p = params[key] as? String, !p.isEmpty else { throw WireError.badFrame("empty path") }
        let u = URL(fileURLWithPath: p).standardizedFileURL
        guard u.path.hasPrefix(root.standardizedFileURL.path) else {
            throw Denied("iOS only allows access to the RemoteCare Documents folder")
        }
        return u
    }

    static func entry(_ u: URL) -> [String: Any] {
        let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
        return ["name": u.lastPathComponent, "dir": v?.isDirectory ?? false, "size": v?.fileSize ?? 0,
                "mtime": v?.contentModificationDate?.timeIntervalSince1970 ?? 0, "mode": "-rw-",
                "link": false, "hidden": u.lastPathComponent.hasPrefix(".")]
    }

    static func register(on c: AgentClient) {
        let fm = FileManager.default
        c.method("fs.roots", capability: "files") { _, _ in
            (["roots": [["path": root.path, "label": "RemoteCare Documents"]], "home": root.path, "sep": "/"], Data())
        }
        c.method("fs.list") { p, _ in
            let dir = try url(p)
            let items = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            let entries = items.map(entry).sorted {
                let (a, b) = ($0["dir"] as? Bool ?? false, $1["dir"] as? Bool ?? false)
                return a != b ? a : (($0["name"] as? String ?? "") < ($1["name"] as? String ?? ""))
            }
            let parent = dir.path == root.path ? dir.path : dir.deletingLastPathComponent().path
            return (["path": dir.path, "parent": parent, "entries": entries], Data())
        }
        c.method("fs.stat") { p, _ in try (entry(url(p)), Data()) }
        c.method("fs.read") { p, _ in
            let u = try url(p)
            let offset = (p["offset"] as? NSNumber)?.uint64Value ?? 0
            let length = min((p["length"] as? NSNumber)?.intValue ?? 524_288, 4 * 1024 * 1024)
            let h = try FileHandle(forReadingFrom: u)
            defer { try? h.close() }
            let size = try h.seekToEnd()
            try h.seek(toOffset: offset)
            let data = try h.read(upToCount: length) ?? Data()
            return (["size": size, "offset": offset, "eof": offset + UInt64(data.count) >= size], data)
        }
        c.method("fs.write") { p, payload in
            let u = try url(p)
            let offset = (p["offset"] as? NSNumber)?.uint64Value ?? 0
            if offset == 0, p["truncate"] as? Bool == true {
                try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
                try payload.write(to: u)
            } else {
                let h = try FileHandle(forWritingTo: u)
                defer { try? h.close() }
                try h.seek(toOffset: offset)
                try h.write(contentsOf: payload)
            }
            return (["written": payload.count], Data())
        }
        c.method("fs.mkdir") { p, _ in
            try fm.createDirectory(at: url(p), withIntermediateDirectories: true)
            return ([:], Data())
        }
        c.method("fs.delete") { p, _ in
            try fm.removeItem(at: url(p))
            return ([:], Data())
        }
        c.method("fs.rename") { p, _ in
            try fm.moveItem(at: url(p, "src"), to: url(p, "dst"))
            return ([:], Data())
        }
        c.method("fs.walk") { p, _ in
            let base = try url(p)
            var files: [[String: Any]] = []
            var dirs: [String] = []
            let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
            if let e = fm.enumerator(at: base, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) {
                for case let u as URL in e {
                    let rel = String(u.standardizedFileURL.path.dropFirst(prefix.count))
                    let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                    if v?.isDirectory == true { dirs.append(rel) } else { files.append(["rel": rel, "size": v?.fileSize ?? 0]) }
                }
            }
            return (["path": base.path, "files": files, "dirs": dirs], Data())
        }
    }
}
'@

W 'mobile\ios\RemoteCareKit\Sources\RemoteCareKit\ScreenBroadcaster.swift' @'
import CoreImage
import CoreMedia
import Foundation
import ImageIO

/// Used by the Broadcast Upload Extension: turns ReplayKit video buffers into
/// RemoteCare "screen.frame" events (view-only; iOS offers no input-injection API).
public final class ScreenBroadcaster {
    private final class Session {
        let id: String
        var fps: Double
        var quality: Double
        var scale: Double
        var inflight = 0
        var lastSent = Date.distantPast
        var lastAck = Date()
        var seq = 0
        init(id: String, fps: Double, quality: Double, scale: Double) {
            self.id = id; self.fps = fps; self.quality = quality; self.scale = scale
        }
    }

    private let client: AgentClient
    private var sessions: [String: Session] = [:]
    private let lock = NSLock()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let maxSide: CGFloat = 1280     // broadcast extensions are limited to ~50 MB RAM

    public init(client: AgentClient) {
        self.client = client
        client.method("screen.monitors", capability: "screen") { _, _ in
            (["monitors": [["index": 1, "left": 0, "top": 0, "width": 0, "height": 0, "label": "Device screen"]],
              "warning": NSNull()], Data())
        }
        client.method("screen.start") { [weak self] p, _ in
            guard let self else { throw WireError.closed }
            if p["control"] as? Bool == true {
                throw Denied("iOS does not allow remote control - view only")
            }
            let id = String(UUID().uuidString.prefix(12)).lowercased()
            let s = Session(id: id, fps: (p["fps"] as? NSNumber)?.doubleValue ?? 10,
                            quality: Double((p["quality"] as? NSNumber)?.intValue ?? 60) / 100,
                            scale: (p["scale"] as? NSNumber)?.doubleValue ?? 1)
            self.lock.lock(); self.sessions[id] = s; self.lock.unlock()
            return (["session": id, "control": false,
                     "warning": "iOS: view only. The user can stop the broadcast from Control Center."], Data())
        }
        client.method("screen.set_control") { _, _ in throw Denied("iOS does not allow remote control") }
        client.method("screen.stop") { [weak self] p, _ in
            self?.lock.lock(); self?.sessions[p["session"] as? String ?? ""] = nil; self?.lock.unlock()
            return ([:], Data())
        }
        client.notification("screen.ack") { [weak self] p, _ in
            guard let self else { return }
            self.lock.lock()
            if let s = self.sessions[p["session"] as? String ?? ""] {
                s.inflight = max(0, s.inflight - 1)
                s.lastAck = Date()
            }
            self.lock.unlock()
        }
        client.notification("screen.config") { [weak self] p, _ in
            guard let self else { return }
            self.lock.lock()
            if let s = self.sessions[p["session"] as? String ?? ""] {
                if let f = p["fps"] as? NSNumber { s.fps = f.doubleValue }
                if let q = p["quality"] as? NSNumber { s.quality = q.doubleValue / 100 }
                if let sc = p["scale"] as? NSNumber { s.scale = sc.doubleValue }
            }
            self.lock.unlock()
        }
    }

    /// Call from RPBroadcastSampleHandler.processSampleBuffer for `.video` buffers.
    public func offer(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lock.lock()
        let now = Date()
        let due = sessions.values.filter { s in
            if s.inflight >= 2 && now.timeIntervalSince(s.lastAck) > 3 { s.inflight = 0 }
            return s.inflight < 2 && now.timeIntervalSince(s.lastSent) >= 1.0 / max(s.fps, 0.5)
        }
        due.forEach { $0.lastSent = now; $0.inflight += 1; $0.seq += 1 }
        let work = due.map { ($0.id, $0.seq, $0.quality, $0.scale) }
        lock.unlock()
        guard !work.isEmpty else { return }

        let source = CIImage(cvPixelBuffer: pixelBuffer)
        let ext = source.extent
        for (id, seq, quality, scale) in work {
            let s = min(1.0, maxSide / max(ext.width, ext.height)) * CGFloat(scale)
            let image = s < 0.999 ? source.transformed(by: CGAffineTransform(scaleX: s, y: s)) : source
            let opts = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality]
            guard let jpeg = ciContext.jpegRepresentation(of: image, colorSpace: CGColorSpaceCreateDeviceRGB(),
                                                          options: opts) else { continue }
            let w = Int(image.extent.width), h = Int(image.extent.height)
            let data: [String: Any] = ["session": id, "seq": seq, "w": w, "h": h, "key": true, "cursor": NSNull(),
                                       "rects": [[0, 0, w, h, jpeg.count]]]
            Task { try? await self.client.sendEvent("screen.frame", data, payload: jpeg) }
        }
    }
}
'@

W 'mobile\ios\App\RemoteCareAgentApp.swift' @'
import ReplayKit
import RemoteCareKit
import SwiftUI

@main
struct RemoteCareAgentApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

final class AgentModel: ObservableObject {
    let config = AgentConfig()
    lazy var client: AgentClient = {
        let c = AgentClient(config: config, role: .app)
        c.onStatus = { [weak self] s in self?.status = s }
        return c
    }()
    @Published var status = "Stopped"
    @Published var connected = false

    func toggle() {
        if connected { client.stop() } else { client.start() }
        connected.toggle()
    }
}

/// Wraps the system broadcast picker; the user starts/stops screen sharing with it.
struct BroadcastPicker: UIViewRepresentable {
    /// Bundle id of the Broadcast Upload Extension target (see project.yml).
    static let extensionBundleId = "com.example.remotecare.agent.broadcast"

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 60, height: 60))
        v.preferredExtension = Self.extensionBundleId
        v.showsMicrophoneButton = false
        return v
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}

struct ContentView: View {
    @StateObject private var model = AgentModel()
    @State private var code = ""
    @State private var name = ""
    @State private var message = ""

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Status")) {
                    Text(model.status)
                    Button(model.connected ? "Disconnect" : "Connect") { model.toggle() }
                        .disabled(!model.config.isConfigured)
                }
                Section(header: Text("Enrollment"),
                        footer: Text(model.config.isConfigured ? "Console: \(model.config.server)" : "Not enrolled")) {
                    TextField("Paste enrollment code (RC1-...)", text: $code)
                        .autocapitalization(.none).disableAutocorrection(true)
                    TextField("Device name", text: $name)
                    Button("Save") {
                        do {
                            if !code.isEmpty { try model.config.apply(enrollmentCode: code) }
                            if !name.isEmpty { model.config.name = name }
                            code = ""
                            message = "Saved"
                        } catch {
                            message = error.localizedDescription
                        }
                    }
                    if !message.isEmpty { Text(message).font(.footnote) }
                }
                Section(header: Text("Share my screen"),
                        footer: Text("Tap the button and choose 'Start Broadcast'. Your support team can then VIEW "
                                     + "your screen. Stop at any time from here or from Control Center. "
                                     + "iOS does not allow remote control.")) {
                    HStack {
                        BroadcastPicker().frame(width: 60, height: 60)
                        Text("Start / stop screen sharing")
                    }
                }
                Section(header: Text("Files")) {
                    Text("Put files you want to share in Files > On My iPhone > RemoteCare. "
                         + "Support can only see that folder.")
                        .font(.footnote)
                }
            }
            .navigationTitle("RemoteCare")
            .onAppear { name = model.config.name }
        }
    }
}
'@

W 'mobile\ios\BroadcastExtension\SampleHandler.swift' @'
import CoreMedia
import RemoteCareKit
import ReplayKit

/// Broadcast Upload Extension: runs only while the user is broadcasting.  It opens its own
/// connection to the console (appearing as "<device> (screen broadcast)") and streams frames.
final class SampleHandler: RPBroadcastSampleHandler {
    private var client: AgentClient?
    private var broadcaster: ScreenBroadcaster?

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        let config = AgentConfig()
        guard config.isConfigured else {
            finishBroadcastWithError(NSError(domain: "RemoteCare", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Open the RemoteCare app and enroll this device first."]))
            return
        }
        let c = AgentClient(config: config, role: .screenBroadcast)
        broadcaster = ScreenBroadcaster(client: c)
        client = c
        c.start()
    }

    override func broadcastFinished() {
        client?.stop()
        client = nil
        broadcaster = nil
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        if sampleBufferType == .video {
            broadcaster?.offer(sampleBuffer)
        }
    }
}
'@

Write-Host "PART 5 of 6: iOS agent - done" -ForegroundColor Green
