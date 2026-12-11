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
