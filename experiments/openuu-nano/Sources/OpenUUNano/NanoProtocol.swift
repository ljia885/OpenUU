import CNanoWire
import CoreGraphics
import Foundation

// MARK: - Zero-Overhead Bilingual Helper (简体中文 / English)

enum NanoLang {
    static let didChangeNotification = Notification.Name("ren.1kb.openuu.nano.langDidChange")
    private static let store = UserDefaults(suiteName: "ren.1kb.openuu.nano") ?? .standard
    private static let lock = NSLock()
    private static var cachedZh: Bool = {
        if let saved = store.string(forKey: "app_lang") {
            return saved == "zh"
        }
        let sys = Locale.preferredLanguages.first?.lowercased() ?? "en"
        return sys.hasPrefix("zh")
    }()

    static var isZh: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cachedZh
    }

    static func toggle() {
        lock.lock()
        cachedZh.toggle()
        let next = cachedZh
        lock.unlock()
        store.set(next ? "zh" : "en", forKey: "app_lang")
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    @inline(__always)
    static func s(_ zh: String, _ en: String) -> String {
        isZh ? zh : en
    }

    static func localizeError(_ raw: String) -> String {
        guard isZh else { return raw }
        if raw.contains("Invalid PIN") { return "PIN 验证码错误" }
        if raw.contains("Cannot resolve") { return "无法解析主机地址" }
        if raw.contains("Connection refused") { return "连接被拒绝或超时（请确认对方已开启共享、局域网权限或 Tailscale 互通）" }
        if raw.contains("Handshake failed") { return "握手失败" }
        if raw.contains("Disconnected") { return "已与被控端断开连接" }
        return raw
    }
}

struct NanoPeerCandidate: Equatable {
    enum SourceKind: Equatable {
        case lanNano
        case tailscaleNano
        case tailscaleOnline
        case loopback
    }

    let name: String
    let ip: String
    let port: UInt16
    let kind: SourceKind

    var endpoint: String { "\(ip):\(port)" }

    var displayTitle: String {
        switch kind {
        case .lanNano:
            return NanoLang.s("[局域网] \(name) (\(endpoint))", "[LAN] \(name) (\(endpoint))")
        case .tailscaleNano:
            return "[Tailscale · Nano] \(name) (\(endpoint))"
        case .tailscaleOnline:
            return NanoLang.s("[Tailscale 在线] \(name) (\(ip))", "[Tailscale] \(name) (\(ip))")
        case .loopback:
            return NanoLang.s("[本机回环测试] \(name) (\(endpoint))", "[This Mac Loopback] \(name) (\(endpoint))")
        }
    }
}

enum NanoPeerScanner {
    /// Queries local Tailscale CLI (`status --json`) if installed to find online Tailnet peers without embedding any SDK.
    private static func queryOnlineTailscalePeers() -> [(name: String, ip: String)] {
        let candidates = [
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "/usr/local/bin/tailscale",
            "/opt/homebrew/bin/tailscale"
        ]
        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return []
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["status", "--json"]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return []
        }

        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              !data.isEmpty,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let peerMap = root["Peer"] as? [String: Any] else {
            return []
        }

        var results: [(String, String)] = []
        for (_, val) in peerMap {
            guard let dict = val as? [String: Any],
                  (dict["Online"] as? Bool) == true,
                  let ips = dict["TailscaleIPs"] as? [String],
                  let ipv4 = ips.first(where: { !$0.contains(":") }) else {
                continue
            }
            let host = (dict["HostName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ipv4
            results.append((host.isEmpty ? ipv4 : host, ipv4))
        }
        return results.sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }
    }

    /// Passive initial peer list (Tailscale CLI online peers + local loopback) — sends ZERO network packets on launch so macOS never pops up unexpected Local Network dialogs!
    static func passiveList(defaultPort: UInt16, localHostPort: UInt16) -> [NanoPeerCandidate] {
        let probePort = defaultPort > 0 ? defaultPort : UInt16(NW_DEFAULT_PORT)
        var list: [NanoPeerCandidate] = queryOnlineTailscalePeers().map {
            NanoPeerCandidate(name: $0.name, ip: $0.ip, port: probePort, kind: .tailscaleOnline)
        }
        if localHostPort > 0 {
            let myName = Host.current().localizedName ?? "Mac"
            list.append(NanoPeerCandidate(name: myName, ip: "127.0.0.1", port: localHostPort, kind: .loopback))
        }
        return list
    }

