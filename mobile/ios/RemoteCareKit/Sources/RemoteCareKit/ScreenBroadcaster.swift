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
