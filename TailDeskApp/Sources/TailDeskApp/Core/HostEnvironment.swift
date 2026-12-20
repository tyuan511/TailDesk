import Darwin
import Foundation

struct TailDeskError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

/// Pure-Swift local host environment, machine registry, Tailscale peer discovery,
/// and `/health` probing helpers (replaces the legacy Rust `taildesk-core` FFI layer).
enum HostEnvironment {
    static let appVersion = (Bundle.main.object(forInfoDictionaryKey: "TailDeskVersion") as? String)
        ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        ?? "0.0.0"

    private static var machinesURL: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("TailDesk", isDirectory: true)
            .appendingPathComponent("machines.json")
    }

    static func localInfo() -> LocalHostInfo {
        let arch: String
        #if arch(arm64)
        arch = "aarch64"
        #elseif arch(x86_64)
        arch = "x86_64"
        #else
        arch = "unknown"
        #endif
        return LocalHostInfo(
            hostname: localHostname(),
            ips: localIPv4Addresses(),
            version: appVersion,
            arch: arch
        )
    }

    static func localHostname() -> String {
        var buf = [CChar](repeating: 0, count: 256)
        if gethostname(&buf, buf.count) == 0 {
            let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            if let name = String(bytes: bytes, encoding: .utf8), !name.isEmpty {
                return name.hasSuffix(".local") ? String(name.dropLast(6)) : name
            }
        }
        return Host.current().localizedName ?? "Mac"
    }

    /// Enumerates active non-loopback IPv4 addresses via `getifaddrs`.
    /// Prioritizes Tailscale CGNAT (`100.64.0.0/10`) first, then LAN private ranges,
    /// filtering out fake-ip proxy TUN (`198.18.0.0/15`) and link-local (`169.254.0.0/16`).
    static func localIPv4Addresses() -> [String] {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let head = ifap else { return [] }
        defer { freeifaddrs(head) }

        var ips: [(ip: String, octets: (UInt8, UInt8, UInt8, UInt8))] = []
        var cur: UnsafeMutablePointer<ifaddrs>? = head
        while let ifa = cur {
            let flags = Int32(ifa.pointee.ifa_flags)
            if (flags & IFF_UP) != 0,
               (flags & IFF_LOOPBACK) == 0,
               let addr = ifa.pointee.ifa_addr,
               addr.pointee.sa_family == sa_family_t(AF_INET) {
                let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let raw = UInt32(bigEndian: sin.sin_addr.s_addr)
                let o0 = UInt8((raw >> 24) & 0xFF)
                let o1 = UInt8((raw >> 16) & 0xFF)
                let o2 = UInt8((raw >> 8) & 0xFF)
                let o3 = UInt8(raw & 0xFF)
                let isUnspecified = (o0 == 0 && o1 == 0 && o2 == 0 && o3 == 0)
                let isLoopback = (o0 == 127)
                let isFakeIP = (o0 == 198 && (o1 == 18 || o1 == 19))
                let isLinkLocal = (o0 == 169 && o1 == 254)
                if !isUnspecified && !isLoopback && !isFakeIP && !isLinkLocal {
                    let s = "\(o0).\(o1).\(o2).\(o3)"
                    if !ips.contains(where: { $0.ip == s }) {
                        ips.append((s, (o0, o1, o2, o3)))
                    }
                }
            }
            cur = ifa.pointee.ifa_next
        }

        ips.sort { a, b in
            priority(for: a.octets) < priority(for: b.octets)
        }
        return ips.map(\.ip)
    }

    private static func priority(for o: (UInt8, UInt8, UInt8, UInt8)) -> Int {
        if o.0 == 100 && (o.1 & 0xC0) == 64 { return 0 } // Tailscale CGNAT
        if o.0 == 192 && o.1 == 168 { return 1 }
        if o.0 == 10 { return 2 }
        if o.0 == 172 && (16...31).contains(o.1) { return 3 }
        return 4
    }

    static func loadMachines() -> [MachineRecord] {
        guard let data = try? Data(contentsOf: machinesURL) else { return [] }
        return (try? JSONDecoder().decode([MachineRecord].self, from: data)) ?? []
    }

    @discardableResult
    static func saveMachines(_ list: [MachineRecord]) -> Bool {
        let fm = FileManager.default
        let url = machinesURL
        let dir = url.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(list)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Discovers peers via `tailscale status --json` when Tailscale is installed.
    static func listTailscalePeers() -> [TailscalePeer] {
        let candidates = [
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "/usr/local/bin/tailscale",
            "/opt/homebrew/bin/tailscale",
        ]
        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return []
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["status", "--json"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return []
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return [] }
        return parseTailscaleStatusJSON(data)
    }

    private static func parseTailscaleStatusJSON(_ data: Data) -> [TailscalePeer] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        var peers: [TailscalePeer] = []
        if let selfNode = root["Self"] as? [String: Any],
           let peer = extractTailscalePeer(selfNode, isSelf: true) {
            peers.append(peer)
        }
        if let map = root["Peer"] as? [String: Any] {
            for (_, v) in map {
                if let node = v as? [String: Any],
                   let peer = extractTailscalePeer(node, isSelf: false) {
                    peers.append(peer)
                }
            }
        }
        peers.sort { a, b in
            if a.isSelf != b.isSelf { return a.isSelf }
            if a.online != b.online { return a.online }
            return a.hostName.lowercased() < b.hostName.lowercased()
        }
        return peers
    }

    private static func extractTailscalePeer(_ node: [String: Any], isSelf: Bool) -> TailscalePeer? {
        guard let ips = node["TailscaleIPs"] as? [String], !ips.isEmpty else { return nil }
        let ipv4 = ips.first(where: { $0.contains(".") }) ?? ips[0]
        let hostName = (node["HostName"] as? String) ?? ipv4
        let rawDNS = (node["DNSName"] as? String) ?? ""
        let dnsName = rawDNS.hasSuffix(".") ? String(rawDNS.dropLast()) : rawDNS
        let os = (node["OS"] as? String) ?? ""
        let online = isSelf || ((node["Online"] as? Bool) ?? false)
        return TailscalePeer(
            hostName: hostName,
            dnsName: dnsName,
            ip: ipv4,
            os: os,
            online: online,
            isSelf: isSelf
        )
    }

    private final class ProbeBox: @unchecked Sendable {
        var data: Data?
        var error: Error?
        var statusCode: Int = 0
    }

    static func probeHost(host: String, port: UInt16, clientID: String = "") -> ProbeResult {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ProbeResult(ok: false, rttMs: nil, error: L10n.t("Empty host address", "主机地址为空"), health: nil)
        }
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = trimmed
        comps.port = Int(port)
        comps.path = "/health"
        if !clientID.isEmpty {
            comps.queryItems = [URLQueryItem(name: "client_id", value: clientID)]
        }
        let url: URL?
        if trimmed.contains(":") && !trimmed.hasPrefix("[") {
            let q = clientID.isEmpty ? "" : "?client_id=\(clientID)"
            url = URL(string: "http://[\(trimmed)]:\(port)/health\(q)")
        } else {
            url = comps.url
        }
        guard let url else {
            return ProbeResult(ok: false, rttMs: nil, error: L10n.t("Invalid host address", "无效的主机地址"), health: nil)
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.0
        config.timeoutIntervalForResource = 2.5
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2.0)
        req.httpMethod = "GET"

        let box = ProbeBox()
        let sem = DispatchSemaphore(value: 0)
        let startNs = DispatchTime.now().uptimeNanoseconds

        session.dataTask(with: req) { data, resp, err in
            box.data = data
            box.error = err
            box.statusCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
            sem.signal()
        }.resume()

        let waited = sem.wait(timeout: .now() + 2.6)
        let rttMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0

        guard waited == .success else {
            return ProbeResult(ok: false, rttMs: nil, error: L10n.t("Probe timed out", "探测超时"), health: nil)
        }
        if let err = box.error {
            return ProbeResult(ok: false, rttMs: nil, error: err.localizedDescription, health: nil)
        }
        guard box.statusCode == 200,
              let data = box.data,
              let health = try? JSONDecoder().decode(ProbeHealth.self, from: data),
              health.ok else {
            return ProbeResult(
                ok: false,
                rttMs: rttMs,
                error: L10n.t("Host unavailable (\(box.statusCode))", "主机不可用 (\(box.statusCode))"),
                health: nil
            )
        }
        return ProbeResult(ok: true, rttMs: rttMs, error: nil, health: health)
    }
}