    /// Active UDP scan: broadcasts across physical LAN subnets + probes online Tailscale peers (invoked ONLY when user clicks Scan).
    static func scan(defaultPort: UInt16, localHostPort: UInt16) -> [NanoPeerCandidate] {
        let tsPeers = queryOnlineTailscalePeers()
        let tsIPs = tsPeers.map(\.ip)
        let probePort = defaultPort > 0 ? defaultPort : UInt16(NW_DEFAULT_PORT)

        var rawFound = [nw_discovered_peer_t](repeating: nw_discovered_peer_t(), count: 32)
        let foundCount: Int32 = tsIPs.withCStrings { cPtrs in
            var mutablePtrs = cPtrs
            return mutablePtrs.withUnsafeMutableBufferPointer { buf in
                nw_discover_peers(probePort, buf.baseAddress, Int32(buf.count), 180, &rawFound, 32)
            }
        }

        var list: [NanoPeerCandidate] = []
        var respondedIPs: Set<String> = []
        var hasLoopback = false

        if foundCount > 0 {
            for i in 0..<Int(foundCount) {
                let item = rawFound[i]
                let host = withUnsafePointer(to: item.hostname) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 64) { String(cString: $0) }
                }
                let ip = withUnsafePointer(to: item.ip) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 64) { String(cString: $0) }
                }
                respondedIPs.insert(ip)
                if item.is_loopback {
                    hasLoopback = true
                    list.append(NanoPeerCandidate(name: host.isEmpty ? "Mac" : host, ip: "127.0.0.1", port: item.port, kind: .loopback))
                } else if item.is_tailscale {
                    let friendly = tsPeers.first(where: { $0.ip == ip })?.name ?? (host.isEmpty ? ip : host)
                    list.append(NanoPeerCandidate(name: friendly, ip: ip, port: item.port, kind: .tailscaleNano))
                } else {
                    list.append(NanoPeerCandidate(name: host.isEmpty ? ip : host, ip: ip, port: item.port, kind: .lanNano))
                }
            }
        }

        // Also include online Tailscale peers even if they haven't launched Nano on defaultPort yet
        for tp in tsPeers where !respondedIPs.contains(tp.ip) {
            list.append(NanoPeerCandidate(name: tp.name, ip: tp.ip, port: probePort, kind: .tailscaleOnline))
        }

        // Always include local loopback if local Host is active on a non-default port or wasn't seen yet
        if !hasLoopback && localHostPort > 0 {
            let myName = Host.current().localizedName ?? "Mac"
            list.append(NanoPeerCandidate(name: myName, ip: "127.0.0.1", port: localHostPort, kind: .loopback))
        }

        // Order: LAN Nano -> Tailscale Nano -> Tailscale Online -> Loopback
        return list.sorted { a, b in
            func rank(_ k: NanoPeerCandidate.SourceKind) -> Int {
                switch k {
                case .lanNano: return 0
                case .tailscaleNano: return 1
                case .tailscaleOnline: return 2
                case .loopback: return 3
                }
            }
            let ra = rank(a.kind), rb = rank(b.kind)
            if ra != rb { return ra < rb }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }
}

private extension Array where Element == String {
    func withCStrings<R>(_ body: ([UnsafePointer<CChar>?]) -> R) -> R {
        var ptrs: [UnsafePointer<CChar>?] = []
        ptrs.reserveCapacity(count)
        func helper(_ idx: Int) -> R {
            if idx == count {
                return body(ptrs)
            }
            return self[idx].withCString { cStr in
                ptrs.append(cStr)
                return helper(idx + 1)
            }
        }
        return helper(0)
    }
}

struct NanoRemoteWindow: Equatable {
    let windowID: UInt32
    let width: UInt16
    let height: UInt16
    let appName: String
    let title: String
}

enum NanoWindowKind: UInt8, Equatable {
    case primaryNormal = 0     // Primary subscribed normal window
    case childNormal = 1       // Newly opened child/dialog normal window of the same app
    case floatingPopover = 2   // Context menu, dropdown, emoji picker, or floating panel
    case overlayPreview = 3    // Non-interactive secondary hover preview above a popover
}

struct NanoTopologyWindow: Equatable {
    let windowID: UInt32
    let parentWindowID: UInt32
    let kind: NanoWindowKind
    let relX: Int16
    let relY: Int16
    let width: UInt16
    let height: UInt16
    let appName: String
    let title: String
}

