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
