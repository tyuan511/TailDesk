import Darwin
import Foundation

// Standalone reusable UDP + HTTP signaling link emulator (`tl-netem`) for single-Mac TailDesk testing.
// Usage:
//   tl-netem --listen <port> --target <host:port> --profile <direct|wifi|bufferbloat|competing|wan60|wan120> [--stats-file <path>]

@inline(__always)
func nowNs() -> UInt64 {
    var ts = timespec()
    clock_gettime(CLOCK_MONOTONIC_RAW, &ts)
    return UInt64(ts.tv_sec) * 1_000_000_000 + UInt64(ts.tv_nsec)
}

struct LinkProfile {
    let name: String
    let rateSchedule: [(UInt64, Double)] // (elapsedMs, Mbps)
    let oneWayMs: UInt64
    let queueBytes: Int
    let lossPct: Double
    let burstEveryPkts: UInt64
    let burstLen: UInt64
    let stall: (periodMs: UInt64, durMs: UInt64)?
    let competingFlow: (startMs: UInt64, endMs: UInt64, mbps: Double)?

    static func named(_ name: String) -> LinkProfile? {
        switch name.lowercased() {
        case "direct":
            return LinkProfile(
                name: "direct",
                rateSchedule: [(0, 1000.0)],
                oneWayMs: 0,
                queueBytes: 8 * 1024 * 1024,
                lossPct: 0.0,
                burstEveryPkts: 0,
                burstLen: 0,
                stall: nil,
                competingFlow: nil
            )
        case "wifi", "home_wifi":
            // Calibrated to user's real AX6000 5GHz 80MHz ch44 baseline:
            // 35 Mbps clean throughput, ~4ms RTT (2ms one-way), ~98ms periodic Wi-Fi RX stall (~18ms)
            return LinkProfile(
                name: "wifi",
                rateSchedule: [(0, 36.0)],
                oneWayMs: 2,
                queueBytes: 256 * 1024,
                lossPct: 0.0,
                burstEveryPkts: 0,
                burstLen: 0,
                stall: (periodMs: 98, durMs: 18),
                competingFlow: nil
            )
        case "wifi_soak":
            // Harsh AX6000 soak with rate dips + burst loss + periodic beacon stalls
            return LinkProfile(
                name: "wifi_soak",
                rateSchedule: [(0, 32.0), (4000, 16.0), (7000, 30.0), (10000, 18.0), (14000, 32.0)],
                oneWayMs: 2,
                queueBytes: 220 * 1024,
                lossPct: 0.8,
                burstEveryPkts: 250,
                burstLen: 3,
                stall: (periodMs: 100, durMs: 28),
                competingFlow: nil
            )
        case "bufferbloat":
            return LinkProfile(
                name: "bufferbloat",
                rateSchedule: [(0, 40.0), (3000, 12.0), (6000, 35.0)],
                oneWayMs: 2,
                queueBytes: 1_500_000,
                lossPct: 0.0,
                burstEveryPkts: 0,
                burstLen: 0,
                stall: nil,
                competingFlow: nil
            )
        case "competing":
            return LinkProfile(
                name: "competing",
                rateSchedule: [(0, 30.0)],
                oneWayMs: 2,
                queueBytes: 256 * 1024,
                lossPct: 0.0,
                burstEveryPkts: 0,
                burstLen: 0,
                stall: nil,
                competingFlow: (startMs: 2000, endMs: 100000, mbps: 15.0)
            )
        case "wan60":
            return LinkProfile(
                name: "wan60",
                rateSchedule: [(0, 30.0)],
                oneWayMs: 30,
                queueBytes: 512 * 1024,
                lossPct: 1.5,
                burstEveryPkts: 0,
                burstLen: 0,
                stall: nil,
                competingFlow: nil
            )
        case "wan120":
            return LinkProfile(
                name: "wan120",
                rateSchedule: [(0, 30.0)],
                oneWayMs: 60,
                queueBytes: 768 * 1024,
                lossPct: 1.5,
                burstEveryPkts: 0,
                burstLen: 0,
                stall: nil,
                competingFlow: nil
            )
        default:
            return nil
        }
    }
}

func rateAt(_ schedule: [(UInt64, Double)], _ elapsedMs: UInt64) -> Double {
    var r = schedule.first?.1 ?? 1000.0
    for (t, mbps) in schedule where elapsedMs >= t { r = mbps }
    return r
}

