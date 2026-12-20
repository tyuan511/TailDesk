import CryptoKit
import Darwin
import Foundation

// Minimal shims matching TailDeskApp model types so bench_v2 tests the REAL production
// TailLinkRS + TailLinkCrypto + TailLinkSignaling + TailLinkEngine unmodified!
enum L10n {
    static func t(_ en: String, _ zh: String) -> String { en }
}
struct TailDeskError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
struct DisplayInfo: Codable, Sendable {
    var id: UInt32
    var name: String
    var width: UInt32
    var height: UInt32
    var backingScale: Double
    var refreshRate: Double
    var isPrimary: Bool
}
enum QualityPreset: String, Codable, Sendable {
    case auto, sharp, balanced, lowLatency
    func defaultConfig() -> QualityConfig { QualityConfig() }
}
struct QualityConfig: Codable, Sendable {
    var preset: QualityPreset = .auto
    var minBitrateMbps: Double = 4
    var maxBitrateMbps: Double = 36
    var targetFps: Int = 60
    var scale: Double = 1.0
    var hidpi: Bool = true
    var prefer10bit: Bool = false
    var wifiPacing: Bool = true
}
struct BitrateUpdate: Sendable {
    var targetBitrateMbps: Double
    var targetFps: Int
    var scale: Double
    var bweMbps: Double
    var lossPct: Double
    var rttMs: Double
    var reason: String
}
struct SessionStats: Sendable {
    var role: String
    var state: String
    var rttMs: Double
    var bweMbps: Double
    var txMbps: Double
    var rxMbps: Double
    var lossPct: Double
    var targetBitrateMbps: Double
    var keyframeRequests: UInt64
    var framesSent: UInt64
    var framesReceived: UInt64
    var controlOpen: Bool
    var inputOpen: Bool
    var filesOpen: Bool
}
enum HostEnvironment {
    static func localInfo() -> (hostname: String, arch: String, version: String) { ("bench-v2-host", "arm64", "0.0.0-test") }
}

private let kMachTB: mach_timebase_info_data_t = {
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    return tb
}()
@inline(__always)
func tailDeskUptimeNs() -> UInt64 {
    let t = mach_absolute_time()
    return kMachTB.numer == kMachTB.denom ? t : (t &* UInt64(kMachTB.numer)) / UInt64(kMachTB.denom)
}
@inline(__always)
func nowNs() -> UInt64 {
    var ts = timespec()
    clock_gettime(CLOCK_MONOTONIC_RAW, &ts)
    return UInt64(ts.tv_sec) * 1_000_000_000 + UInt64(ts.tv_nsec)
}

struct TLFeatureToggles: Sendable {
    var rsFEC: Bool = true
    var inflightCap: Bool = true
    var kqueuePacing: Bool = true
    var svcZeroNack: Bool = true
    var owdBwe: Bool = true
    var frameBurstPacing: Bool = true
    var stageTiming: Bool = false

    static func load() -> TLFeatureToggles {
        let env = ProcessInfo.processInfo.environment
        func flag(_ k: String, _ d: Bool) -> Bool {
            guard let v = env[k] else { return d }
            return v == "1" || v.lowercased() == "true"
        }
        return TLFeatureToggles(
            rsFEC: flag("TAILDESK_RS_FEC", true),
            inflightCap: flag("TAILDESK_INFLIGHT_CAP", true),
            kqueuePacing: flag("TAILDESK_KQUEUE_PACING", true),
            svcZeroNack: flag("TAILDESK_SVC_ZERO_NACK", true),
            owdBwe: flag("TAILDESK_OWD_BWE", true),
            frameBurstPacing: flag("TAILDESK_FRAME_BURST", true),
            stageTiming: flag("TAILDESK_STAGE_TIMING", false)
        )
    }
}

struct FrameStageTimestamps: Sendable {
    var displayNs: UInt64 = 0
    var encodeDoneNs: UInt64 = 0
    var txEnterNs: UInt64 = 0
    var rxFirstNs: UInt64 = 0
    var rxLastNs: UInt64 = 0
    var decodeDoneNs: UInt64 = 0
    var presentedNs: UInt64 = 0
    static let wireSize = 24
    func writeWire(to dst: UnsafeMutablePointer<UInt8>) {
        var vals = (displayNs.littleEndian, encodeDoneNs.littleEndian, txEnterNs.littleEndian)
        _ = withUnsafeBytes(of: &vals) { memcpy(dst, $0.baseAddress!, Self.wireSize) }
    }
    static func readWire(from src: UnsafeRawPointer) -> FrameStageTimestamps {
        FrameStageTimestamps(
            displayNs: UInt64(littleEndian: src.loadUnaligned(fromByteOffset: 0, as: UInt64.self)),
            encodeDoneNs: UInt64(littleEndian: src.loadUnaligned(fromByteOffset: 8, as: UInt64.self)),
            txEnterNs: UInt64(littleEndian: src.loadUnaligned(fromByteOffset: 16, as: UInt64.self))
        )
    }
}