enum NanoWireCodec {
    // Compact binary format for NW_MSG_WIN_TOPOLOGY:
    // [2B count BE]
    // Repeated:
    //   [4B windowID BE][4B parentWindowID BE][1B kind][2B relX BE][2B relY BE][2B width BE][2B height BE][1B appLen][appUTF8][2B titleLen BE][titleUTF8]
    static func encodeTopology(_ items: [NanoTopologyWindow]) -> Data {
        var out = Data()
        let capped = Array(items.prefix(128))
        var countBE = UInt16(capped.count).bigEndian
        withUnsafeBytes(of: &countBE) { out.append(contentsOf: $0) }

        for item in capped {
            var wid = item.windowID.bigEndian
            var pid = item.parentWindowID.bigEndian
            var rx = item.relX.bigEndian
            var ry = item.relY.bigEndian
            var ww = item.width.bigEndian
            var wh = item.height.bigEndian
            withUnsafeBytes(of: &wid) { out.append(contentsOf: $0) }
            withUnsafeBytes(of: &pid) { out.append(contentsOf: $0) }
            out.append(item.kind.rawValue)
            withUnsafeBytes(of: &rx) { out.append(contentsOf: $0) }
            withUnsafeBytes(of: &ry) { out.append(contentsOf: $0) }
            withUnsafeBytes(of: &ww) { out.append(contentsOf: $0) }
            withUnsafeBytes(of: &wh) { out.append(contentsOf: $0) }

            let appBytes = Array(item.appName.utf8.prefix(255))
            out.append(UInt8(appBytes.count))
            out.append(contentsOf: appBytes)

            let titleBytes = Array(item.title.utf8.prefix(512))
            var tlen = UInt16(titleBytes.count).bigEndian
            withUnsafeBytes(of: &tlen) { out.append(contentsOf: $0) }
            out.append(contentsOf: titleBytes)
        }
        return out
    }

    static func decodeTopology(_ ptr: UnsafePointer<UInt8>, len: Int) -> [NanoTopologyWindow] {
        guard len >= 2 else { return [] }
        let count = (Int(ptr[0]) << 8) | Int(ptr[1])
        var off = 2
        var result: [NanoTopologyWindow] = []
        result.reserveCapacity(min(count, 64))

        for _ in 0..<count {
            guard off + 18 <= len else { break }
            let wid = (UInt32(ptr[off]) << 24)
                | (UInt32(ptr[off + 1]) << 16)
                | (UInt32(ptr[off + 2]) << 8)
                | UInt32(ptr[off + 3])
            let pid = (UInt32(ptr[off + 4]) << 24)
                | (UInt32(ptr[off + 5]) << 16)
                | (UInt32(ptr[off + 6]) << 8)
                | UInt32(ptr[off + 7])
            let kindRaw = ptr[off + 8]
            let rxBits = (UInt16(ptr[off + 9]) << 8) | UInt16(ptr[off + 10])
            let ryBits = (UInt16(ptr[off + 11]) << 8) | UInt16(ptr[off + 12])
            let rx = Int16(bitPattern: rxBits)
            let ry = Int16(bitPattern: ryBits)
            let ww = (UInt16(ptr[off + 13]) << 8) | UInt16(ptr[off + 14])
            let wh = (UInt16(ptr[off + 15]) << 8) | UInt16(ptr[off + 16])
            let appLen = Int(ptr[off + 17])
            off += 18

            guard off + appLen + 2 <= len else { break }
            let appStr = String(decoding: UnsafeBufferPointer(start: ptr.advanced(by: off), count: appLen), as: UTF8.self)
            off += appLen

            let titleLen = (Int(ptr[off]) << 8) | Int(ptr[off + 1])
            off += 2
            guard off + titleLen <= len else { break }
            let titleStr = String(decoding: UnsafeBufferPointer(start: ptr.advanced(by: off), count: titleLen), as: UTF8.self)
            off += titleLen

            let kind = NanoWindowKind(rawValue: kindRaw) ?? .floatingPopover
            result.append(
                NanoTopologyWindow(
                    windowID: wid,
                    parentWindowID: pid,
                    kind: kind,
                    relX: rx,
                    relY: ry,
                    width: ww,
                    height: wh,
                    appName: appStr,
                    title: titleStr
                )
            )
        }
        return result
    }
    // Compact binary format for NW_MSG_WINDOW_LIST:
    // [2B count BE]
    // Repeated:
    //   [4B windowID BE][2B width BE][2B height BE][1B appLen][appUTF8][2B titleLen BE][titleUTF8]
    static func encodeWindowList(_ windows: [NanoRemoteWindow]) -> Data {
        var out = Data()
        let capped = Array(windows.prefix(256))
        var countBE = UInt16(capped.count).bigEndian
        withUnsafeBytes(of: &countBE) { out.append(contentsOf: $0) }

        for w in capped {
            var wid = w.windowID.bigEndian
            var ww = w.width.bigEndian
            var wh = w.height.bigEndian
            withUnsafeBytes(of: &wid) { out.append(contentsOf: $0) }
            withUnsafeBytes(of: &ww) { out.append(contentsOf: $0) }
            withUnsafeBytes(of: &wh) { out.append(contentsOf: $0) }

            let appBytes = Array(w.appName.utf8.prefix(255))
            out.append(UInt8(appBytes.count))
            out.append(contentsOf: appBytes)

            let titleBytes = Array(w.title.utf8.prefix(1024))
            var tlen = UInt16(titleBytes.count).bigEndian
            withUnsafeBytes(of: &tlen) { out.append(contentsOf: $0) }
            out.append(contentsOf: titleBytes)
        }
        return out
    }

