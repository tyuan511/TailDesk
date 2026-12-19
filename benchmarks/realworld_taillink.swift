import CryptoKit
import Darwin
import Foundation

// Minimal shims matching TailDeskApp model types so we test the REAL production
// TailLinkCrypto.swift + TailLinkSignaling.swift + TailLinkEngine.swift unmodified!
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
enum TailDeskBridge {
    static func localInfo() -> (hostname: String, arch: String) { ("bench-host", "arm64") }
}

@inline(__always)
func nowNs() -> UInt64 {
    var ts = timespec()
    clock_gettime(CLOCK_MONOTONIC_RAW, &ts)
    return UInt64(ts.tv_sec) * 1_000_000_000 + UInt64(ts.tv_nsec)
}

func wallNowNs() -> UInt64 {
    UInt64(Date().timeIntervalSince1970 * 1_000_000_000.0)
}

func pct(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    return sorted[max(0, min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded())))]
}

struct LinkProfile {
    var rateSchedule: [(UInt64, Double)] // (atMs, mbps)
    var queueBytes: Int
    var oneWayMs: UInt64
    var lossPct: Double
    var burstEveryPkts: UInt64
    var burstLen: UInt64
    var stall: (periodMs: UInt64, durMs: UInt64)?
    var competingFlow: (startMs: UInt64, endMs: UInt64, mbps: Double)?
}

func rateAt(_ schedule: [(UInt64, Double)], _ elapsedMs: UInt64) -> Double {
    var r = schedule.first?.1 ?? 1000.0
    for (t, mbps) in schedule where elapsedMs >= t { r = mbps }
    return r
}

final class LinkEmulator: @unchecked Sendable {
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

    var fwdPkts: UInt64 = 0
    var dropQPkts: UInt64 = 0
    var dropLossPkts: UInt64 = 0
    private var sigThread: Thread?
    private var udpThread: Thread?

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

    init(realHostSigPort: UInt16, profile: LinkProfile) {
        self.realHostSigPort = realHostSigPort
        self.profile = profile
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

        let st = Thread { [weak self] in self?.sigLoop() }
        st.start(); sigThread = st
        let ut = Thread { [weak self] in self?.udpLoop() }
        ut.qualityOfService = .userInteractive
        ut.start(); udpThread = ut
    }

    func activate() { lock.lock(); startGate = true; lock.unlock() }

    func shutdown() {
        lock.lock(); stop = true; lock.unlock()
        usleep(15_000)
        Darwin.close(sigFD)
        Darwin.close(relayHostFD)
        Darwin.close(relayClientFD)
    }