final class NetemProxy: @unchecked Sendable {
    private let lock = NSLock()
    private var stop = false
    private var hostPort: UInt16 = 0
    private var clientPort: UInt16 = 0
    private let sigFD: Int32
    let listenPort: UInt16
    private let relayHostFD: Int32
    private let relayHostPort: UInt16
    private let relayClientFD: Int32
    private let relayClientPort: UInt16
    private let targetHost: String
    private let targetPort: UInt16
    private let profile: LinkProfile
    private let statsPath: String?

    var fwdPkts: UInt64 = 0
    var dropQPkts: UInt64 = 0
    var dropLossPkts: UInt64 = 0

    private static func makeUDPSock() -> (Int32, UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
        var sz: Int32 = 8 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &sz, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sz, socklen_t(MemoryLayout<Int32>.size))
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var l = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &l)
            }
        }
        return (fd, UInt16(bigEndian: a.sin_port))
    }

    init(listenPort: UInt16, targetHost: String, targetPort: UInt16, profile: LinkProfile, statsPath: String?) {
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.profile = profile
        self.statsPath = statsPath
        (relayHostFD, relayHostPort) = Self.makeUDPSock()
        (relayClientFD, relayClientPort) = Self.makeUDPSock()

        let sfd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        var reuse: Int32 = 1
        setsockopt(sfd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var noSig: Int32 = 1
        setsockopt(sfd, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(sfd, F_SETFL, fcntl(sfd, F_GETFL, 0) | O_NONBLOCK)
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = listenPort.bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let br = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(sfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if br != 0 {
            fputs("tl-netem: failed to bind TCP port \(listenPort): errno=\(errno)\n", stderr)
            exit(1)
        }
        Darwin.listen(sfd, 16)
        var l = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(sfd, $0, &l)
            }
        }
        self.sigFD = sfd
        self.listenPort = UInt16(bigEndian: a.sin_port)
    }

    func run() {
        let udpThread = Thread { [weak self] in self?.udpLoop() }
        udpThread.qualityOfService = .userInteractive
        udpThread.start()
        sigLoop()
    }

    func writeStats() {
        guard let path = statsPath else { return }
        lock.lock()
        let fwd = fwdPkts
        let qd = dropQPkts
        let ld = dropLossPkts
        lock.unlock()
        let json = "{\"profile\":\"\(profile.name)\",\"fwd_pkts\":\(fwd),\"q_drop\":\(qd),\"loss_drop\":\(ld)}\n"
        try? json.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func readHTTP(_ fd: Int32) -> (String, String, Data)? {
        var buf = Data()
        var tmp = [UInt8](repeating: 0, count: 4096)
        let sep = Data([13, 10, 13, 10])
        var hdrEnd: Int? = nil
        while true {
            let n = Darwin.recv(fd, &tmp, tmp.count, 0)
            if n <= 0 { return nil }
            buf.append(contentsOf: tmp[0..<n])
            if let r = buf.range(of: sep) { hdrEnd = r.upperBound; break }
            if buf.count > 256 * 1024 { return nil }
        }
        guard let end = hdrEnd else { return nil }
        let hdr = String(decoding: buf[0..<end], as: UTF8.self)
        let firstLine = hdr.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
        var contentLen = 0
        for line in hdr.split(separator: "\r\n") {
            if line.lowercased().hasPrefix("content-length:") {
                contentLen = Int(line.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        while buf.count < end + contentLen {
            let n = Darwin.recv(fd, &tmp, tmp.count, 0)
            if n <= 0 { break }
            buf.append(contentsOf: tmp[0..<n])
        }
        return (firstLine, hdr, buf.subdata(in: end..<min(buf.count, end + contentLen)))
    }

    private func sigLoop() {
        while true {
            lock.lock(); let done = stop; lock.unlock()
            if done { break }
            let cli = Darwin.accept(sigFD, nil, nil)
            if cli < 0 { usleep(2000); continue }
            var noSig: Int32 = 1
            setsockopt(cli, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(cli, F_SETFL, fcntl(cli, F_GETFL, 0) & ~O_NONBLOCK)
            defer { Darwin.close(cli) }

            guard let (firstLine, _, body) = readHTTP(cli) else { continue }
            let parts = firstLine.split(separator: " ")
            guard parts.count >= 2 else { continue }
            let method = String(parts[0])
            let path = String(parts[1])

            // Rewrite client_udp_port when present in JSON body (works for /taillink/connect & pairing)
            var forwardBody = body
            if !body.isEmpty,
               var obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
               let cp = (obj["client_udp_port"] as? NSNumber)?.uint16Value {
                lock.lock(); clientPort = cp; lock.unlock()
                obj["client_udp_port"] = Int(relayHostPort)
                if let rewritten = try? JSONSerialization.data(withJSONObject: obj) {
                    forwardBody = rewritten
                }
            }

            let up = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard up >= 0 else { continue }
            defer { Darwin.close(up) }
            setsockopt(up, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
            var ua = sockaddr_in()
            ua.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            ua.sin_family = sa_family_t(AF_INET)
            ua.sin_port = targetPort.bigEndian
            ua.sin_addr.s_addr = inet_addr(targetHost)
            let cr = withUnsafePointer(to: &ua) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(up, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard cr == 0 else { continue }

            let req = "\(method) \(path) HTTP/1.1\r\nHost: \(targetHost):\(targetPort)\r\nContent-Type: application/json\r\nContent-Length: \(forwardBody.count)\r\nConnection: close\r\n\r\n"
            _ = req.withCString { Darwin.send(up, $0, strlen($0), 0) }
            if !forwardBody.isEmpty {
                _ = forwardBody.withUnsafeBytes { Darwin.send(up, $0.baseAddress, forwardBody.count, 0) }
            }

            guard let (respFirst, _, rbody) = readHTTP(up) else { continue }
            var outBody = rbody
            if !rbody.isEmpty,
               var robj = (try? JSONSerialization.jsonObject(with: rbody)) as? [String: Any],
               let hp = (robj["host_udp_port"] as? NSNumber)?.uint16Value, hp > 0 {
                lock.lock(); hostPort = hp; lock.unlock()
                robj["host_udp_port"] = Int(relayClientPort)
                if let rewritten = try? JSONSerialization.data(withJSONObject: robj) {
                    outBody = rewritten
                }
            }
            let statusLine = respFirst.isEmpty ? "HTTP/1.1 200 OK" : respFirst
            let resp = "\(statusLine)\r\nContent-Type: application/json\r\nContent-Length: \(outBody.count)\r\nConnection: close\r\n\r\n"
            _ = resp.withCString { Darwin.send(cli, $0, strlen($0), 0) }
            if !outBody.isEmpty {
                _ = outBody.withUnsafeBytes { Darwin.send(cli, $0.baseAddress, outBody.count, 0) }
            }
        }
    }

    private func sendToPort(_ fd: Int32, _ port: UInt16, _ data: [UInt8]) {
        guard port > 0 else { return }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = data.withUnsafeBytes { buf in
            withUnsafePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(fd, buf.baseAddress, buf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private func udpLoop() {
        struct QP { let bytes: [UInt8]; let readyNs: UInt64; let len: Int; let competing: Bool }
        var h2cQ: [QP] = []; var h2cHead = 0; var h2cBytes = 0
        var c2hQ: [QP] = []; var c2hHead = 0
        var rxBuf = [UInt8](repeating: 0, count: 2048)
        var rng: UInt64 = 0xD1B54A32D192ED03
        @inline(__always) func randPct() -> Double {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17
            return Double(rng % 10_000) / 100.0
        }
        var pktIdx: UInt64 = 0
        var burstRem: UInt64 = 0
        var nextTxNs = nowNs()
        var startNs: UInt64 = 0
        var lastTickNs = nowNs()
        var lastStatsNs = nowNs()
        var compAcc: Double = 0

        while true {
            lock.lock()
            let done = stop; let hp = hostPort; let cp = clientPort
            lock.unlock()
            if done { break }

            let now = nowNs()
            let dtS = min(0.05, Double(now &- lastTickNs) / 1e9)
            lastTickNs = now
            if hp > 0 && cp > 0 && startNs == 0 { startNs = now }
            let elapsedMs = startNs > 0 ? (now &- startNs) / 1_000_000 : 0
            let curMbps = rateAt(profile.rateSchedule, elapsedMs)
            let delayNs = profile.oneWayMs * 1_000_000

            if startNs > 0, let cf = profile.competingFlow, elapsedMs >= cf.startMs && elapsedMs < cf.endMs {
                compAcc += (cf.mbps * 1_000_000.0 / 8.0) * dtS
                while compAcc >= 1200.0 {
                    compAcc -= 1200.0
                    if h2cBytes + 1200 <= profile.queueBytes {
                        h2cQ.append(QP(bytes: [], readyNs: now &+ delayNs, len: 1200, competing: true))
                        h2cBytes += 1200
                    }
                }
            }

            while true {
                let n = Darwin.recv(relayHostFD, &rxBuf, 2048, 0)
                if n <= 0 { break }
                pktIdx &+= 1
                var dropIt = false
                if burstRem > 0 {
                    burstRem -= 1; dropIt = true
                } else if profile.burstEveryPkts > 0 && pktIdx % profile.burstEveryPkts == 0 {
                    burstRem = profile.burstLen > 0 ? profile.burstLen - 1 : 0; dropIt = true
                } else if profile.lossPct > 0 && randPct() < profile.lossPct {
                    dropIt = true
                }
                if dropIt { lock.lock(); dropLossPkts &+= 1; lock.unlock(); continue }
                if h2cBytes + n > profile.queueBytes { lock.lock(); dropQPkts &+= 1; lock.unlock(); continue }
                h2cQ.append(QP(bytes: Array(rxBuf[0..<n]), readyNs: now &+ delayNs, len: n, competing: false))
                h2cBytes += n
            }

            while true {
                let n = Darwin.recv(relayClientFD, &rxBuf, 2048, 0)
                if n <= 0 { break }
                c2hQ.append(QP(bytes: Array(rxBuf[0..<n]), readyNs: now &+ delayNs, len: n, competing: false))
            }

            while c2hHead < c2hQ.count && c2hQ[c2hHead].readyNs <= now {
                sendToPort(relayHostFD, hp, c2hQ[c2hHead].bytes)
                c2hHead += 1
            }
            if c2hHead > 256 && c2hHead == c2hQ.count { c2hQ.removeAll(keepingCapacity: true); c2hHead = 0 }

            let stalled: Bool
            if startNs > 0, let st = profile.stall {
                stalled = elapsedMs > 0 && (elapsedMs % st.periodMs) < st.durMs
            } else {
                stalled = false
            }

            if !stalled {
                while h2cHead < h2cQ.count && h2cQ[h2cHead].readyNs <= now && nextTxNs <= now {
                    let pkt = h2cQ[h2cHead]
                    h2cHead += 1
                    h2cBytes = max(0, h2cBytes - pkt.len)
                    let serNs = UInt64((Double(pkt.len) * 8.0) / (curMbps * 1_000_000.0) * 1e9)
                    let base = (nextTxNs &+ 5_000_000) < now ? now : nextTxNs
                    nextTxNs = base &+ serNs
                    if !pkt.competing {
                        sendToPort(relayClientFD, cp, pkt.bytes)
                        lock.lock(); fwdPkts &+= 1; lock.unlock()
                    }
                }
            }
            if h2cHead > 512 && h2cHead == h2cQ.count { h2cQ.removeAll(keepingCapacity: true); h2cHead = 0 }

            if now &- lastStatsNs >= 1_000_000_000 {
                lastStatsNs = now
                writeStats()
            }
            usleep(200)
        }
    }
}

@main
struct TLNetemCLI {
    static func main() {
        let args = CommandLine.arguments
        var listenPort: UInt16 = 7800
        var targetHost = "127.0.0.1"
        var targetPort: UInt16 = 7799
        var profileName = "wifi"
        var statsPath: String? = nil

        var i = 1
        while i < args.count {
            switch args[i] {
            case "--listen":
                if i + 1 < args.count, let p = UInt16(args[i + 1]) { listenPort = p; i += 1 }
            case "--target":
                if i + 1 < args.count {
                    let parts = args[i + 1].split(separator: ":")
                    if parts.count == 2, let p = UInt16(parts[1]) {
                        targetHost = String(parts[0]); targetPort = p
                    } else if let p = UInt16(args[i + 1]) {
                        targetPort = p
                    }
                    i += 1
                }
            case "--profile":
                if i + 1 < args.count { profileName = args[i + 1]; i += 1 }
            case "--stats-file":
                if i + 1 < args.count { statsPath = args[i + 1]; i += 1 }
            default:
                break
            }
            i += 1
        }

        guard let profile = LinkProfile.named(profileName) else {
            fputs("Unknown profile '\(profileName)'. Valid: direct, wifi, wifi_soak, bufferbloat, competing, wan60, wan120\n", stderr)
            exit(1)
        }

        let proxy = NetemProxy(listenPort: listenPort, targetHost: targetHost, targetPort: targetPort, profile: profile, statsPath: statsPath)
        print("tl-netem listening on 127.0.0.1:\(proxy.listenPort) -> \(targetHost):\(targetPort) [profile=\(profile.name)]")
        fflush(stdout)
        proxy.run()
    }
}