// MARK: - Recorded Real Trace Loader

struct TraceFrame {
    let dtMs: Double
    let bytes: Int
    let isKF: Bool
    let isDroppable: Bool
}

func loadTraceCSV(path: String) -> [TraceFrame] {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
    var out: [TraceFrame] = []
    var prevT: Double = 0
    for line in text.split(separator: "\n").dropFirst() {
        let cols = line.split(separator: ",")
        guard cols.count >= 4,
              let t = Double(cols[0]),
              let bytes = Int(cols[1]),
              let kf = Int(cols[2]),
              let drop = Int(cols[3]) else { continue }
        let dt = out.isEmpty ? 16.67 : max(4.0, min(150.0, t - prevT))
        prevT = t
        out.append(TraceFrame(dtMs: dt, bytes: max(1200, bytes), isKF: kf != 0, isDroppable: drop != 0))
    }
    return out
}

// MARK: - Link Emulator (same calibrated model as tl-netem)

struct LinkProfile {
    let rateSchedule: [(UInt64, Double)]
    let oneWayMs: UInt64
    let queueBytes: Int
    let lossPct: Double
    let burstEveryPkts: UInt64
    let burstLen: UInt64
    let stall: (periodMs: UInt64, durMs: UInt64)?
    let competingFlow: (startMs: UInt64, endMs: UInt64, mbps: Double)?
}

func rateAt(_ schedule: [(UInt64, Double)], _ elapsedMs: UInt64) -> Double {
    var r = schedule.first?.1 ?? 1000.0
    for (t, mbps) in schedule where elapsedMs >= t { r = mbps }
    return r
}

final class LinkEmulatorV2: @unchecked Sendable {
    private let lock = NSLock()
    private var stop = false
    private var startGate = false
    private var hostPort: UInt16 = 0
    private var clientPort: UInt16 = 0
    private let sigFD: Int32
    let sigPort: UInt16
    private let relayHostFD: Int32
    private let relayHostPort: UInt16
    private let relayClientFD: Int32
    private let relayClientPort: UInt16
    private let realHostSigPort: UInt16
    private let profile: LinkProfile
    private let seed: UInt64

