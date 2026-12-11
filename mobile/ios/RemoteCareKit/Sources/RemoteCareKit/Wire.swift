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