    private func readHTTP(_ fd: Int32) -> (String, Data)? {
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
        for line in hdr.split(separator: "\r\n") {
            if line.lowercased().hasPrefix("content-length:") {
                contentLen = Int(line.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        while buf.count < end + contentLen {
            let n = Darwin.recv(fd, &tmp, tmp.count, 0)
            if n <= 0 { break }
            buf.append(contentsOf: tmp[0..<n])
        }
        return (hdr, buf.subdata(in: end..<min(buf.count, end + contentLen)))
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

            guard let (hdr, body) = readHTTP(cli),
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
            let cr = withUnsafePointer(to: &ua) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(up, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            guard cr == 0 else { continue }

            let req = "POST /taillink/connect HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: \(newBody.count)\r\nConnection: close\r\n\r\n"
            _ = req.withCString { Darwin.send(up, $0, strlen($0), 0) }
            _ = newBody.withUnsafeBytes { Darwin.send(up, $0.baseAddress, newBody.count, 0) }

            guard let (_, rbody) = readHTTP(up),
                  var robj = (try? JSONSerialization.jsonObject(with: rbody)) as? [String: Any] else { continue }
            if let hp = (robj["host_udp_port"] as? NSNumber)?.uint16Value {
                lock.lock(); hostPort = hp; lock.unlock()
            }
            robj["host_udp_port"] = Int(relayClientPort)
            guard let outBody = try? JSONSerialization.data(withJSONObject: robj) else { continue }
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(outBody.count)\r\nConnection: close\r\n\r\n"
            _ = resp.withCString { Darwin.send(cli, $0, strlen($0), 0) }
            _ = outBody.withUnsafeBytes { Darwin.send(cli, $0.baseAddress, outBody.count, 0) }
            _ = hdr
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
        var gateStartNs: UInt64 = 0
        var lastTickNs = nowNs()
        var compAcc: Double = 0

        while true {
            lock.lock()
            let done = stop; let active = startGate; let hp = hostPort; let cp = clientPort
            lock.unlock()
            if done { break }

            let now = nowNs()
            let dtS = min(0.05, Double(now &- lastTickNs) / 1e9)
            lastTickNs = now
            if active && gateStartNs == 0 { gateStartNs = now }
            let elapsedMs = gateStartNs > 0 ? (now &- gateStartNs) / 1_000_000 : 0
            let curMbps = active ? rateAt(profile.rateSchedule, elapsedMs) : 1000.0
            let delayNs = active ? profile.oneWayMs * 1_000_000 : 0

            // Competing bulk UDP flow sharing the exact same bottleneck queue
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

            // Host -> Client ingest
            while true {
                let n = Darwin.recv(relayHostFD, &rxBuf, 2048, 0)
                if n <= 0 { break }
                if active {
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
                }
                h2cQ.append(QP(bytes: Array(rxBuf[0..<n]), readyNs: now &+ delayNs, len: n, competing: false))
                h2cBytes += n
            }

            // Client -> Host ingest (symmetric propagation delay)
            while true {
                let n = Darwin.recv(relayClientFD, &rxBuf, 2048, 0)
                if n <= 0 { break }
                c2hQ.append(QP(bytes: Array(rxBuf[0..<n]), readyNs: now &+ delayNs, len: n, competing: false))
            }

            // Client -> Host emit
            while c2hHead < c2hQ.count && c2hQ[c2hHead].readyNs <= now {
                sendToPort(relayHostFD, hp, c2hQ[c2hHead].bytes)
                c2hHead += 1
            }
            if c2hHead > 256 && c2hHead == c2hQ.count { c2hQ.removeAll(keepingCapacity: true); c2hHead = 0 }

            // Periodic Wi-Fi stall check
            let stalled: Bool
            if active, let st = profile.stall {
                stalled = elapsedMs > 0 && (elapsedMs % st.periodMs) < st.durMs
            } else {
                stalled = false
            }

            // Host -> Client emit paced by bottleneck link rate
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

            usleep(250)
        }
    }
}

func runScenario(
    name: String,
    durationMs: UInt64,
    fps: UInt64,
    useABR: Bool,
    withFileBytes: Int,
    withAudio: Bool,
    withInputHz: UInt64,
    encrypt: Bool,
    profile: LinkProfile
) {
    let host = TailLinkEngine()
    let client = TailLinkEngine()
    host.setEncryptionEnabled(encrypt)
    client.setEncryptionEnabled(encrypt)
    var q = QualityConfig()
    q.wifiPacing = true
    q.minBitrateMbps = 4.0
    q.maxBitrateMbps = 36.0
    q.targetFps = Int(fps)
    host.setQuality(q)
    client.setQuality(q)

    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("tl_rw_\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    client.setDownloadDir(path: tmpDir.path)

    let lock = NSLock()
    var vLats: [Double] = []; vLats.reserveCapacity(1024)
    var inLats: [Double] = []; inLats.reserveCapacity(1024)
    var audioGaps: [Double] = []
    var audioRx: UInt64 = 0
    var lastAudioNs: UInt64 = 0
    var rxBytes: UInt64 = 0
    var rxFrames: UInt64 = 0
    var curTargetBps: Double = 24_000_000
    var abrUpdates: UInt64 = 0
    var fileDoneMs: UInt64 = 0
    var fileT0Ns: UInt64 = 0

    host.onInputJSON = { j in
        if let r = j.range(of: "\"t\":") {
            let tail = j[r.upperBound...]
            let digits = tail.prefix { $0.isNumber }
            if let t0 = UInt64(digits) {
                let lat = Double(nowNs() &- t0) / 1_000_000.0
                lock.lock(); inLats.append(lat); lock.unlock()
            }
        }
    }
    host.onBitrateUpdate = { u in
        lock.lock()
        abrUpdates += 1
        if useABR { curTargetBps = u.targetBitrateMbps * 1_000_000.0 }
        lock.unlock()
    }
    client.onVideoFrame = { data, _, pts in
        let t = nowNs()
        lock.lock()
        vLats.append(Double(t &- pts) / 1_000_000.0)
        rxBytes &+= UInt64(data.count)
        rxFrames &+= 1
        lock.unlock()
    }
    client.onAudioFrame = { _ in
        let t = nowNs()
        lock.lock()
        audioRx &+= 1
        if lastAudioNs > 0 { audioGaps.append(Double(t &- lastAudioNs) / 1_000_000.0) }
        lastAudioNs = t
        lock.unlock()
    }
    client.onFileEventJSON = { j in
        if j.contains("\"completed\"") && j.contains("\"recv\"") {
            lock.lock()
            if fileT0Ns > 0 { fileDoneMs = (nowNs() &- fileT0Ns) / 1_000_000 }
            lock.unlock()
        }
    }

    guard case .success(let realPort) = host.startHost(port: 0, pin: "") else { print("FAIL startHost"); exit(1) }
    let emu = LinkEmulator(realHostSigPort: realPort, profile: profile)
    guard case .success = client.connectClient(host: "127.0.0.1", port: emu.sigPort, pin: "", encrypt: encrypt) else {
        print("FAIL connectClient"); exit(1)
    }
    usleep(150_000)

    // Warmup
    for i in 0..<8 {
        let isKF = (i == 0)
        var d = Data(repeating: 0x5A, count: isKF ? 160_000 : 30_000)
        d[0] = 0; d[1] = 0; d[2] = 0; d[3] = 1
        host.sendHEVCFrame(data: d, ptsUs: nowNs(), isKeyframe: isKF)
        usleep(16_000)
    }
    usleep(100_000)
    lock.lock()
    vLats.removeAll(keepingCapacity: true); inLats.removeAll(keepingCapacity: true)
    audioGaps.removeAll(keepingCapacity: true); audioRx = 0; lastAudioNs = 0
    rxBytes = 0; rxFrames = 0
    lock.unlock()

    emu.activate()
    var stopGen = false
    let stopLock = NSLock()
    func isStopped() -> Bool { stopLock.lock(); defer { stopLock.unlock() }; return stopGen }

    var inThread: Thread? = nil
    if withInputHz > 0 {
        let t = Thread {
            let ivUs = useconds_t(1_000_000 / withInputHz)
            while !isStopped() {
                client.sendInputJSON("{\"type\":\"m\",\"t\":\(nowNs())}")
                usleep(ivUs)
            }
        }
        t.qualityOfService = .userInteractive
        t.start(); inThread = t
    }

    var audioSent: UInt64 = 0
    var audThread: Thread? = nil
    if withAudio {
        let t = Thread {
            let pkt = Data(repeating: 0x11, count: 960)
            while !isStopped() {
                host.sendAudio(pkt)
                lock.lock(); audioSent += 1; lock.unlock()
                usleep(20_000)
            }
        }
        t.qualityOfService = .userInteractive
        t.start(); audThread = t
    }

    if withFileBytes > 0 {
        let fp = tmpDir.appendingPathComponent("bench_4mb.bin")
        try? Data(repeating: 0xAB, count: withFileBytes).write(to: fp)
        lock.lock(); fileT0Ns = nowNs(); lock.unlock()
        host.sendFile(path: fp.path)
    }

    let tStart = nowNs()
    let frameIvNs = 1_000_000_000 / fps
    var sentFrames: UInt64 = 0
    var i: UInt64 = 0
    while (nowNs() &- tStart) < durationMs * 1_000_000 {
        let fs = nowNs()
        let isKF = (i % (fps * 2) == 0)
        lock.lock(); let bps = curTargetBps; lock.unlock()
        let avgP = Int(max(6_000.0, min(90_000.0, (bps / 8.0) / Double(fps))))
        let sz = isKF ? max(60_000, min(260_000, avgP * 4)) : avgP
        var data = Data(repeating: 0x5A, count: sz)
        data[0] = 0; data[1] = 0; data[2] = 0; data[3] = 1
        host.sendHEVCFrame(data: data, ptsUs: nowNs(), isKeyframe: isKF)
        sentFrames += 1; i += 1
        let el = nowNs() &- fs
        if el < frameIvNs { usleep(useconds_t((frameIvNs - el) / 1000)) }
    }

    stopLock.lock(); stopGen = true; stopLock.unlock()
    usleep(400_000)
    _ = inThread; _ = audThread

    lock.lock()
    let vl = vLats.sorted(); let il = inLats.sorted()
    let maxAg = audioGaps.max() ?? 0
    let rf = rxFrames; let rb = rxBytes; let aRx = audioRx; let aSent = audioSent
    let finalTarget = curTargetBps / 1_000_000.0; let abru = abrUpdates; let fMs = fileDoneMs
    lock.unlock()

    let goodput = (Double(rb) * 8.0) / ((Double(durationMs) / 1000.0) * 1_000_000.0)
    let dropPct = (1.0 - Double(rf) / Double(max(1, sentFrames))) * 100.0
    var extra = ""
    if withAudio { extra += String(format: " | aud=%llu/%llu maxGap=%.0fms", aRx, aSent, maxAg) }
    if withFileBytes > 0 {
        extra += fMs > 0
            ? String(format: " | file=%.1fMbps (%llums)", (Double(withFileBytes) * 8.0) / (Double(fMs) / 1000.0) / 1e6, fMs)
            : " | file=INCOMPLETE"
    }
    print(String(
        format: "%-26s | rx=%3llu/%3llu (%4.1f%% drop) | p50=%6.1f p95=%6.1f p99=%6.1fms | %.1fMbps (abr=%.1fM/%lluu) | qDrop=%llu lDrop=%llu | in_p50=%5.1f p99=%5.1f max=%5.1fms%s",
        (name as NSString).utf8String!,
        rf, sentFrames, dropPct,
        pct(vl, 0.50), pct(vl, 0.95), pct(vl, 0.99),
        goodput, finalTarget, abru, emu.dropQPkts, emu.dropLossPkts,
        pct(il, 0.50), pct(il, 0.99), il.last ?? 0,
        (extra as NSString).utf8String!
    ))

    client.disconnect()
    host.stopHost()
    emu.shutdown()
    usleep(80_000)
}

@main
struct TailLinkRealWorldBench {
    static func main() {
        print("=== Real-World Link Emulator Benchmark: Production TailLink v2 (Frame-AES-256-GCM) ===")

        runScenario(name: "1_bufferbloat_40_12_35M", durationMs: 9000, fps: 60, useABR: true, withFileBytes: 0, withAudio: false, withInputHz: 50, encrypt: true, profile: LinkProfile(
            rateSchedule: [(0, 40.0), (2500, 12.0), (6000, 35.0)],
            queueBytes: 2 * 1024 * 1024, oneWayMs: 4, lossPct: 0.0, burstEveryPkts: 0, burstLen: 0, stall: nil, competingFlow: nil
        ))

        runScenario(name: "2_competing_15M_on_30M", durationMs: 8000, fps: 60, useABR: true, withFileBytes: 0, withAudio: false, withInputHz: 50, encrypt: true, profile: LinkProfile(
            rateSchedule: [(0, 30.0)],
            queueBytes: 180 * 1024, oneWayMs: 4, lossPct: 0.0, burstEveryPkts: 0, burstLen: 0, stall: nil, competingFlow: (2000, 6000, 15.0)
        ))

        runScenario(name: "3_wan_60msRTT_1.5pct", durationMs: 7000, fps: 60, useABR: true, withFileBytes: 0, withAudio: false, withInputHz: 50, encrypt: true, profile: LinkProfile(
            rateSchedule: [(0, 35.0)],
            queueBytes: 512 * 1024, oneWayMs: 30, lossPct: 1.5, burstEveryPkts: 0, burstLen: 0, stall: nil, competingFlow: nil
        ))

        runScenario(name: "4_wan_120msRTT_1.5pct", durationMs: 7000, fps: 60, useABR: true, withFileBytes: 0, withAudio: false, withInputHz: 50, encrypt: true, profile: LinkProfile(
            rateSchedule: [(0, 35.0)],
            queueBytes: 512 * 1024, oneWayMs: 60, lossPct: 1.5, burstEveryPkts: 0, burstLen: 0, stall: nil, competingFlow: nil
        ))

        runScenario(name: "5_file4MB+video+input_28M", durationMs: 7000, fps: 60, useABR: true, withFileBytes: 4 * 1024 * 1024, withAudio: false, withInputHz: 100, encrypt: true, profile: LinkProfile(
            rateSchedule: [(0, 28.0)],
            queueBytes: 400 * 1024, oneWayMs: 5, lossPct: 0.2, burstEveryPkts: 0, burstLen: 0, stall: nil, competingFlow: nil
        ))

        runScenario(name: "6_wifi_ax6000_soak_12s", durationMs: 12000, fps: 60, useABR: true, withFileBytes: 0, withAudio: true, withInputHz: 50, encrypt: true, profile: LinkProfile(
            rateSchedule: [(0, 32.0)],
            queueBytes: 300 * 1024, oneWayMs: 4, lossPct: 0.5, burstEveryPkts: 250, burstLen: 4, stall: (1500, 98), competingFlow: nil
        ))
    }
}