    static func decodeWindowList(_ ptr: UnsafePointer<UInt8>, len: Int) -> [NanoRemoteWindow] {
        guard len >= 2 else { return [] }
        let count = (Int(ptr[0]) << 8) | Int(ptr[1])
        var off = 2
        var result: [NanoRemoteWindow] = []
        result.reserveCapacity(min(count, 128))

        for _ in 0..<count {
            guard off + 9 <= len else { break }
            let wid = (UInt32(ptr[off]) << 24)
                | (UInt32(ptr[off + 1]) << 16)
                | (UInt32(ptr[off + 2]) << 8)
                | UInt32(ptr[off + 3])
            let ww = (UInt16(ptr[off + 4]) << 8) | UInt16(ptr[off + 5])
            let wh = (UInt16(ptr[off + 6]) << 8) | UInt16(ptr[off + 7])
            let appLen = Int(ptr[off + 8])
            off += 9

            guard off + appLen + 2 <= len else { break }
            let appStr = String(decoding: UnsafeBufferPointer(start: ptr.advanced(by: off), count: appLen), as: UTF8.self)
            off += appLen

            let titleLen = (Int(ptr[off]) << 8) | Int(ptr[off + 1])
            off += 2
            guard off + titleLen <= len else { break }
            let titleStr = String(decoding: UnsafeBufferPointer(start: ptr.advanced(by: off), count: titleLen), as: UTF8.self)
            off += titleLen

            result.append(NanoRemoteWindow(windowID: wid, width: ww, height: wh, appName: appStr, title: titleStr))
        }
        return result
    }

    static func encodeUInt32(_ val: UInt32) -> [UInt8] {
        [
            UInt8((val >> 24) & 0xFF),
            UInt8((val >> 16) & 0xFF),
            UInt8((val >> 8) & 0xFF),
            UInt8(val & 0xFF)
        ]
    }

    static func decodeUInt32(_ ptr: UnsafePointer<UInt8>, len: Int) -> UInt32? {
        guard len >= 4 else { return nil }
        return (UInt32(ptr[0]) << 24)
            | (UInt32(ptr[1]) << 16)
            | (UInt32(ptr[2]) << 8)
            | UInt32(ptr[3])
    }

    static func discoverLocalIPs() -> [(ifname: String, ip: String, isTailscale: Bool, isIPv6: Bool)] {
        var raw = [nw_local_ip_t](repeating: nw_local_ip_t(), count: 16)
        let n = nw_list_local_ips(&raw, 16)
        guard n > 0 else { return [] }
        var out: [(String, String, Bool, Bool)] = []
        for i in 0..<Int(n) {
            let item = raw[i]
            let ifname = withUnsafePointer(to: item.ifname) {
                $0.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) }
            }
            let ip = withUnsafePointer(to: item.ip) {
                $0.withMemoryRebound(to: CChar.self, capacity: 64) { String(cString: $0) }
            }
            out.append((ifname, ip, item.is_tailscale, item.is_ipv6))
        }
        return out
    }
}