    private var dropQPkts: UInt64 = 0
    var queueDrops: UInt64 { lock.withLock { dropQPkts } }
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
        _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var l = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(fd, $0, &l) } }
        return (fd, UInt16(bigEndian: a.sin_port))
    }

    init(realHostSigPort: UInt16, profile: LinkProfile, seed: UInt64) {
        self.realHostSigPort = realHostSigPort
        self.profile = profile
        self.seed = seed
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
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(sfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        Darwin.listen(sfd, 8)
        var l = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(sfd, $0, &l) } }
        sigFD = sfd
        sigPort = UInt16(bigEndian: a.sin_port)

        Thread { [weak self] in self?.sigLoop() }.start()
        let ut = Thread { [weak self] in self?.udpLoop() }
        ut.qualityOfService = .userInteractive
        ut.start()
    }

    func activate() { lock.lock(); startGate = true; lock.unlock() }
    func shutdown() {
        lock.lock(); stop = true; lock.unlock()
        usleep(15_000)
        Darwin.close(sigFD); Darwin.close(relayHostFD); Darwin.close(relayClientFD)
    }

    private func readHTTP(_ fd: Int32) -> Data? {
        var buf = Data()
        var tmp = [UInt8](repeating: 0, count: 4096)
        let sep = Data([13, 10, 13, 10])
        var hdrEnd: Int? = nil
        while true {
            let n = Darwin.recv(fd, &tmp, tmp.count, 0)
            if n <= 0 { return nil }
            buf.append(contentsOf: tmp[0..<n])
            if let r = buf.range(of: sep) { hdrEnd = r.upperBound; break }
        }
        guard let end = hdrEnd else { return nil }
        let hdr = String(decoding: buf[0..<end], as: UTF8.self)
        var contentLen = 0
        for line in hdr.split(separator: "\r\n") where line.lowercased().hasPrefix("content-length:") {
            contentLen = Int(line.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) ?? 0
        }
        while buf.count < end + contentLen {
            let n = Darwin.recv(fd, &tmp, tmp.count, 0)
            if n <= 0 { break }
            buf.append(contentsOf: tmp[0..<n])
        }
        return buf.subdata(in: end..<min(buf.count, end + contentLen))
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

            guard let body = readHTTP(cli),
                  var obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { continue }
            if let cp = (obj["client_udp_port"] as? NSNumber)?.uint16Value {
                lock.lock(); clientPort = cp; lock.unlock()
            }
            obj["client_udp_port"] = Int(relayHostPort)
            guard let newBody = try? JSONSerialization.data(withJSONObject: obj) else { continue }

            let up = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard up >= 0 else { continue }
            defer { Darwin.close(up) }
            setsockopt(up, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
            var ua = sockaddr_in()
            ua.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            ua.sin_family = sa_family_t(AF_INET)
            ua.sin_port = realHostSigPort.bigEndian
            ua.sin_addr.s_addr = inet_addr("127.0.0.1")
            guard withUnsafePointer(to: &ua, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(up, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0 else { continue }

            let req = "POST /taillink/connect HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: \(newBody.count)\r\nConnection: close\r\n\r\n"
            _ = req.withCString { Darwin.send(up, $0, strlen($0), 0) }
            _ = newBody.withUnsafeBytes { Darwin.send(up, $0.baseAddress, newBody.count, 0) }

            guard let rbody = readHTTP(up),
                  var robj = (try? JSONSerialization.jsonObject(with: rbody)) as? [String: Any] else { continue }
            if let hp = (robj["host_udp_port"] as? NSNumber)?.uint16Value {
                lock.lock(); hostPort = hp; lock.unlock()
            }
            robj["host_udp_port"] = Int(relayClientPort)
            guard let outBody = try? JSONSerialization.data(withJSONObject: robj) else { continue }
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(outBody.count)\r\nConnection: close\r\n\r\n"
            _ = resp.withCString { Darwin.send(cli, $0, strlen($0), 0) }
            _ = outBody.withUnsafeBytes { Darwin.send(cli, $0.baseAddress, outBody.count, 0) }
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
            withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.sendto(fd, buf.baseAddress, buf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
    }

    private func udpLoop() {
        struct QP { let bytes: [UInt8]; let readyNs: UInt64; let len: Int; let competing: Bool }
        var h2cQ: [QP] = []; var h2cHead = 0; var h2cBytes = 0
        var c2hQ: [QP] = []; var c2hHead = 0
        var rxBuf = [UInt8](repeating: 0, count: 2048)
        var rng: UInt64 = seed ^ 0xD1B54A32D192ED03
        @inline(__always) func randPct() -> Double {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17
            return Double(rng % 10_000) / 100.0
        }
        var pktIdx: UInt64 = 0
        var burstRem: UInt64 = 0
        var reverseLargePackets = 0
        let stressClipboard = ProcessInfo.processInfo.environment["TL_CLIP_STRESS"] == "1"
        var nextTxNs = nowNs()
        var gateStartNs: UInt64 = 0
        var lastTickNs = nowNs()
        var compAcc: Double = 0

        while true {
            lock.lock(); let done = stop; let active = startGate; let hp = hostPort; let cp = clientPort; lock.unlock()
            if done { break }
            let now = nowNs()
            let dtS = min(0.05, Double(now &- lastTickNs) / 1e9)
            lastTickNs = now
            if active && gateStartNs == 0 { gateStartNs = now }
            let elapsedMs = gateStartNs > 0 ? (now &- gateStartNs) / 1_000_000 : 0
            let curMbps = active ? rateAt(profile.rateSchedule, elapsedMs) : 1000.0
            let delayNs = active ? profile.oneWayMs * 1_000_000 : 0

            if active, let cf = profile.competingFlow, elapsedMs >= cf.startMs && elapsedMs < cf.endMs {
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
                if active {
                    pktIdx &+= 1
                    var dropIt = false
                    if burstRem > 0 { burstRem -= 1; dropIt = true }
                    else if profile.burstEveryPkts > 0 && pktIdx % profile.burstEveryPkts == 0 {
                        burstRem = profile.burstLen > 0 ? profile.burstLen - 1 : 0; dropIt = true
                    } else if profile.lossPct > 0 && randPct() < profile.lossPct {
                        dropIt = true
                    }
                    if dropIt { lock.lock(); dropLossPkts &+= 1; lock.unlock(); continue }
                    if h2cBytes + n > profile.queueBytes { lock.lock(); dropQPkts &+= 1; lock.unlock(); continue }
                }
                h2cQ.append(QP(bytes: Array(rxBuf[0..<n]), readyNs: now &+ delayNs, len: n, competing: false))
                h2cBytes += n
            }
            while true {
                let n = Darwin.recv(relayClientFD, &rxBuf, 2048, 0)
                if n <= 0 { break }
                if active && stressClipboard && n > 900 {
                    reverseLargePackets += 1
                    if reverseLargePackets.isMultiple(of: 47) { continue }
                }
                c2hQ.append(QP(bytes: Array(rxBuf[0..<n]), readyNs: now &+ delayNs, len: n, competing: false))
            }
            while c2hHead < c2hQ.count && c2hQ[c2hHead].readyNs <= now {
                sendToPort(relayHostFD, hp, c2hQ[c2hHead].bytes); c2hHead += 1
            }
            if c2hHead > 256 && c2hHead == c2hQ.count { c2hQ.removeAll(keepingCapacity: true); c2hHead = 0 }

            let stalled = active && profile.stall != nil && elapsedMs > 0 && (elapsedMs % profile.stall!.periodMs) < profile.stall!.durMs
            if !stalled {
                while h2cHead < h2cQ.count && h2cQ[h2cHead].readyNs <= now && nextTxNs <= now {
                    let pkt = h2cQ[h2cHead]; h2cHead += 1
                    h2cBytes = max(0, h2cBytes - pkt.len)
                    let serNs = UInt64((Double(pkt.len) * 8.0) / (curMbps * 1_000_000.0) * 1e9)
                    let base = (nextTxNs &+ 5_000_000) < now ? now : nextTxNs
                    nextTxNs = base &+ serNs
                    if !pkt.competing { sendToPort(relayClientFD, cp, pkt.bytes) }
                }
            }
            if h2cHead > 512 && h2cHead == h2cQ.count { h2cQ.removeAll(keepingCapacity: true); h2cHead = 0 }
            usleep(200)
        }
    }
}

// MARK: - Single Run Metrics & Multi-Run Stats (Median + IQR)

struct RunResult {
    let dropPct: Double
    let p50Ms: Double
    let p95Ms: Double
    let p99Ms: Double
    let mbps: Double
    let frameTimes: BenchFrameTimes
    let bandwidth: BenchBandwidth?
    let load: BenchProcessLoad?
    let freezes: Int
    let recoveryIDRs: Int
    let inP95Ms: Double
    let qDrop: UInt64
}

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
    return sorted[idx]
}

func medIQR(_ vals: [Double]) -> (med: Double, iqr: Double) {
    let s = vals.sorted()
    guard !s.isEmpty else { return (0, 0) }
    return (percentile(s, 0.50), percentile(s, 0.75) - percentile(s, 0.25))
}

func runSingle(
    durationMs: UInt64,
    trace: [TraceFrame],
    profile: LinkProfile,
    seed: UInt64,
    withFileBytes: Int = 0,
    fixedFPS: Int? = nil
) -> RunResult {
    let host = TailLinkEngine(identity: DeviceIdentityManager(ephemeral: true), trustStore: TrustedPeerStore(storageKey: nil))
    let client = TailLinkEngine(identity: DeviceIdentityManager(ephemeral: true), trustStore: TrustedPeerStore(storageKey: nil))
    host.setAllowLoopbackAutoPair(true)
    client.setAllowLoopbackAutoPair(true)
    var q = QualityConfig()
    q.wifiPacing = true
    q.minBitrateMbps = 4.0
    q.maxBitrateMbps = 36.0
    let fps = fixedFPS ?? 60
    q.targetFps = fps
    host.setQuality(q)
    client.setQuality(q)

    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("tl_v2_\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    client.setDownloadDir(path: tmpDir.path)

    let lock = NSLock()
    var vLats: [Double] = []; vLats.reserveCapacity(1024)
    var inLats: [Double] = []; inLats.reserveCapacity(1024)
    var rxBytes: UInt64 = 0
    var rxFrames: UInt64 = 0
    var receivedTimes: [UInt64] = []
    var activeStartNs: UInt64 = 0
    var firstKeyMs: Double?
    var firstKeyBytes = 0
    var caughtUpMs: Double?
    var slowStartFrames = 0
    var warmP99: [Double] = []
    var curTargetMbps: Double = 24.0
    var forceNextIDR = false
    var recoveryIDRs = 0
    let stressClipboard = ProcessInfo.processInfo.environment["TL_CLIP_STRESS"] == "1"
    let chunk = String(repeating: "A", count: 32 * 1024)
    var receivedChunks = 0
    if stressClipboard {
        host.onControlJSON = { json in
            guard let msg = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  msg["type"] as? String == "clipboard_chunk" else { return }
            lock.lock(); defer { lock.unlock() }
            precondition(msg["index"] as? Int == receivedChunks && msg["data"] as? String == chunk)
            receivedChunks += 1
        }
    }

    if withFileBytes > 0 {
        client.onFileEventJSON = { _ in }
    }
    let gopSec = Int(ProcessInfo.processInfo.environment["TAILDESK_GOP_SEC"] ?? "5") ?? 5
    // REAL recovery cost modeling: respond to `onKeyframeReq` by emitting an actual IDR next frame!
    host.onKeyframeReq = {
        lock.lock()
        forceNextIDR = true
        lock.unlock()
    }
    host.onBitrateUpdate = { u in
        lock.lock(); curTargetMbps = u.targetBitrateMbps; lock.unlock()
    }
    host.onInputJSON = { j in
        if let r = j.range(of: "\"t\":") {
            let digits = j[r.upperBound...].prefix { $0.isNumber }
            if let t0 = UInt64(digits) {
                let lat = Double(nowNs() &- t0) / 1_000_000.0
                lock.lock(); inLats.append(lat); lock.unlock()
            }
        }
    }
    client.onVideoFrame = { data, isKey, pts in
        let t = nowNs()
        lock.lock()
        // Ignore late arrivals from warmup, including its IDR.
        guard activeStartNs > 0, pts >= activeStartNs else { lock.unlock(); return }
        if isKey && firstKeyMs == nil {
            firstKeyMs = Double(t - activeStartNs) / 1e6
        }
        if firstKeyMs != nil && caughtUpMs == nil && !isKey && t - pts < 25_000_000 {
            caughtUpMs = Double(t - activeStartNs) / 1e6
        }
        if pts - activeStartNs < 1_000_000_000 && t - pts > 100_000_000 { slowStartFrames += 1 }
        if pts - activeStartNs >= 1_000_000_000 {
            warmP99.append(Double(t - pts) / 1e6)
        }
        vLats.append(Double(t &- pts) / 1_000_000.0)
        receivedTimes.append(t)
        rxBytes &+= UInt64(data.count)
        rxFrames &+= 1
        lock.unlock()
    }

    let hostRes = host.startHost(port: 0, pin: "")
    guard case .success(let realPort) = hostRes else { fputs("startHost failed: \(hostRes)\n", stderr); exit(1) }
    let emu = LinkEmulatorV2(realHostSigPort: realPort, profile: profile, seed: seed)
    let clientRes = client.connectClient(host: "127.0.0.1", port: emu.sigPort, pin: "", encrypt: true)
    guard case .success = clientRes else { fputs("connectClient failed: \(clientRes)\n", stderr); exit(1) }
    usleep(120_000)

    // Warmup
    for i in 0..<6 {
        var d = Data(repeating: 0x5A, count: i == 0 ? 150_000 : 25_000)
        d[0] = 0; d[1] = 0; d[2] = 0; d[3] = 1
        host.sendHEVCFrame(data: d, ptsUs: nowNs(), isKeyframe: i == 0, isDroppable: i % 2 == 1)
        usleep(fixedFPS.map { useconds_t(1_000_000 / $0) } ?? 16_000)
    }
    usleep(80_000)
    lock.lock()
    vLats.removeAll(keepingCapacity: true); inLats.removeAll(keepingCapacity: true)
    rxBytes = 0; rxFrames = 0; forceNextIDR = false; recoveryIDRs = 0
    lock.unlock()

    // Both engines and the emulator live in this process. Sample the active
    // workload, not setup, warmup or the final delivery grace period.
    var load = BenchProcessLoad(pid: getpid())
    let startTraffic = client.sessionTraffic
    let loadStart = nowNs()
    var nextSample = loadStart + 250_000_000
    lock.lock(); activeStartNs = loadStart; lock.unlock()
    emu.activate()
    if stressClipboard {
        Thread {
            client.sendControlJSON(#"{"type":"clipboard_begin","id":"stress"}"#)
            for i in 0..<40 {
                client.sendControlJSON(#"{"type":"clipboard_chunk","index":\#(i),"data":"\#(chunk)"}"#)
                usleep(2_000)
            }
            client.sendControlJSON(#"{"type":"clipboard_end","id":"stress"}"#)
        }.start()
    }
    var stopGen = false
    let stopLock = NSLock()
    func isStopped() -> Bool { stopLock.lock(); defer { stopLock.unlock() }; return stopGen }

    Thread {
        while !isStopped() {
            client.sendInputJSON("{\"type\":\"m\",\"t\":\(nowNs())}")
            usleep(20_000)
        }
    }.start()

    if withFileBytes > 0 {
        let fp = tmpDir.appendingPathComponent("bench.bin")
        try? Data(repeating: 0xAB, count: withFileBytes).write(to: fp)
        host.sendFile(path: fp.path)
    }

    // Keep the same ABR bitrate budget when replaying at a higher cadence.
    let traceAvgBytes = max(4000.0, Double(trace.reduce(0) { $0 + $1.bytes }) / Double(max(1, trace.count)))
    let traceBaseMbps = (traceAvgBytes * 8.0 * Double(fps)) / 1_000_000.0
    let idrRefBytes = max(140_000, trace.filter(\.isKF).map(\.bytes).max() ?? 180_000)

    let tStart = nowNs()
    var sentFrames: UInt64 = 0
    var idx = 0
    while (nowNs() &- tStart) < durationMs * 1_000_000 {
        let fs = nowNs()
        if fs >= nextSample {
            load?.sample()
            nextSample = fs + 250_000_000
        }
        let tf = trace[idx % trace.count]
        idx += 1

        lock.lock()
        let needRecIDR = forceNextIDR
        forceNextIDR = false
        let abrMbps = curTargetMbps
        if needRecIDR { recoveryIDRs += 1 }
        lock.unlock()

        let scale = max(0.25, min(2.0, abrMbps / max(4.0, traceBaseMbps)))
        let isKF = needRecIDR || (sentFrames == 0) || (sentFrames % UInt64(max(1, gopSec) * fps) == 0)
        let isDrop = !isKF && tf.isDroppable
        let sz = isKF ? min(320_000, max(80_000, Int(Double(idrRefBytes) * min(1.3, scale)))) : max(2500, min(95_000, Int(Double(tf.bytes) * scale)))

        if sentFrames == 0 { firstKeyBytes = sz }
        var data = Data(repeating: 0x5A, count: sz)
        data[0] = 0; data[1] = 0; data[2] = 0; data[3] = 1
        host.sendHEVCFrame(data: data, ptsUs: nowNs(), isKeyframe: isKF, isDroppable: isDrop)
        sentFrames += 1

        // Fixed-rate tests use absolute deadlines so timer jitter doesn't
        // accumulate. Omit --fps to replay the original frame intervals.
        let deadline = fixedFPS.map { tStart + sentFrames * 1_000_000_000 / UInt64($0) }
            ?? (fs + UInt64(tf.dtMs * 1_000_000.0))
        let now = nowNs()
        if deadline > now { usleep(useconds_t((deadline - now) / 1000)) }
    }

    load?.sample()
    let bandwidth = BenchBandwidth(start: startTraffic, end: client.sessionTraffic,
                                   seconds: Double(nowNs() - loadStart) / 1e9)
    stopLock.lock(); stopGen = true; stopLock.unlock()
    usleep(350_000)

    lock.lock()
    let vl = vLats.sorted()
    let il = inLats.sorted()
    let rb = rxBytes
    let rf = rxFrames
    let frameTimes = BenchFrameTimes(timestampsNs: receivedTimes)
    let idrs = recoveryIDRs
    if withFileBytes > 0 {
        let fm = FileManager.default
        var rxDiskBytes: UInt64 = 0
        if let items = try? fm.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: [.fileSizeKey]) {
            for u in items where u.lastPathComponent != "bench.bin" {
                if let sz = (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                    rxDiskBytes &+= UInt64(max(0, sz))
                }
            }
        }
        let fMbps = (Double(rxDiskBytes) * 8.0) / (Double(durationMs) / 1000.0 * 1_000_000.0)
        print(String(format: "  [file_rx] %llu / %d bytes (%.2f Mbps)", rxDiskBytes, withFileBytes, fMbps))
    }
    if stressClipboard {
        let key = firstKeyMs.map { String(format: "%.1f", $0) } ?? "missing"
        let postStartup = percentile(warmP99.sorted(), 0.99)
        let caught = caughtUpMs.map { String(format: "%.1f", $0) } ?? "missing"
        // Latency percentiles omit undelivered frames. Count both lost and
        // late frames so discarding a slow frame cannot improve this metric.
        let missed50 = max(0, Int(sentFrames) - vl.prefix { $0 <= 50 }.count)
        print("missed 50ms deadline=\(missed50)/\(sentFrames)")
        print("first IDR bytes=\(firstKeyBytes); first delta under 25ms at=\(caught) ms; startup frames over 100ms=\(slowStartFrames)")
        print("first complete IDR=\(key) ms; video p99 after first second=\(postStartup) ms")
        print("clipboard \(receivedChunks)/40, input n=\(il.count), p99=\(percentile(il, 0.99)) ms, max=\(il.last ?? 0) ms")
    }
    lock.unlock()

    let qd = emu.queueDrops
    if stressClipboard { print("queue drops=\(qd)") }
    client.disconnect(); host.stopHost(); emu.shutdown()

    if let fixedFPS {
        let seconds = Double(durationMs) / 1000
        print(String(format: "Target %d FPS | generated %llu (%.2f FPS), delivered %llu (%.2f FPS, including drain)",
                     fixedFPS, sentFrames, Double(sentFrames) / seconds, rf, Double(rf) / seconds))
    }
    let dropPct = sentFrames > 0 ? max(0.0, Double(Int64(sentFrames) - Int64(rf)) / Double(sentFrames) * 100.0) : 0
    let mbps = (Double(rb) * 8.0) / (Double(durationMs) / 1000.0 * 1_000_000.0)
    return RunResult(
        dropPct: dropPct,
        p50Ms: percentile(vl, 0.50),
        p95Ms: percentile(vl, 0.95),
        p99Ms: percentile(vl, 0.99),
        mbps: mbps,
        frameTimes: frameTimes,
        bandwidth: bandwidth,
        load: load,
        freezes: frameTimes.gapsMs.count { $0 > 100 },
        recoveryIDRs: idrs,
        inP95Ms: percentile(il, 0.95),
        qDrop: qd
    )
}

@main
struct BenchV2Main {
    static func main() {
        let args = CommandLine.arguments
        var runs = 5
        var fixedFPS: Int?
        var filter: String? = nil
        var tracePath = "benchmarks/realworld_v2/traces/code.csv"
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--fps":
                guard i + 1 < args.count, let n = Int(args[i + 1]), (30...120).contains(n) else {
                    print("Expected --fps 30...120")
                    exit(2)
                }
                fixedFPS = n
                i += 1
            case "--runs": if i + 1 < args.count, let n = Int(args[i + 1]) { runs = max(1, n); i += 1 }
            case "--scenario": if i + 1 < args.count { filter = args[i + 1]; i += 1 }
            case "--trace": if i + 1 < args.count { tracePath = args[i + 1]; i += 1 }
            default: break
            }
            i += 1
        }

        var trace = loadTraceCSV(path: tracePath)
        if trace.isEmpty {
            // Fallback synthetic SVC trace if CSV not yet recorded
            trace = (0..<120).map { j in TraceFrame(dtMs: 16.67, bytes: j == 0 ? 180_000 : 32_000, isKF: j == 0, isDroppable: j % 2 == 1) }
        }
        let dropFrac = Double(trace.filter(\.isDroppable).count) / Double(trace.count) * 100.0
        print(String(format: "=== TailLink Benchmark v2 (real trace=%@ [%d frames, %.0f%% droppable], runs=%d, real IDR recovery) ===",
                     tracePath, trace.count, dropFrac, runs))

        let scenarios: [(String, UInt64, Int, LinkProfile)] = [
            ("0_clean", 5000, 0, LinkProfile(
                rateSchedule: [(0, 100.0)], oneWayMs: 1, queueBytes: 512 * 1024,
                lossPct: 0, burstEveryPkts: 0, burstLen: 0, stall: nil, competingFlow: nil
            )),
            ("1_bufferbloat", 7000, 0, LinkProfile(
                rateSchedule: [(0, 40.0), (2500, 12.0), (5000, 35.0)],
                oneWayMs: 2, queueBytes: 1_500_000, lossPct: 0.0, burstEveryPkts: 0, burstLen: 0, stall: nil, competingFlow: nil
            )),
            ("2_competing", 7000, 0, LinkProfile(
                rateSchedule: [(0, 30.0)],
                oneWayMs: 2, queueBytes: 256 * 1024, lossPct: 0.0, burstEveryPkts: 0, burstLen: 0, stall: nil,
                competingFlow: (startMs: 1500, endMs: 6000, mbps: 15.0)
            )),
            ("3_wan60", 6000, 0, LinkProfile(
                rateSchedule: [(0, 30.0)],
                oneWayMs: 30, queueBytes: 512 * 1024, lossPct: 1.5, burstEveryPkts: 0, burstLen: 0, stall: nil, competingFlow: nil
            )),
            ("4_wan120", 6000, 0, LinkProfile(
                rateSchedule: [(0, 30.0)],
                oneWayMs: 60, queueBytes: 768 * 1024, lossPct: 1.5, burstEveryPkts: 0, burstLen: 0, stall: nil, competingFlow: nil
            )),
            ("5_file_video", 6000, 4 * 1024 * 1024, LinkProfile(
                rateSchedule: [(0, 28.0)],
                oneWayMs: 3, queueBytes: 384 * 1024, lossPct: 0.2, burstEveryPkts: 0, burstLen: 0, stall: nil, competingFlow: nil
            )),
            ("6_wifi_soak", 8000, 0, LinkProfile(
                rateSchedule: [(0, 32.0), (2500, 16.0), (5000, 30.0)],
                oneWayMs: 2, queueBytes: 220 * 1024, lossPct: 0.8, burstEveryPkts: 250, burstLen: 3,
                stall: (periodMs: 100, durMs: 28), competingFlow: nil
            )),
            // Same bottleneck and random loss as 7_pause, without the forced
            // initial blackout. 9_shallow isolates a low-RTT, narrow path.
            ("9_shallow", 5000, 0, LinkProfile(
                rateSchedule: [(0, 35.0)], oneWayMs: 1, queueBytes: 160 * 1024,
                lossPct: 0, burstEveryPkts: 0, burstLen: 0, stall: nil, competingFlow: nil
            )),
            ("8_normal35", 5000, 0, LinkProfile(
                rateSchedule: [(0, 35.0)], oneWayMs: 3, queueBytes: 256 * 1024,
                lossPct: 0.3, burstEveryPkts: 0, burstLen: 0, stall: nil, competingFlow: nil
            )),
            ("7_pause", 5000, 0, LinkProfile(
                rateSchedule: [(0, 35.0)], oneWayMs: 3, queueBytes: 256 * 1024,
                lossPct: 0.3, burstEveryPkts: 0, burstLen: 0,
                stall: (periodMs: 1500, durMs: 100), competingFlow: nil
            )),
        ]

        for (name, dur, fbytes, prof) in scenarios {
            if let f = filter, !name.contains(f) { continue }
            var results: [RunResult] = []
            for r in 0..<runs {
                results.append(runSingle(durationMs: dur, trace: trace, profile: prof, seed: UInt64(r + 1) &* 0x9E3779B97F4A7C15, withFileBytes: fbytes, fixedFPS: fixedFPS))
            }
            let drop = medIQR(results.map(\.dropPct))
            let p50 = medIQR(results.map(\.p50Ms))
            let p95 = medIQR(results.map(\.p95Ms))
            let p99 = medIQR(results.map(\.p99Ms))
            let mbps = medIQR(results.map(\.mbps))
            let frz = medIQR(results.map { Double($0.freezes) })
            let idr = medIQR(results.map { Double($0.recoveryIDRs) })
            let inp = medIQR(results.map(\.inP95Ms))
            print(String(
                format: "%-14@ | drop=%4.1f±%3.1f%% | p50=%5.1f±%4.1f p95=%5.1f p99=%5.1f±%5.1fms | video=%4.1f Mbps | frz=%.0f idr=%.0f | in95=%4.1fms",
                name as NSString, drop.med, drop.iqr, p50.med, p50.iqr, p95.med, p99.med, p99.iqr, mbps.med, frz.med, idr.med, inp.med
            ))
            func median(_ key: (RunResult) -> Double?) -> String {
                let samples = results.compactMap(key)
                guard !samples.isEmpty else { return "n/a" }
                return String(format: "%.2f", medIQR(samples).med)
            }
            print("  RX frames: 1% low=\(median { $0.frameTimes.onePercentLowFPS }) FPS"
                  + " | frame time P99=\(median { $0.frameTimes.p99Ms }) ms"
                  + " | UDP=\(median { $0.bandwidth?.totalMbps }) Mbps"
                  + " (RX=\(median { $0.bandwidth?.rxMbps }), TX=\(median { $0.bandwidth?.txMbps }))")
            print("  Process: CPU=\(median { $0.load?.cpuPercent })%"
                  + " | RSS avg/peak=\(median { $0.load?.rssMiB })/\(median { $0.load?.peakRSSMiB }) MiB")
            fflush(stdout)
        }
    }
}
