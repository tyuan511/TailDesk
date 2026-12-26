import CryptoKit
import Darwin
import Foundation

// MARK: - TailLink Wire Format (16-byte compact header)
//   [0]      magic = 0xD5
//   [1]      msgType (video/videoFEC/nack/control/input/audio/file*/ack/ping/pong/feedback/bye)
//   [2]      flags (bit0=keyframe, bit1=encrypted, bit2=retransmit, bit3=lane1)
//   [3]      extra (nStripes for videoFEC, or lane/version tag)
//   [4..7]   id (frameID for video/FEC/NACK, laneSeq for reliable, audioSeq for audio, token/tag for ctrl)
//   [8..9]   shardIdx (or stripeIdx for FEC, or missingCount for NACK, or fragIdx for fragmented reliable)
//   [10..11] totalShards (or fragTotal for reliable, or rawLossPermille for feedback)
//   [12..13] payloadLen (plaintext bytes, or fecHealedCount for feedback)
//   [14..15] meta (lastShardLen for video/videoFEC, or tagLo for unencrypted ctrl packets)

private enum TLMType: UInt8 {
    case video = 1
    case videoFEC = 2
    case nack = 3
    case control = 4
    case input = 5
    case audio = 6
    case fileStart = 7
    case fileChunk = 8
    case fileEnd = 9
    case fileCancel = 10
    case ack = 11
    case ping = 12
    case pong = 13
    case bye = 14
    case feedback = 15
    case ltrAck = 16
    case refreshReq = 17
    case clipboard = 18 // negotiated; ordered fragments on the paced bulk lane
    case motion = 19    // absolute mouse position; never retried
}

private let kTLMagic: UInt8 = 0xD5
private let kTLHeader = 16
private let kTLFlagKeyframe: UInt8 = 1 << 0
private let kTLFlagEncrypted: UInt8 = 1 << 1
private let kTLFlagRetransmit: UInt8 = 1 << 2
private let kTLFlagLane1: UInt8 = 1 << 3
private let kTLFlagDroppable: UInt8 = 1 << 4
private let kTLFlagRSFEC: UInt8 = 1 << 5
private let kTLMaxStripes = 48
private let kTLMaxFrameBytes = 2 * 1024 * 1024 // 2 MB max single HEVC AU (safe for 3840x2560 HiDPI IDRs)

@inline(__always)
private func tlNowNs() -> UInt64 {
    var ts = timespec()
    clock_gettime(CLOCK_MONOTONIC_RAW, &ts)
    return UInt64(ts.tv_sec) * 1_000_000_000 + UInt64(ts.tv_nsec)
}

/// NEON-vectorized 16-byte-wide XOR (`dst[0..<len] ^= src[0..<len]`).
@inline(__always)
private func xorSIMD(_ dst: UnsafeMutablePointer<UInt8>, _ src: UnsafePointer<UInt8>, count: Int) {
    let vecCount = count >> 4
    if vecCount > 0 {
        let d16 = UnsafeMutableRawPointer(dst).assumingMemoryBound(to: SIMD16<UInt8>.self)
        let s16 = UnsafeRawPointer(src).assumingMemoryBound(to: SIMD16<UInt8>.self)
        for i in 0..<vecCount {
            d16[i] ^= s16[i]
        }
    }
    var b = vecCount << 4
    while b < count {
        dst[b] ^= src[b]
        b += 1
    }
}

private func isTailscaleIP(_ ip: String) -> Bool {
    let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if trimmed.hasPrefix("fd7a:115c:a1e0:") {
        return true
    }
    let parts = trimmed.split(separator: ".").compactMap { Int($0) }
    guard parts.count == 4 else { return false }
    return parts[0] == 100 && parts[1] >= 64 && parts[1] <= 127
}

private func hexSHA256(_ digest: SHA256.Digest) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
}

private final class TLPipe: @unchecked Sendable {
    let readFD: Int32
    let writeFD: Int32

    init() {
        var fds: [Int32] = [0, 0]
        pipe(&fds)
        readFD = fds[0]
        writeFD = fds[1]
        for fd in fds {
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
    }

    @inline(__always)
    func wake() {
        var b: UInt8 = 1
        _ = Darwin.write(writeFD, &b, 1)
    }

    @inline(__always)
    func drain() {
        var buf = [UInt8](repeating: 0, count: 64)
        while Darwin.read(readFD, &buf, buf.count) > 0 {}
    }

    deinit {
        Darwin.close(readFD)
        Darwin.close(writeFD)
    }
}

private struct PendingReliable {
    let lane: UInt8 // 0 = urgent (input/control), 1 = bulk (files)
    let seq: UInt32
    let msgType: TLMType
    let fragIdx: UInt16
    let fragTotal: UInt16
    let payload: Data
    var lastSentNs: UInt64
    var attempts: Int
    var inPacer: Bool = false
}

private final class TLIncomingFile {
    let transferID: UInt64
    let fileName: String
    let totalBytes: UInt64
    let expectedSHA256: String
    let saveURL: URL
    let tempURL: URL
    private let canonical: URL
    let needsReceipt: Bool
    private var ownsTemp = false
    private var handle: FileHandle?
    private var writeBuffer = Data(capacity: 256 * 1024)
    private static let writeBufferThreshold = 256 * 1024
    var receivedBytes: UInt64 = 0
    var hasher = SHA256()
    var lastStatsNs: UInt64 = 0
    let startNs: UInt64
    var writeError: String?

    init(id: UInt64, name: String, totalBytes: UInt64, sha256: String, dir: String,
         peerID: String, resume: Bool, needsReceipt: Bool) {
        self.needsReceipt = needsReceipt
        self.transferID = id
        let sanitized = Self.sanitizeFileName(name, fallbackID: id)
        self.fileName = sanitized
        self.totalBytes = totalBytes
        self.expectedSHA256 = sha256
        self.startNs = tlNowNs()
        self.lastStatsNs = startNs
        let baseDirURL = URL(fileURLWithPath: dir, isDirectory: true).standardizedFileURL
        let partialDir = baseDirURL.appendingPathComponent(".taildesk_partial", isDirectory: true)
            .appendingPathComponent(peerID, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: baseDirURL, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: partialDir, withIntermediateDirectories: true)
        } catch {
            self.writeError = error.localizedDescription
        }
        var target = baseDirURL.appendingPathComponent(sanitized).standardizedFileURL
        if !target.path.hasPrefix(baseDirURL.path + "/") && target.path != baseDirURL.path {
            target = baseDirURL.appendingPathComponent("file-\(id)")
        }
        if FileManager.default.fileExists(atPath: target.path) {
            let stem = target.deletingPathExtension().lastPathComponent
            let ext = target.pathExtension
            let suffix = String(id % 10000)
            target = baseDirURL.appendingPathComponent(ext.isEmpty ? "\(stem)-\(suffix)" : "\(stem)-\(suffix).\(ext)")
        }
        self.saveURL = target
        // Claim a flushed checkpoint by moving it to a unique working name.
        // Concurrent transfers never open or truncate the same file.
        canonical = partialDir.appendingPathComponent("\(sha256.prefix(32)).part")
        let partURL = partialDir.appendingPathComponent("\(UUID().uuidString).part")
        tempURL = partURL
        guard writeError == nil else { return }
        let fm = FileManager.default
        do {
            if resume, let attrs = try? fm.attributesOfItem(atPath: canonical.path),
               attrs[.type] as? FileAttributeType == .typeRegular,
               let size = (attrs[.size] as? NSNumber)?.uint64Value, size > 0, size <= totalBytes,
               (try? fm.moveItem(at: canonical, to: partURL)) != nil {
                ownsTemp = true
                let fh = try FileHandle(forUpdating: partURL)
                handle = fh
                while let chunk = try fh.read(upToCount: 256 * 1024), !chunk.isEmpty {
                    hasher.update(data: chunk)
                    receivedBytes += UInt64(chunk.count)
                }
                guard receivedBytes == size else { throw CocoaError(.fileReadCorruptFile) }
            } else {
                try Data().write(to: partURL, options: .withoutOverwriting)
                ownsTemp = true
                handle = try FileHandle(forWritingTo: partURL)
            }
        } catch { writeError = error.localizedDescription }
    }

    private func flushWriteBuffer() {
        guard !writeBuffer.isEmpty else { return }
        guard let h = handle else {
            writeError = L10n.t("File handle unavailable", "文件句柄不可用")
            writeBuffer.removeAll(keepingCapacity: true)
            return
        }
        do {
            try h.write(contentsOf: writeBuffer)
            writeBuffer.removeAll(keepingCapacity: true)
        } catch {
            writeError = error.localizedDescription
            writeBuffer.removeAll(keepingCapacity: true)
        }
    }

    func writeChunk(_ chunk: Data) {
        guard writeError == nil else { return }
        guard receivedBytes <= totalBytes, UInt64(chunk.count) <= totalBytes - receivedBytes else {
            writeError = L10n.t("Unexpected file size", "文件大小异常")
            return
        }
        guard handle != nil else {
            writeError = L10n.t("File handle unavailable", "文件句柄不可用")
            return
        }
        hasher.update(data: chunk)
        receivedBytes += UInt64(chunk.count)
        writeBuffer.append(chunk)
        if writeBuffer.count >= Self.writeBufferThreshold {
            flushWriteBuffer()
        }
    }

    func finalizeAndCommit() -> (verified: Bool, savedPath: String?, error: String?) {
        if writeError == nil {
            flushWriteBuffer()
        }
        if let h = handle {
            handle = nil
            do {
                try h.close()
            } catch {
                if writeError == nil { writeError = error.localizedDescription }
            }
        }
        if let err = writeError {
            try? FileManager.default.removeItem(at: tempURL)
            return (false, nil, err)
        }
        guard receivedBytes == totalBytes else {
            try? FileManager.default.removeItem(at: tempURL)
            return (false, nil, L10n.t("Incomplete file (\(receivedBytes)/\(totalBytes) bytes)", "文件不完整 (\(receivedBytes)/\(totalBytes) 字节)"))
        }
        let actualSHA = hexSHA256(hasher.finalize())
        guard actualSHA == expectedSHA256 else {
            try? FileManager.default.removeItem(at: tempURL)
            return (false, nil, L10n.t("SHA-256 verification failed", "SHA-256 校验失败"))
        }
        var dest = saveURL
        if FileManager.default.fileExists(atPath: dest.path) {
            let dirURL = dest.deletingLastPathComponent()
            let stem = dest.deletingPathExtension().lastPathComponent
            let ext = dest.pathExtension
            let tag = UUID().uuidString.prefix(6)
            dest = dirURL.appendingPathComponent(ext.isEmpty ? "\(stem)-\(tag)" : "\(stem)-\(tag).\(ext)")
        }
        do {
            try FileManager.default.moveItem(at: tempURL, to: dest)
            return (true, dest.path, nil)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            return (false, nil, error.localizedDescription)
        }
    }

    @discardableResult
    func abortAndCleanup(keepPartial: Bool = false) -> UInt64 {
        guard ownsTemp else { return 0 }
        ownsTemp = false
        if writeError == nil && keepPartial {
            flushWriteBuffer()
        } else {
            writeBuffer.removeAll(keepingCapacity: false)
        }
        if let h = handle {
            handle = nil
            do {
                try h.synchronize()
                try h.close()
            } catch { writeError = error.localizedDescription }
        }
        let fm = FileManager.default
        if keepPartial, receivedBytes > 0, receivedBytes <= totalBytes, writeError == nil,
           rename(tempURL.path, canonical.path) == 0 {
            return receivedBytes
        }
        try? fm.removeItem(at: tempURL)
        return 0
    }

    static func sanitizeFileName(_ raw: String, fallbackID: UInt64) -> String {
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        let base = URL(fileURLWithPath: normalized).lastPathComponent
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty || base == "." || base == ".." || base.contains("/") {
            return "file-\(fallbackID)"
        }
        return base
    }
}

/// A gap in a paced burst doesn't imply that every shard after it was lost.
/// Data precedes parity on the wire. Until the tail is known, repair only
/// holes below the highest data index and reserve the retry for the tail.
struct TLVideoRepairWindow {
    let end: Int
    let retryNs: UInt64

    init(total: Int, dataEnd: Int, hasParity: Bool, newerComplete: Bool,
         idleNs: UInt64, quiet: Bool, retryNs: UInt64, paced: Bool) {
        let tailSeen = dataEnd == total || hasParity || newerComplete
        // Large frames can span an entire Wi-Fi sleep interval. Bound the
        // wait even on a static desktop with no next frame or parity.
        let graceNs: UInt64 = total >= 8 ? 32_000_000 : 12_000_000
        end = paced && !tailSeen && idleNs < graceNs ? dataEnd : total
        self.retryNs = quiet && !(paced && tailSeen) ? max(retryNs, 110_000_000) : retryNs
    }
}

/// Reusable pre-allocated frame reassembly buffer (eliminates per-frame `malloc` + 350 KB `memset`!).
private final class TLFrameBuffer {
    var inUse = false
    var frameID: UInt32 = 0
    var isKeyframe = false
    var isDroppable = false
    var isRSFEC = false
    var rsBlocks = 0
    var rsParitiesPerBlock = 0
    var totalShards = 0
    var lastShardLen = 0
    var nStripes = 0
    var mtu = 1420
    var receivedCount = 0
    var dataEnd = 0  // Exclusive upper bound of observed data indices (not a count).
    var createdNs: UInt64 = 0
    var firstPktUptimeNs: UInt64 = 0
    var lastPktNs: UInt64 = 0
    var nackAttempts = 0
    var lastNackNs: UInt64 = 0
    var completed = false

    let dataCap: Int
    let dataPtr: UnsafeMutablePointer<UInt8>
    let parityPtr: UnsafeMutablePointer<UInt8>
    let shardsPresent: UnsafeMutablePointer<UInt8>
    let maxShardsCap: Int
    var stripeCount = [Int](repeating: 0, count: kTLMaxStripes)
    var stripeExpected = [Int](repeating: 0, count: kTLMaxStripes)
    var parityPresent = [Bool](repeating: false, count: kTLMaxStripes)
    var rsBlockDataCount = [Int](repeating: 0, count: 32)
    var rsBlockDataExpected = [Int](repeating: 0, count: 32)
    var rsBlockParityCount = [Int](repeating: 0, count: 32)

    init(dataCap: Int = kTLMaxFrameBytes + 64, maxShardsCap: Int = 2048) {
        self.dataCap = dataCap
        self.maxShardsCap = maxShardsCap
        self.dataPtr = .allocate(capacity: dataCap)
        self.parityPtr = .allocate(capacity: kTLMaxStripes * 1500)
        self.shardsPresent = .allocate(capacity: maxShardsCap)
    }

    deinit {
        dataPtr.deallocate()
        parityPtr.deallocate()
        shardsPresent.deallocate()
    }

    func reset(frameID: UInt32, isKeyframe: Bool, isDroppable: Bool, totalShards: Int, lastShardLen: Int, nStripes: Int, isRSFEC: Bool, mtu: Int, now: UInt64) {
        self.inUse = true
        self.frameID = frameID
        self.isKeyframe = isKeyframe
        self.isDroppable = isDroppable
        self.isRSFEC = false
        self.rsBlocks = 0
        self.rsParitiesPerBlock = 0
        self.totalShards = min(max(1, totalShards), maxShardsCap)
        self.lastShardLen = lastShardLen
        self.nStripes = 0
        self.mtu = mtu
        self.receivedCount = 0
        self.dataEnd = 0
        self.createdNs = now
        self.firstPktUptimeNs = tailDeskUptimeNs()
        self.lastPktNs = now
        self.nackAttempts = 0
        self.lastNackNs = 0
        self.completed = false
        memset(shardsPresent, 0, self.totalShards)
        if isRSFEC && nStripes > 0 {
            configureRS(packedExtra: nStripes)
        } else if nStripes > 0 {
            configureStripes(nStripes)
        }
    }

    func configureRS(packedExtra: Int) {
        let blocks = min(31, max(1, packedExtra >> 3))
        let parities = min(8, max(1, (packedExtra & 0x07) + 1))
        guard blocks * parities <= kTLMaxStripes else { return }
        self.isRSFEC = true
        self.rsBlocks = blocks
        self.rsParitiesPerBlock = parities
        self.nStripes = blocks * parities
        for i in 0..<self.nStripes {
            parityPresent[i] = false
        }
        for b in 0..<blocks {
            rsBlockDataCount[b] = 0
            rsBlockParityCount[b] = 0
            rsBlockDataExpected[b] = b < totalShards ? ((totalShards - 1 - b) / blocks + 1) : 0
        }
        for k in 0..<totalShards where shardsPresent[k] != 0 {
            rsBlockDataCount[k % blocks] += 1
        }
    }

    func configureStripes(_ s: Int) {
        let clamped = min(max(1, s), kTLMaxStripes)
        self.nStripes = clamped
        for i in 0..<clamped {
            stripeCount[i] = 0
            parityPresent[i] = false
            // Interleaved stride: shard `k` belongs to stripe `k % clamped`.
            stripeExpected[i] = i < totalShards ? ((totalShards - 1 - i) / clamped + 1) : 0
        }
        // Account for any data shards that arrived before the first FEC parity packet.
        for k in 0..<totalShards where shardsPresent[k] != 0 {
            stripeCount[k % clamped] += 1
        }
    }

    @inline(__always)
    var exactBodyLen: Int {
        guard totalShards > 0 else { return 0 }
        if lastShardLen > 0 {
            return (totalShards - 1) * mtu + lastShardLen
        }
        return totalShards * mtu
    }
}

/// One TX ring slot, IO thread only. Originals leave in shard order.
/// Only coalesce queued work: a later NACK may be the receiver's last try.
struct TLShardRepairs {
    var sentEnd = 0
    private var pending: Set<UInt16> = []

    mutating func enqueue(_ shard: UInt16) -> Bool {
        Int(shard) < sentEnd && pending.insert(shard).inserted
    }

    mutating func emitted(_ shard: UInt16) {
        pending.remove(shard)
    }

    mutating func reset() {
        sentEnd = 0
        if !pending.isEmpty { pending.removeAll(keepingCapacity: true) }
    }
}

/// Feedback timer fallback must not act twice on one loss report. The 50 ms
/// reports normally drive ABR directly; the 150 ms timer consumes a final
/// outstanding report if the peer stops sending during a stall.
struct TLABRFeedback {
    static func timerDue(now: UInt64, lastDecision: UInt64, lastFeedback: UInt64, paced: Bool) -> Bool {
        now >= lastDecision && now - lastDecision >= 150_000_000 && (!paced || lastFeedback > lastDecision)
    }
}

/// Gigabit LAN adaptive ceiling & bulk-lane pacing policy (pure & unit-testable).
struct TLLANPolicy {
    static func isUltraCleanLAN(minRttMs: Double, rttQueueMs: Double, observedLossPct: Double,
                                lastFeedbackLossPct: Double, owdTrendMs: Double) -> Bool {
        minRttMs < 3.0 && rttQueueMs < 1.5 && observedLossPct < 0.02 && lastFeedbackLossPct == 0 && owdTrendMs < 1.5
    }

    static func effectiveMaxBitrateMbps(baseMaxMbps: Double, isAutoPreset: Bool, targetFps: Int,
                                        prefer10Bit: Bool, ultraCleanLAN: Bool, cleanStreak: Int) -> Double {
        guard isAutoPreset && ultraCleanLAN && cleanStreak >= 4 else { return baseMaxMbps }
        let lanCap: Double = (targetFps >= 90 || prefer10Bit) ? 150.0 : 120.0
        return max(baseMaxMbps, lanCap)
    }

    static func lane1MaxCwnd(minRttMs: Double, rttQueueMs: Double, observedLossPct: Double) -> Int {
        if minRttMs < 3.0 && rttQueueMs < 2.0 && observedLossPct < 0.05 {
            return 256
        }
        return 64
    }
}

/// DPLPMTUD (RFC 8899-inspired) path MTU discovery using authenticated padded PING probes.
/// Automatically steps down on tunnel blackholes (e.g. double VPN / PPPoE / FlClash 1280B MTU)
/// and probes upward on clean links when the peer advertises `tl_mtu_v1`.
struct TLPathMTUDiscovery {
    static let ladder: [Int] = [1024, 1172, 1220, 1340, 1420]
    static let probeTimeoutNs: UInt64 = 300_000_000
    static let maxAttempts = 2

    enum Action: Equatable {
        case none
        case sendProbe(id: UInt32, payloadSize: Int)
        case stepDown(newMTU: Int)
        case stepUp(newMTU: Int)
    }

    private(set) var currentMTU: Int
    private(set) var confirmedMTU: Int
    private(set) var blackholeChecked: Bool = false
    private(set) var ceilingFound: Bool = false
    private var smallPongSeen: Bool = false
    private var activeProbe: (id: UInt32, size: Int, sentNs: UInt64, attempts: Int, isDownCheck: Bool)?
    private var nextActionNs: UInt64 = 0
    private var probeSeq: UInt32 = 0x7000_0000

    init(initialMTU: Int, now: UInt64 = 0) {
        let clamped = max(1024, min(1420, initialMTU))
        self.currentMTU = clamped
        self.confirmedMTU = clamped
        self.nextActionNs = now &+ 150_000_000
    }

    mutating func noteSmallPong() {
        smallPongSeen = true
    }

    mutating func resetAfterMigration(now: UInt64) {
        blackholeChecked = false
        ceilingFound = false
        activeProbe = nil
        nextActionNs = now &+ 150_000_000
    }

    mutating func acceptPong(id: UInt32, now: UInt64) -> Action {
        guard let p = activeProbe, p.id == id else { return .none }
        activeProbe = nil
        if p.isDownCheck {
            confirmedMTU = p.size
            blackholeChecked = true
            nextActionNs = now &+ 500_000_000
            return .none
        } else {
            currentMTU = p.size
            confirmedMTU = p.size
            nextActionNs = now &+ 400_000_000
            return .stepUp(newMTU: p.size)
        }
    }

    mutating func tick(now: UInt64, canProbeHigher: Bool) -> Action {
        if var p = activeProbe {
            guard now >= p.sentNs && (now &- p.sentNs) >= Self.probeTimeoutNs else { return .none }
            if p.attempts < Self.maxAttempts {
                probeSeq &+= 1
                p.id = probeSeq
                p.sentNs = now
                p.attempts += 1
                activeProbe = p
                return .sendProbe(id: p.id, payloadSize: p.size)
            }
            activeProbe = nil
            if p.isDownCheck {
                guard smallPongSeen else {
                    // Link itself is silent — don't falsely blame MTU; retry later.
                    nextActionNs = now &+ 500_000_000
                    return .none
                }
                ceilingFound = true
                if let lower = Self.ladder.last(where: { $0 < currentMTU }) {
                    currentMTU = lower
                    confirmedMTU = lower
                    nextActionNs = now &+ 100_000_000
                    return .stepDown(newMTU: lower)
                }
                blackholeChecked = true
                return .none
            } else {
                ceilingFound = true
                return .none
            }
        }

        guard now >= nextActionNs else { return .none }
        if !blackholeChecked {
            probeSeq &+= 1
            activeProbe = (id: probeSeq, size: currentMTU, sentNs: now, attempts: 1, isDownCheck: true)
            return .sendProbe(id: probeSeq, payloadSize: currentMTU)
        }
        if canProbeHigher && !ceilingFound, let higher = Self.ladder.first(where: { $0 > currentMTU }) {
            probeSeq &+= 1
            activeProbe = (id: probeSeq, size: higher, sentNs: now, attempts: 1, isDownCheck: false)
            return .sendProbe(id: probeSeq, payloadSize: higher)
        }
        return .none
    }
}

/// Reusable pre-allocated TX frame slab (32-slot ring, eliminates per-frame `Data` malloc/free & memcpy).
private final class TLTxFrameSlot {
    var repairs = TLShardRepairs()
    var fid: UInt32 = 0
    var wireLen: Int = 0
    var parityLen: Int = 0
    var shardMTU: Int = 1172
    var isKF: Bool = false
    var encrypted: Bool = false

    private(set) var wireCap: Int
    private(set) var wirePtr: UnsafeMutablePointer<UInt8>
    let parityPtr: UnsafeMutablePointer<UInt8>

    init(initialWireCap: Int = 256 * 1024) {
        self.wireCap = initialWireCap
        self.wirePtr = .allocate(capacity: initialWireCap)
        self.parityPtr = .allocate(capacity: kTLMaxStripes * 1500)
    }

    deinit {
        wirePtr.deallocate()
        parityPtr.deallocate()
    }

    @inline(__always)
    func ensureWireCap(_ needed: Int) {
        if needed <= wireCap { return }
        let newCap = min(kTLMaxFrameBytes + 64, max(needed, wireCap * 2))
        wirePtr.deallocate()
        wirePtr = .allocate(capacity: newCap)
        wireCap = newCap
    }
}

private enum PacedItem {
    case videoShard(fid: UInt32, shard: UInt16, total: UInt16, lastLen: UInt16, flags: UInt8, off: Int, len: Int)
    case videoFEC(fid: UInt32, stripe: UInt16, nStripes: UInt8, total: UInt16, lastLen: UInt16, flags: UInt8, len: Int)
    case lane1Packet(seq: UInt32, type: TLMType, flags: UInt8, payload: Data)

    var payloadBytes: Int {
        switch self {
        case .videoShard(_, _, _, _, _, _, let len): return len
        case .videoFEC(_, _, _, _, _, _, let len): return len
        case .lane1Packet(_, _, _, let payload): return payload.count
        }
    }

    var isKeyframe: Bool {
        switch self {
        case .videoShard(_, _, _, _, let flags, _, _): return (flags & kTLFlagKeyframe) != 0
        case .videoFEC(_, _, _, _, _, let flags, _): return (flags & kTLFlagKeyframe) != 0
        case .lane1Packet: return false
        }
    }

    var isDroppable: Bool {
        switch self {
        case .videoShard(_, _, _, _, let flags, _, _): return (flags & kTLFlagDroppable) != 0
        case .videoFEC(_, _, _, _, _, let flags, _): return (flags & kTLFlagDroppable) != 0
        case .lane1Packet: return false
        }
    }
}

/// Short, progressive, renewable pacing credit for a large IDR on a low-RTT path.
/// Stage 1 probes gently (`1.45x` for 48 KB) so narrow/shallow queues do not bloat;
/// only a second clean marker with `< 1ms` queue growth unlocks Stage 2 (`2.15x`).
/// Markers use existing ping IDs and never enter the regular RTT/ABR filter.
struct TLKeyBurst {
    private var baselineNs: UInt64
    private var nextCheckBytes: UInt64
    private var pending: (id: UInt32, sent: UInt64)?
    private var creditEnd: UInt64 = 0
    private var expires: UInt64
    private(set) var level: Int = 0
    private(set) var queueGrew = false

    init?(rttNs: UInt64, now: UInt64, sentBytes: UInt64) {
        // The first pong follows the initial packet burst. On a narrow LAN
        // its RTT may already include queueing. Only the following marker
        // can grant credit, and only if that marker returns within 5 ms.
        guard rttNs > 0, rttNs <= 15_000_000 else { return nil }
        baselineNs = rttNs
        nextCheckBytes = sentBytes + 32 * 1024
        expires = now + (rttNs <= 6_000_000 ? 20_000_000 : 36_000_000)
    }

    func active(at now: UInt64) -> Bool { now < expires }

    func needsMarker(sentBytes: UInt64) -> Bool {
        pending == nil && sentBytes >= nextCheckBytes
    }

    mutating func mark(id: UInt32, now: UInt64, sentBytes: UInt64) {
        pending = (id, now)
        let step: UInt64 = level >= 1 ? 40 * 1024 : 32 * 1024
        nextCheckBytes = sentBytes + step
    }

    mutating func accept(id: UInt32, now: UInt64, sentBytes: UInt64) -> Bool {
        guard let pending, pending.id == id else { return false }
        self.pending = nil
        guard now < expires && now >= pending.sent else {
            expires = 0
            return true
        }
        let sampleNs = now - pending.sent
        queueGrew = sampleNs > baselineNs + 1_200_000
        if !queueGrew && sampleNs <= 5_500_000 {
            let lowQueue = sampleNs <= baselineNs + 800_000 && sampleNs <= 4_000_000
            baselineNs = min(baselineNs, sampleNs)
            level = lowQueue ? 2 : min(2, level + 1)
            let quantum: UInt64 = level >= 2 ? 88 * 1024 : 48 * 1024
            creditEnd = sentBytes + quantum
            expires = now + 12_000_000
        } else {
            expires = 0
        }
        return true
    }

    func canAccelerate(now: UInt64, sentBytes: UInt64) -> Bool {
        now < expires && sentBytes < creditEnd && level > 0
    }

    var rateMultiplier: Double {
        level >= 2 ? 2.15 : 1.45
    }
}

/// Pure-Swift TailLink transport engine:
/// - L1 single-buffer connected Darwin UDP (zero per-packet locks, pre-allocated 6-slot RX slab pool, batched clocks)
/// - Non-blocking zero-copy token-bucket pacer (`txPacer`) with strict priority: Lane0/Audio -> Video/NACK -> FEC -> Lane1 scavenger
/// - Frame-Level hardware AES-256-GCM for video (1 seal/open per frame, 0 re-encrypt on NACK, linear with XOR FEC!)
/// - Per-packet AES-256-GCM + 16-byte header AAD & monotonic nonces for control/input/audio/files + HKDF sessionTag
/// - Interleaved strided `SIMD16` NEON XOR FEC (0-RTT recovery of up to N consecutive burst-lost packets!)
/// - BBR + GCC hybrid ABR with 100ms RTT probing, windowed `minRttMs` plateau re-anchor, receiver delivery-rate feedback & congestion-safe FEC
/// - Adaptive staggered audio redundancy with 32-bit RX dedup bitmap
/// - Dual-lane reliable streams (Lane 0: urgent input/control with auto-fragmentation; Lane 1: scavenger-paced SHA-256 files with fast retransmit)
final class TailLinkEngine: @unchecked Sendable {
    var onState: ((String, String) -> Void)?
    var onPeerBye: (() -> Void)?
    var onVideoFrame: ((Data, Bool, UInt64) -> Void)?
    var onVideoFrameWithMeta: ((Data, Bool, UInt64, UInt32, FrameStageTimestamps?) -> Void)?
    var onKeyframeReq: (() -> Void)?
    var onLTRAck: ((UInt32) -> Void)?
    var onRefreshReq: (() -> Void)?
    var onFrameLost: (() -> Void)?
    var onBitrateUpdate: ((BitrateUpdate) -> Void)?
    var onControlJSON: ((String) -> Void)?
    var onInputJSON: ((String) -> Void)?
    var onFileEventJSON: ((String) -> Void)?
    var onStats: ((SessionStats) -> Void)?
    var onAudioFrame: ((Data) -> Void)?
    var onPairingRequest: ((PendingPairingRequest) -> Void)?
    /// Called on host when pending pairing request(s) for a client Ed25519 key are resolved (e.g. via one-time code or Tailscale auto-pair) so UI can dismiss stale SAS sheets.
    var onPairingResolved: ((String) -> Void)?
    var onTrustedPeersChanged: (() -> Void)?
    var onHostPeerConnected: ((String, String, Bool) -> Void)?
    /// Optional initial client preferences carried inside `/taillink/connect` so the host
    /// can start capture & HEVC encoding with the exact target format on Frame #1 (0 extra RTT).
    var onHostInitialOptions: ((QualityConfig?, Bool?) -> Void)?
    /// Called on host when `hostAccessPolicyRaw == "ask_every_time"`. Reply with `"allow"`, `"view_only"`, or `"deny"`.
    var onSessionApprovalRequest: ((String, String, String, Bool, @escaping @Sendable (String) -> Void) -> Void)?
    /// Called on host if a pending approval request expires after 25s so UI can dismiss stale sheets.
    var onSessionApprovalTimeout: ((String) -> Void)?

    private struct PendingPairSession {
        let requestID: String
        let mode: String // "sas" or "code"
        let clientName: String
        let clientEdPub: String
        let clientNonce: String
        let hostNonce: String
        let transcript: Data
        let sasCode: String
        let createdAt: Date
        var status: String // "pending", "approved", "denied"
    }

    private let lock = NSLock()
    private let sessionLifecycleLock = NSLock()
    private let pairCodeVerifyLock = NSLock()
    private let identity: DeviceIdentityManager
    private let trustStore: TrustedPeerStore
    private var allowLoopbackAutoPair: Bool = false
    private var hostAccessPolicyRaw: String = "auto_allow"
    private var confirmSessionTakeover: Bool = false
    private var activePeerEdPub: String = ""
    private var activePeerName: String = ""
    private var activePairingCode: ActivePairingCode?
    private var pendingPairSessions: [String: PendingPairSession] = [:]

    private var role: String = "idle"
    private var state: String = "idle"
    private var deviceID: String = ""
    private var downloadDir: String = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/TailDesk").path
    private var displays: [DisplayInfo] = []
    private var quality: QualityConfig = QualityPreset.auto.defaultConfig()
    private var toggles: TLFeatureToggles = TLFeatureToggles.load()
    private var activeToggles: TLFeatureToggles = TLFeatureToggles.load()
    private var maxPayload: Int = 1172

    init(
        identity: DeviceIdentityManager = .shared,
        trustStore: TrustedPeerStore = .shared
    ) {
        self.identity = identity
        self.trustStore = trustStore
        self.deviceID = identity.deviceID
    }

    private var signalingServer: TailLinkSignalingServer?
    private var configuredHostUDPPort: UInt16 = 0
    private var udpFD: Int32 = -1
    private var udpConnected = true
    private var hostPeerLatched = false
    private var udpPeerAddr = sockaddr_storage()
    private var udpPeerAddrLen: socklen_t = 0
    private var rxFromAddr = sockaddr_storage()
    private var rxFromAddrLen: socklen_t = 0
    private var peerSupportsDynamicMTU = false
    private var mtuDiscovery = TLPathMTUDiscovery(initialMTU: 1172)
    private var cipher: TailLinkSessionCipher?
    private var sessionTag: UInt32 = 0
    private var ctrlKey0: UInt64 = 0
    private var ctrlKey1: UInt64 = 0
    private var ioThread: Thread?
    private let wakePipe = TLPipe()
    private var running = false
    private var isHostSession = false
    private var sessionActive = false

    // Cross-thread queues (guarded by `lock` ONLY when draining/enqueuing batches)
    private var txVideoQueue: [(Data, UInt64, Bool, Bool, UInt32, FrameStageTimestamps?)] = []
    private var txAudioQueue: [Data] = []
    private var txLane0Queue: [(TLMType, Data)] = []
    private var txLane1Queue: [(TLMType, Data)] = []
    // Capabilities travel inside the existing reliable control channel.
    // Peers without bulk clipboard support keep clipboard data on lane 0.
    private var peerSupportsBulkClipboard = false
    private var sendingBulkClipboard = false
    private var clipboardMessage = Data()
    private var pendingMotion: Data?
    private var motionTx: UInt32 = 0
    private var motionRx: UInt32 = 0
    private var deferredMotion: (fence: UInt32, data: Data)?
    private var bulkHead = 0
    private var txLTRAcks: [UInt32] = []
    private var txRefreshReqPending: Bool = false
    private struct OutgoingFile {
        let name: String
        let source: String
        let peer: String
        var totalBytes: UInt64 = 0
        var needsReceipt = false
        var ready: AsyncStream<UInt64>.Continuation?
    }
    private var peerSupportsFileReceipts = false
    private var filePeerID = ""
    var allowFileReceive: (@Sendable () -> Bool)?
    var connectedFilePeer: String? { lock.withLock { sessionActive ? filePeerID : nil } }
    private var txFileTasks: [UInt64: Task<Void, Never>] = [:]
    private var txFileMeta: [UInt64: OutgoingFile] = [:]
    private var nextTransferID = UInt64.random(in: 1...UInt64(Int64.max))
    // Dedicated serial disk I/O queue so APFS writes/flushes never stall the UDP ioLoop.
    private let fileIOQueue = DispatchQueue(label: "com.taildesk.taillink.fileio", qos: .utility)
    private var fileIOGen: UInt64 = 0
    private var activeFileGen: UInt64 = 0

    // ioThread-local state (ZERO locks on hot path!)
    private var nextFrameID: UInt32 = 1
    private var nextAudioSeq: UInt32 = 1
    private var lane0TxSeq: UInt32 = 1
    private var lane1TxSeq: UInt32 = 1
    private let txRing: [TLTxFrameSlot] = (0..<32).map { _ in TLTxFrameSlot() }
    private var txRingCursor: Int = 0
    private var txRingByFID: [UInt32: Int] = [:]
    private var txReliableLane0: [UInt32: PendingReliable] = [:]
    private var txReliableLane1: [UInt32: PendingReliable] = [:]

    // Non-blocking zero-copy token-bucket pacer (ioThread only):
    // Priority 0: pacerRetxQ (video NACK retransmits)
    // Priority 1: pacerVideoQ (video shards + their own interleaved FEC parity immediately behind)
    // Priority 2: pacerBulkQ (Lane 1 file packets with fair-share interleaving)
    private var pacerRetxQ: [PacedItem] = []
    private var pacerRetxHead: Int = 0
    private var pacerVideoQ: [PacedItem] = []
    private var pacerVideoHead: Int = 0
    private var pacerBulkQ: [PacedItem] = []
    private var pacerBulkHead: Int = 0
    private var pacerVideoBytes: Int = 0
    private var pacerBulkBytes: Int = 0
    private var pacerTokensBytes: Double = 0
    private var pacerLastRefillNs: UInt64 = 0
    private var pacingRateMbps: Double = 30.0
    private var drainUntilNs: UInt64 = 0
    private var pacerVideoBurstCounter: Int = 0

    // Adaptive staggered audio redundancy & RX dedup (ioThread only)
    private var pendingAudioDups: [(sendAtNs: UInt64, wireBytes: Data)] = []
    private var highestAudioSeq: UInt32 = 0
    private var audioSeenMask: UInt32 = 0

    // Lane 1 scavenger congestion control (ioThread only)
    private var lane1Cwnd: Int = 24
    private var lane1HighestAcked: UInt32 = 0
    private var lane1AckCounter: Int = 0
    private var bulkLanPaceMbps: Double = 120.0

    private var lane0RxExpected: UInt32 = 1
    private var lane0OOO: [UInt32: (TLMType, UInt16, UInt16, Data)] = [:]
    private var lane0FragBuf: [UInt8: [Int: Data]] = [:] // msgType -> fragIdx -> chunk
    private var lane0FragTotal: [UInt8: Int] = [:]

    private var lane1RxExpected: UInt32 = 1
    private var lane1OOO: [UInt32: (TLMType, Data)] = [:]
    private var txPendingFileEnds: [UInt64: UInt32] = [:]
    // Accessed exclusively on fileIOQueue.
    private var incomingFiles: [UInt64: TLIncomingFile] = [:]

    // Reusable 12-slot RX video frame pool (covers 200ms @ 60fps for 120ms WAN + NACK RTT!)
    private let framePool: [TLFrameBuffer] = (0..<12).map { _ in TLFrameBuffer() }
    private var highestCompletedFrameID: UInt32 = 0
    private var completedFrameMask: UInt32 = 0
    // Frame prefix bits 1...7 carry distance to the previous reference.
    // Zero means independent or legacy. Only buffer frames with a real gap.
    private struct ReadyFrame {
        let id: UInt32
        let reference: UInt32
        let key: Bool
        let disposable: Bool
        let bytes: Data
        let pts: UInt64
        let token: UInt32
        let timing: FrameStageTimestamps?
        let readyNs: UInt64
    }
    private var readyFrames: [ReadyFrame] = []
    private var txReference: UInt32 = 0
    private var rxReference: UInt32 = 0
    private var lastVideoPacketNs: UInt64 = 0
    private var lastProbedReference: UInt32 = 0
    private var lastDelivered: UInt32 = 0
    private var waitingForIDR = false
    private var lastIDRRequestNs: UInt64 = 0
    private var txNeedsIDR = false
    private var encoderNeedsIDR = false
    private var queuedKeyBytes = 0
    // Start with one RTT sample for a large keyframe. Keep enough credit for a
    // normal bandwidth-delay product but don't fill a sleeping Wi-Fi AP.
    private var keyProbe: (startNs: UInt64, byteLimit: UInt64)?
    private var keyBurst: TLKeyBurst?
    private var keyBackoffUntilNs: UInt64 = 0
    private var keyDrainUntilNs: UInt64 = 0

    // Lock-free telemetry / ABR state (ioThread only, synced periodically)
    private var targetBitrateMbps: Double = 24.0
    private var lastEmittedBitrateMbps: Double = 24.0
    private var activeFecK: Int = 0
    private var observedRemoteLossPct: Double = 0.0
    private var lastFeedbackLossPct: Double = 0.0
    private var lastDeliveryMbps: Double = 0.0
    private var smoothedDeliveryMbps: Double = 0.0
    private var fastRttMs: Double = 0
    private var smoothedRttMs: Double = 0
    private var minRttMs: Double = 9999
    private var lastRttMs: Double = 0
    private var prevRttQueue: Double = 0
    private var rxOwdHasPrev: Bool = false
    private var rxOwdPrevTxTick: UInt8 = 0
    private var rxOwdPrevRxNs: UInt64 = 0
    private var rxOwdTrendMs: Double = 0.0
    private var owdTrendMs: Double = 0.0
    private var prevOwdTrendMs: Double = 0.0
    private var rttSamples: [(ns: UInt64, rtt: Double)] = []
    private var recent5Rtts: [Double] = []
    // IO-thread counters are published at the existing loop lock, never locked
    // per packet. Unlike ABR's txTotalBytesSession, include ACKs and probes.
    private var sentDatagramBytes: UInt64 = 0
    private var trafficSnapshot: (session: UInt32, rx: UInt64, tx: UInt64)?
    var sessionTraffic: (session: UInt32, rx: UInt64, tx: UInt64)? {
        lock.withLock { sessionActive ? trafficSnapshot : nil }
    }

    private var txBytesLocal: UInt64 = 0
    private var rxBytesLocal: UInt64 = 0
    private var rxFeedbackBytes: UInt64 = 0
    private var txTotalBytesSession: UInt64 = 0
    private var txAckedBytesSession: UInt64 = 0
    private var confirmedBytes: UInt64 = 0
    private var rxTotalBytesSession: UInt64 = 0
    private var lastRxTotalKB16: UInt16 = 0
    private var hasRxTotalKB16: Bool = false
    private var lastFeedbackRxNs: UInt64 = 0
    private var lastTxWireNs: UInt64 = 0
    private var framesSentLocal: UInt64 = 0
    private var framesRecvLocal: UInt64 = 0
    private var kfReqLocal: UInt64 = 0
    private var rxVideoUniquePkts: UInt64 = 0
    private var rxVideoMissingPkts: UInt64 = 0
    private var rxFecHealedWindow: UInt64 = 0
    private var lastStatsNs: UInt64 = 0
    private var lastAbrNs: UInt64 = 0
    private var lastFeedbackNs: UInt64 = 0
    private var lastPingNs: UInt64 = 0
    private var lastPeerActivityNs: UInt64 = 0
    private var cleanStreak = 0
    private var lossStreak = 0
    private var pingSeq: UInt32 = 1
    private var pendingPings: [UInt32: UInt64] = [:]
    private var ctrlEncTxSeq: UInt32 = 1
    private var ctrlEncRxMaxSeq: UInt32 = 0

    deinit { stopHost() }

    // MARK: - Configuration

    func setDeviceID(_ id: String) { lock.lock(); deviceID = id.isEmpty ? identity.deviceID : id; lock.unlock() }
    func setDownloadDir(path: String) { lock.lock(); downloadDir = path; lock.unlock() }
    func setDisplays(_ list: [DisplayInfo]) { lock.lock(); displays = list; lock.unlock() }
    func setEncryptionEnabled(_ enabled: Bool) { /* TailLink always encrypts */ }
    func setFeatureToggles(_ t: TLFeatureToggles) { lock.lock(); toggles = t; lock.unlock(); wakePipe.wake() }
    func setAllowLoopbackAutoPair(_ allow: Bool) { lock.lock(); allowLoopbackAutoPair = allow; lock.unlock() }

    func generatePairingCode() -> ActivePairingCode {
        let code = TailLinkSecurity.generatePairingCode()
        lock.lock()
        activePairingCode = code
        lock.unlock()
        return code
    }

    func currentPairingCode() -> ActivePairingCode? {
        lock.lock()
        defer { lock.unlock() }
        if let c = activePairingCode, c.expiresAt > Date(), c.failedAttempts < 5 {
            return c
        }
        activePairingCode = nil
        return nil
    }

    func clearPairingCode() {
        lock.lock()
        activePairingCode = nil
        lock.unlock()
    }

    func isPairingPending(requestID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingPairSessions[requestID] != nil
    }

    private func removePendingPairingSessions(forClientEdPub clientEdPub: String) -> Bool {
        lock.lock()
        let before = pendingPairSessions.count
        pendingPairSessions = pendingPairSessions.filter { $0.value.clientEdPub != clientEdPub }
        let removed = pendingPairSessions.count != before
        lock.unlock()
        return removed
    }

    func approvePairing(requestID: String, allow: Bool) {
        lock.lock()
        guard var sess = pendingPairSessions[requestID] else { lock.unlock(); return }
        sess.status = allow ? "approved" : "denied"
        pendingPairSessions[requestID] = sess
        let clientName = sess.clientName
        let clientEdPub = sess.clientEdPub
        if allow {
            pendingPairSessions = pendingPairSessions.filter {
                $0.key == requestID || $0.value.clientEdPub != clientEdPub
            }
        }
        lock.unlock()
        if allow {
            _ = trustStore.trust(name: clientName, pubKeyB64: clientEdPub, viaTailscale: false)
            onTrustedPeersChanged?()
            onPairingResolved?(clientEdPub)
        }
    }

    func setQuality(_ cfg: QualityConfig) {
        lock.lock()
        quality = cfg
        lock.unlock()
        wakePipe.wake()
    }

    // MARK: - Host Lifecycle

    func startHost(port: UInt16 = 7788, udpPort: UInt16 = 0, pin: String = "") -> Result<UInt16, TailDeskError> {
        stopHost()
        lock.lock()
        role = "host"
        state = "listening"
        configuredHostUDPPort = udpPort
        lock.unlock()

        do {
            if udpPort > 0 {
                try Self.probeUDPPort(udpPort)
            }
            let srv = try TailLinkSignalingServer(
                port: port,
                onHealth: { [weak self] in
                    guard let self else { return ["ok": false] }
                    return self.buildHealthDict()
                },
                onConnect: { [weak self] req, peerIP, localIP in
                    guard let self else {
                        return TailLinkConnectResponse(ok: false, sessionID: "", hostPubKey: "", hostUDPPort: 0, maxPayload: 1172, displays: [], encrypt: true, error: "Engine stopped")
                    }
                    return self.handleIncomingConnect(req, peerIP: peerIP, localIP: localIP)
                },
                onPairInit: { [weak self] req, peerIP, localIP in
                    guard let self else {
                        return TailLinkPairInitResponse(ok: false, requestID: "", hostName: "", hostEdPub: "", hostNonce: "", hostSig: "", sasCode: "", error: "Engine stopped")
                    }
                    return self.handlePairInit(req, peerIP: peerIP, localIP: localIP)
                },
                onPairComplete: { [weak self] req, peerIP, localIP in
                    guard let self else {
                        return TailLinkPairCompleteResponse(ok: false, status: "expired", hostProof: nil, hostName: nil, hostEdPub: nil, error: "Engine stopped")
                    }
                    return self.handlePairComplete(req, peerIP: peerIP, localIP: localIP)
                }
            )
            lock.lock(); signalingServer = srv; lock.unlock()
            if udpPort > 0 {
                onState?("listening", L10n.t("Listening on TCP \(srv.port) / UDP \(udpPort) (TailLink)", "等待连接 (TCP \(srv.port) / UDP \(udpPort) · TailLink)"))
            } else {
                onState?("listening", L10n.t("Listening on port \(srv.port) (TailLink)", "等待连接 (端口 \(srv.port) · TailLink)"))
            }
            return .success(srv.port)
        } catch let e as TailDeskError {
            lock.lock()
            configuredHostUDPPort = 0
            role = "idle"
            state = "idle"
            lock.unlock()
            return .failure(e)
        } catch {
            lock.lock()
            configuredHostUDPPort = 0
            role = "idle"
            state = "idle"
            lock.unlock()
            return .failure(TailDeskError(message: error.localizedDescription))
        }
    }

    func stopHost() {
        lock.lock()
        let srv = signalingServer
        signalingServer = nil
        configuredHostUDPPort = 0
        lock.unlock()
        srv?.stop()
        disconnect()
        lock.lock()
        role = "idle"
        state = "idle"
        lock.unlock()
        onState?("idle", L10n.t("Host service stopped", "已停止被控服务"))
    }

    private func buildHealthDict() -> [String: Any] {
        lock.lock()
        let dList = displays
        let udpPort = configuredHostUDPPort
        lock.unlock()
        let encDisplays = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(dList))) ?? []
        let info = HostEnvironment.localInfo()
        return [
            "ok": true,
            "name": info.hostname,
            "version": info.version,
            "proto_version": TailLinkSecurity.protocolVersion,
            "arch": info.arch,
            "displays": encDisplays,
            "pin_required": false,
            "device_id": identity.deviceID,
            "ed_pub": identity.publicKeyBase64,
            "proto": TailLinkSecurity.protocolName,
            "udp_port": Int(udpPort),
        ]
    }

    private func handlePairInit(_ req: TailLinkPairInitRequest, peerIP: String, localIP: String) -> TailLinkPairInitResponse {
        guard req.protoVersion == TailLinkSecurity.protocolVersion else {
            return TailLinkPairInitResponse(
                ok: false, requestID: "", hostName: "", hostEdPub: "", hostNonce: "", hostSig: "", sasCode: "",
                error: L10n.t("Protocol version mismatch (expected v\(TailLinkSecurity.protocolVersion)); please update both TailDesk apps.",
                              "协议版本不一致（需要 v\(TailLinkSecurity.protocolVersion)），请升级两侧 TailDesk。")
            )
        }
        guard let clientFP = TailLinkSecurity.fingerprint(pubKeyB64: req.clientEdPub),
              !req.clientNonce.isEmpty else {
            return TailLinkPairInitResponse(ok: false, requestID: "", hostName: "", hostEdPub: "", hostNonce: "", hostSig: "", sasCode: "", error: "Invalid client identity")
        }
        let initDigest = Data(SHA256.hash(data: Data("TailLink-pair-init:\(req.clientEdPub):\(req.clientNonce)".utf8)))
        guard TailLinkSecurity.verify(pubKeyB64: req.clientEdPub, signatureB64: req.clientSig, label: "client-pair-init", transcript: initDigest) else {
            return TailLinkPairInitResponse(ok: false, requestID: "", hostName: "", hostEdPub: "", hostNonce: "", hostSig: "", sasCode: "", error: "Invalid client signature")
        }

        let requestID = UUID().uuidString
        let hostNonce = TailLinkSecurity.randomNonceBase64()
        let hostEdPub = identity.publicKeyBase64
        let hostName = HostEnvironment.localInfo().hostname
        let transcript = TailLinkSecurity.transcriptHash(
            clientEdPubB64: req.clientEdPub,
            hostEdPubB64: hostEdPub,
            clientX25519B64: "",
            hostX25519B64: "",
            sessionID: requestID,
            clientNonce: req.clientNonce,
            hostNonce: hostNonce
        )
        let sas = TailLinkSecurity.sasCode6(transcript: transcript)
        let hostSig = TailLinkSecurity.sign(privateKey: identity.privateKey, label: "host-pair-init", transcript: transcript)

        let sess = PendingPairSession(
            requestID: requestID,
            mode: req.mode,
            clientName: req.clientName.isEmpty ? peerIP : req.clientName,
            clientEdPub: req.clientEdPub,
            clientNonce: req.clientNonce,
            hostNonce: hostNonce,
            transcript: transcript,
            sasCode: sas,
            createdAt: Date(),
            status: "pending"
        )
        lock.lock()
        // Prune expired requests (>120s)
        let cutoff = Date().addingTimeInterval(-120)
        pendingPairSessions = pendingPairSessions.filter { $0.value.createdAt > cutoff }
        pendingPairSessions[requestID] = sess
        lock.unlock()

        if req.mode == "sas" {
            let uiReq = PendingPairingRequest(
                id: requestID,
                clientName: sess.clientName,
                clientDeviceID: clientFP,
                clientPubKeyB64: req.clientEdPub,
                sasCode: sas,
                createdAt: sess.createdAt
            )
            onPairingRequest?(uiReq)
        }
        return TailLinkPairInitResponse(
            ok: true,
            requestID: requestID,
            hostName: hostName,
            hostEdPub: hostEdPub,
            hostNonce: hostNonce,
            hostSig: hostSig,
            sasCode: sas,
            error: nil
        )
    }

    private func handlePairComplete(_ req: TailLinkPairCompleteRequest, peerIP: String, localIP: String) -> TailLinkPairCompleteResponse {
        lock.lock()
        guard let sess = pendingPairSessions[req.requestID],
              sess.clientEdPub == req.clientEdPub else {
            lock.unlock()
            return TailLinkPairCompleteResponse(ok: false, status: "expired", hostProof: nil, hostName: nil, hostEdPub: nil, error: L10n.t("Pairing request expired", "配对请求已过期"))
        }
        if Date().timeIntervalSince(sess.createdAt) > 120 {
            pendingPairSessions.removeValue(forKey: req.requestID)
            lock.unlock()
            return TailLinkPairCompleteResponse(ok: false, status: "expired", hostProof: nil, hostName: nil, hostEdPub: nil, error: L10n.t("Pairing request expired", "配对请求已过期"))
        }

        let hostName = HostEnvironment.localInfo().hostname
        let hostEdPub = identity.publicKeyBase64

        if sess.mode == "sas" {
            let st = sess.status
            if st == "approved" || st == "denied" {
                pendingPairSessions.removeValue(forKey: req.requestID)
            }
            lock.unlock()
            return TailLinkPairCompleteResponse(
                ok: st == "approved",
                status: st,
                hostProof: nil,
                hostName: st == "approved" ? hostName : nil,
                hostEdPub: st == "approved" ? hostEdPub : nil,
                error: st == "denied" ? L10n.t("Pairing denied by host", "被控端已拒绝配对") : nil
            )
        }

        // Mode == "code": release `lock` before acquiring `pairCodeVerifyLock` (strict lock order: pairCodeVerifyLock -> lock).
        lock.unlock()
        pairCodeVerifyLock.lock()
        defer { pairCodeVerifyLock.unlock() }

        lock.lock()
        guard let curSess = pendingPairSessions[req.requestID],
              curSess.clientEdPub == req.clientEdPub,
              Date().timeIntervalSince(curSess.createdAt) <= 120 else {
            lock.unlock()
            return TailLinkPairCompleteResponse(ok: false, status: "expired", hostProof: nil, hostName: nil, hostEdPub: nil, error: L10n.t("Pairing request expired", "配对请求已过期"))
        }
        guard let code = activePairingCode, code.expiresAt > Date(), code.failedAttempts < 5 else {
            activePairingCode = nil
            lock.unlock()
            return TailLinkPairCompleteResponse(ok: false, status: "expired", hostProof: nil, hostName: nil, hostEdPub: nil, error: L10n.t("No active pairing code on host (generate one in Settings)", "被控端未生成配对码或已过期，请在设置中重新生成"))
        }
        guard let clientProof = req.codeProof, !clientProof.isEmpty else {
            lock.unlock()
            return TailLinkPairCompleteResponse(ok: false, status: "invalid_code", hostProof: nil, hostName: nil, hostEdPub: nil, error: L10n.t("Missing pairing proof", "缺少配对校验"))
        }
        let codeVal = code.normalized
        let salt = Data("\(curSess.clientNonce):\(curSess.hostNonce)".utf8)
        let transcript = curSess.transcript
        lock.unlock()

        // Run slow PBKDF2 outside `lock` (still serialized by `pairCodeVerifyLock`).
        let expectedClientProof = TailLinkSecurity.pairingProof(code: codeVal, salt: salt, label: "client-code-proof", transcript: transcript)
        if !TailLinkSecurity.constantTimeEqual(clientProof, expectedClientProof) {
            lock.lock()
            if var cur = activePairingCode, cur.normalized == codeVal {
                cur.failedAttempts += 1
                if cur.failedAttempts >= 5 {
                    activePairingCode = nil
                } else {
                    activePairingCode = cur
                }
            }
            lock.unlock()
            return TailLinkPairCompleteResponse(ok: false, status: "invalid_code", hostProof: nil, hostName: nil, hostEdPub: nil, error: L10n.t("Invalid pairing code", "配对码错误"))
        }

        let hostProof = TailLinkSecurity.pairingProof(code: codeVal, salt: salt, label: "host-code-proof", transcript: transcript)
        lock.lock()
        // Atomically verify & consume the one-time code and session under lock.
        guard let activeNow = activePairingCode, activeNow.normalized == codeVal, activeNow.expiresAt > Date(),
              pendingPairSessions.removeValue(forKey: req.requestID) != nil else {
            lock.unlock()
            return TailLinkPairCompleteResponse(ok: false, status: "expired", hostProof: nil, hostName: nil, hostEdPub: nil, error: L10n.t("Pairing code already used or expired", "配对码已使用或已过期"))
        }
        activePairingCode = nil
        pendingPairSessions = pendingPairSessions.filter { $0.value.clientEdPub != curSess.clientEdPub }
        lock.unlock()

        _ = trustStore.trust(name: curSess.clientName, pubKeyB64: curSess.clientEdPub, viaTailscale: false)
        onTrustedPeersChanged?()
        onPairingResolved?(curSess.clientEdPub)
        return TailLinkPairCompleteResponse(
            ok: true,
            status: "approved",
            hostProof: hostProof,
            hostName: hostName,
            hostEdPub: hostEdPub,
            error: nil
        )
    }

    private func handleIncomingConnect(_ req: TailLinkConnectRequest, peerIP: String, localIP: String) -> TailLinkConnectResponse {
        guard req.protoVersion == TailLinkSecurity.protocolVersion else {
            return TailLinkConnectResponse(
                ok: false, protoVersion: TailLinkSecurity.protocolVersion, pairingRequired: false,
                sessionID: "", hostPubKey: "", hostUDPPort: 0, maxPayload: 1172, displays: [], encrypt: true,
                error: L10n.t("Peer protocol version v\(req.protoVersion) is incompatible (requires v\(TailLinkSecurity.protocolVersion)). Please update both TailDesk apps.",
                              "对端协议版本 (v\(req.protoVersion)) 不兼容（需要 v\(TailLinkSecurity.protocolVersion)），请升级两侧 TailDesk。")
            )
        }

        guard let clientFP = TailLinkSecurity.fingerprint(pubKeyB64: req.clientEdPub),
              !req.clientNonce.isEmpty,
              !req.clientSig.isEmpty else {
            return TailLinkConnectResponse(
                ok: false, sessionID: "", hostPubKey: "", hostUDPPort: 0, maxPayload: 1172,
                displays: [], encrypt: true,
                error: L10n.t("Missing client device identity", "缺少客户端设备身份")
            )
        }

        // Verify caller actually owns `clientEdPub`
        let initDigest = Data(SHA256.hash(data: Data("TailLink-connect:\(req.clientEdPub):\(req.clientPubKey):\(req.clientNonce)".utf8)))
        guard TailLinkSecurity.verify(pubKeyB64: req.clientEdPub, signatureB64: req.clientSig, label: "client-connect", transcript: initDigest) else {
            return TailLinkConnectResponse(
                ok: false, sessionID: "", hostPubKey: "", hostUDPPort: 0, maxPayload: 1172,
                displays: [], encrypt: true,
                error: L10n.t("Client identity signature verification failed", "客户端身份签名校验失败")
            )
        }

        lock.lock()
        let allowLoopback = allowLoopbackAutoPair
        let policyRaw = hostAccessPolicyRaw
        let guardTakeover = confirmSessionTakeover
        let currentlyActive = sessionActive
        let currentPeerPub = activePeerEdPub
        let currentPeerName = activePeerName
        lock.unlock()

        // Trust check:
        // 1) Already pinned trusted peer (works on both LAN and Tailscale)
        // 2) Verified own-account Tailscale peer (queried directly from `tailscale status --json`, NOT IP prefix!) -> seamless auto-pair!
        // 3) Local single-Mac `--dev-host` loopback (`127.0.0.1` <-> `127.0.0.1`)
        // 4) Otherwise (unpaired LAN device) -> MANDATORY PAIRING!
        var viaTailscale = false
        let isLoopbackPeer = allowLoopback && (peerIP == "127.0.0.1" || peerIP == "::1") && (localIP == "127.0.0.1" || localIP == "::1")
        let alreadyTrusted = trustStore.isTrusted(pubKeyB64: req.clientEdPub)
        if alreadyTrusted {
            trustStore.touch(pubKeyB64: req.clientEdPub)
            if removePendingPairingSessions(forClientEdPub: req.clientEdPub) {
                onPairingResolved?(req.clientEdPub)
            }
        } else {
            let tsCheck = TailscalePeerVerifier.shared.verifyOwnTailscalePeer(peerIP: peerIP, localIP: localIP)
            if tsCheck.verified {
                viaTailscale = true
                let resolvedName = req.clientName.isEmpty ? (tsCheck.hostName ?? clientFP) : req.clientName
                _ = trustStore.trust(name: resolvedName, pubKeyB64: req.clientEdPub, viaTailscale: true)
                _ = removePendingPairingSessions(forClientEdPub: req.clientEdPub)
                onTrustedPeersChanged?()
                onPairingResolved?(req.clientEdPub)
            } else if isLoopbackPeer {
                // Single-Mac dev-host loopback test mode only
            } else {
                return TailLinkConnectResponse(
                    ok: false,
                    protoVersion: TailLinkSecurity.protocolVersion,
                    pairingRequired: true,
                    sessionID: "",
                    hostName: HostEnvironment.localInfo().hostname,
                    hostEdPub: identity.publicKeyBase64,
                    hostPubKey: "",
                    hostUDPPort: 0,
                    maxPayload: 1420,
                    displays: [],
                    encrypt: true,
                    error: L10n.t("Pairing required on LAN", "局域网首次连接需要配对")
                )
            }
        }

        let resolvedPeerName = req.clientName.isEmpty ? clientFP : req.clientName
        guard req.clientUDPPort > 0 else {
            return TailLinkConnectResponse(
                ok: false,
                protoVersion: TailLinkSecurity.protocolVersion,
                pairingRequired: false,
                sessionID: "",
                hostName: HostEnvironment.localInfo().hostname,
                hostEdPub: identity.publicKeyBase64,
                hostPubKey: "",
                hostUDPPort: 0,
                maxPayload: 1172,
                displays: [],
                encrypt: true,
                error: L10n.t("Invalid client UDP port", "无效的客户端 UDP 端口")
            )
        }

        // Multi-client takeover guard: avoid silently kicking another active controller unless explicitly confirmed.
        if guardTakeover && currentlyActive && !req.forceTakeover && !currentPeerPub.isEmpty && currentPeerPub != req.clientEdPub {
            return TailLinkConnectResponse(
                ok: false,
                protoVersion: TailLinkSecurity.protocolVersion,
                pairingRequired: false,
                sessionID: "",
                hostName: HostEnvironment.localInfo().hostname,
                hostEdPub: identity.publicKeyBase64,
                hostPubKey: "",
                hostUDPPort: 0,
                maxPayload: 1172,
                displays: [],
                encrypt: true,
                sessionBusy: true,
                activePeerName: currentPeerName.isEmpty ? L10n.t("another device", "另一台设备") : currentPeerName,
                error: "SESSION_BUSY"
            )
        }

        // Host access policy: optionally require explicit local confirmation on every incoming connection.
        var sessionViewOnly = (policyRaw == "view_only")
        if policyRaw == "ask_every_time", !isLoopbackPeer, let askCB = onSessionApprovalRequest {
            final class DecisionBox: @unchecked Sendable {
                private let lock = NSLock()
                private var resolved = false
                private var value: String = "deny"
                func setOnce(_ v: String) -> Bool {
                    lock.lock(); defer { lock.unlock() }
                    guard !resolved else { return false }
                    resolved = true
                    value = v
                    return true
                }
                func get() -> String {
                    lock.lock(); defer { lock.unlock() }
                    return value
                }
            }
            let box = DecisionBox()
            let sem = DispatchSemaphore(value: 0)
            let reqID = UUID().uuidString
            askCB(reqID, resolvedPeerName, clientFP, viaTailscale) { decision in
                if box.setOnce(decision) {
                    sem.signal()
                }
            }
            let waited = sem.wait(timeout: .now() + 25.0)
            if waited != .success {
                _ = box.setOnce("deny")
                onSessionApprovalTimeout?(reqID)
            }
            let finalDecision = box.get()
            if waited != .success || finalDecision == "deny" {
                return TailLinkConnectResponse(
                    ok: false,
                    protoVersion: TailLinkSecurity.protocolVersion,
                    pairingRequired: false,
                    sessionID: "",
                    hostName: HostEnvironment.localInfo().hostname,
                    hostEdPub: identity.publicKeyBase64,
                    hostPubKey: "",
                    hostUDPPort: 0,
                    maxPayload: 1172,
                    displays: [],
                    encrypt: true,
                    error: waited == .success
                        ? L10n.t("Connection declined by host user", "被控端用户拒绝了本次连接")
                        : L10n.t("Host approval timed out", "等待被控端确认超时")
                )
            }
            if finalDecision == "view_only" {
                sessionViewOnly = true
            }
        }

        // Serialize session teardown + startup so concurrent /taillink/connect calls can never leak UDP FDs or spawn dual ioLoops.
        sessionLifecycleLock.lock()
        defer { sessionLifecycleLock.unlock() }

        lock.lock()
        let hostStillRunning = (signalingServer != nil)
        let targetUDPPort = configuredHostUDPPort
        let activeNow = sessionActive
        let peerPubNow = activePeerEdPub
        let peerNameNow = activePeerName
        let guardNow = confirmSessionTakeover
        let dListNow = displays
        lock.unlock()

        guard hostStillRunning else {
            return TailLinkConnectResponse(
                ok: false, sessionID: "", hostPubKey: "", hostUDPPort: 0, maxPayload: 1172,
                displays: [], encrypt: true,
                error: L10n.t("Host service stopped", "被控服务已停止")
            )
        }
        if guardNow && activeNow && !req.forceTakeover && !peerPubNow.isEmpty && peerPubNow != req.clientEdPub {
            return TailLinkConnectResponse(
                ok: false,
                protoVersion: TailLinkSecurity.protocolVersion,
                pairingRequired: false,
                sessionID: "",
                hostName: HostEnvironment.localInfo().hostname,
                hostEdPub: identity.publicKeyBase64,
                hostPubKey: "",
                hostUDPPort: 0,
                maxPayload: 1172,
                displays: [],
                encrypt: true,
                sessionBusy: true,
                activePeerName: peerNameNow.isEmpty ? L10n.t("another device", "另一台设备") : peerNameNow,
                error: "SESSION_BUSY"
            )
        }

        stopSessionUnlocked()

        let (priv, pubB64) = TailLinkSessionCipher.generateKeyPair()
        let sessionID = UUID().uuidString
        let hostNonce = TailLinkSecurity.randomNonceBase64()
        let hostEdPub = identity.publicKeyBase64
        let transcript = TailLinkSecurity.transcriptHash(
            clientEdPubB64: req.clientEdPub,
            hostEdPubB64: hostEdPub,
            clientX25519B64: req.clientPubKey,
            hostX25519B64: pubB64,
            sessionID: sessionID,
            clientNonce: req.clientNonce,
            hostNonce: hostNonce
        )
        let hostSig = TailLinkSecurity.sign(privateKey: identity.privateKey, label: "host-connect", transcript: transcript)

        guard let derivedCipher = TailLinkSessionCipher.derive(
            localPrivateKey: priv,
            peerPublicKeyBase64: req.clientPubKey,
            sessionID: sessionID,
            isHost: true,
            transcriptHash: transcript
        ) else {
            return TailLinkConnectResponse(
                ok: false, sessionID: "", hostPubKey: "", hostUDPPort: 0, maxPayload: 1172,
                displays: [], encrypt: true,
                error: L10n.t("Key agreement failed", "密钥协商失败")
            )
        }

        let tag = derivedCipher.sessionTag
        let cKey = (derivedCipher.ctrlKey0, derivedCipher.ctrlKey1)
        // A production host receiving a connection from loopback (127.0.0.1 / ::1) when not in
        // `--dev-host` mode is behind a local tunnel/proxy (e.g. FlClash Tailscale inbound),
        // whose outer WireGuard MTU is 1280 bytes -> clamp payload to 1172 so video shards fit!
        let isProxiedLoopback = !allowLoopback && (peerIP == "127.0.0.1" || peerIP == "::1")
        let hostMTU = (viaTailscale || isTailscaleIP(peerIP) || isProxiedLoopback) ? 1172 : 1420
        let mtuPayload = req.maxPayload.map { max(800, min(hostMTU, $0)) } ?? hostMTU
        // Keep the host UDP socket unconnected until the first cryptographically authenticated
        // client datagram arrives, so symmetric NATs / FlClash Tailscale proxies that rewrite
        // the client's UDP source IP or port seamlessly latch instead of being dropped.
        var hostSocketFamily: Int32 = AF_INET6
        var opened = Self.openUDPSocket(localPort: targetUDPPort, connectHost: nil, connectPort: 0, preferIPv6: true)
        if opened == nil {
            hostSocketFamily = AF_INET
            opened = Self.openUDPSocket(localPort: targetUDPPort, connectHost: nil, connectPort: 0, preferIPv6: false)
        }
        guard let (fd, localUDPPort) = opened else {
            return TailLinkConnectResponse(
                ok: false, sessionID: "", hostPubKey: "", hostUDPPort: 0, maxPayload: mtuPayload,
                displays: [], encrypt: true,
                error: targetUDPPort > 0
                    ? L10n.t("Failed to bind UDP port \(targetUDPPort)", "无法绑定 UDP 端口 \(targetUDPPort)")
                    : L10n.t("Failed to open UDP socket", "无法创建 UDP 通道")
            )
        }
        let initialPeer = Self.resolveUDPAddress(host: peerIP, port: req.clientUDPPort, family: hostSocketFamily)

        lock.lock()
        activePeerEdPub = req.clientEdPub
        activePeerName = resolvedPeerName
        if let initQ = req.initialQuality {
            quality = initQ
        }
        lock.unlock()

        onHostInitialOptions?(req.initialQuality, req.hideRemoteCursor)
        onHostPeerConnected?(resolvedPeerName, clientFP, sessionViewOnly)
        startSession(
            fd: fd,
            cipher: derivedCipher,
            tag: tag,
            ctrlKey: cKey,
            payloadMTU: mtuPayload,
            isHost: true,
            filePeer: req.clientEdPub,
            peerLabel: "\(peerIP):\(req.clientUDPPort)",
            udpAlreadyConnected: false,
            initialPeerAddr: initialPeer
        )
        return TailLinkConnectResponse(
            ok: true,
            protoVersion: TailLinkSecurity.protocolVersion,
            pairingRequired: false,
            sessionID: sessionID,
            hostName: HostEnvironment.localInfo().hostname,
            hostEdPub: hostEdPub,
            hostPubKey: pubB64,
            hostNonce: hostNonce,
            hostSig: hostSig,
            hostUDPPort: localUDPPort,
            maxPayload: mtuPayload,
            displays: dListNow,
            encrypt: true,
            viaTailscale: viaTailscale,
            viewOnly: sessionViewOnly,
            error: nil
        )
    }

    func setHostGovernance(accessPolicyRaw: String, confirmTakeover: Bool) {
        lock.lock()
        hostAccessPolicyRaw = accessPolicyRaw
        confirmSessionTakeover = confirmTakeover
        lock.unlock()
    }

    // MARK: - Client Lifecycle & Pairing A

    func connectClient(
        host: String,
        port: UInt16,
        pin: String = "",
        encrypt: Bool? = nil,
        forceTakeover: Bool = false,
        initialQuality: QualityConfig? = nil,
        hideRemoteCursor: Bool? = nil
    ) -> Result<TailLinkConnectResponse, TailDeskError> {
        stopSession()
        lock.lock()
        role = "client"
        state = "connecting"
        let allowLoopback = allowLoopbackAutoPair
        lock.unlock()
        onState?("connecting", L10n.t("Connecting to \(host):\(port) (TailLink)…", "正在连接 \(host):\(port) (TailLink)…"))

        // Use an IPv4 socket for literal IPv4 addresses, and a dual-stack AF_INET6 socket
        // (IPV6_V6ONLY=0) for IPv6 literals and hostnames (.local / MagicDNS) so the same
        // local UDP port works regardless of whether TCP signaling connected over IPv4 or IPv6.
        var sin4Check = in_addr()
        let isLiteralIPv4 = host.withCString { inet_pton(AF_INET, $0, &sin4Check) == 1 }
        let useDualStackV6 = !isLiteralIPv4
        guard let (fd, localUDPPort) = Self.openUDPSocket(connectHost: nil, connectPort: 0, preferIPv6: useDualStackV6) else {
            return .failure(TailDeskError(message: L10n.t("Failed to create UDP socket", "无法创建 UDP Socket")))
        }

        let (priv, pubB64) = TailLinkSessionCipher.generateKeyPair()
        let clientEdPub = identity.publicKeyBase64
        let clientNonce = TailLinkSecurity.randomNonceBase64()
        let initDigest = Data(SHA256.hash(data: Data("TailLink-connect:\(clientEdPub):\(pubB64):\(clientNonce)".utf8)))
        let clientSig = TailLinkSecurity.sign(privateKey: identity.privateKey, label: "client-connect", transcript: initDigest)
        let clientHintMTU: Int? = isTailscaleIP(host) ? 1172 : nil
        let req = TailLinkConnectRequest(
            protoVersion: TailLinkSecurity.protocolVersion,
            clientID: identity.deviceID,
            clientName: HostEnvironment.localInfo().hostname,
            clientEdPub: clientEdPub,
            clientPubKey: pubB64,
            clientNonce: clientNonce,
            clientSig: clientSig,
            clientUDPPort: localUDPPort,
            encrypt: true,
            forceTakeover: forceTakeover,
            maxPayload: clientHintMTU,
            initialQuality: initialQuality,
            hideRemoteCursor: hideRemoteCursor
        )

        switch TailLinkSignalingClient.connectWithEndpoint(host: host, port: port, request: req) {
        case .failure(let err):
            Darwin.close(fd)
            return .failure(err)
        case .success(let (resp, ep)):
            guard resp.protoVersion == TailLinkSecurity.protocolVersion else {
                Darwin.close(fd)
                return .failure(TailDeskError(message: L10n.t("Host version mismatch (v\(resp.protoVersion) != v\(TailLinkSecurity.protocolVersion)); please update host.",
                                                              "被控端版本不兼容 (v\(resp.protoVersion))，请升级被控端。")))
            }
            guard resp.hostUDPPort > 0 else {
                Darwin.close(fd)
                return .failure(TailDeskError(message: L10n.t("Host returned invalid UDP port", "被控端返回无效的 UDP 端口")))
            }
            let transcript = TailLinkSecurity.transcriptHash(
                clientEdPubB64: clientEdPub,
                hostEdPubB64: resp.hostEdPub,
                clientX25519B64: pubB64,
                hostX25519B64: resp.hostPubKey,
                sessionID: resp.sessionID,
                clientNonce: clientNonce,
                hostNonce: resp.hostNonce
            )
            guard TailLinkSecurity.verify(pubKeyB64: resp.hostEdPub, signatureB64: resp.hostSig, label: "host-connect", transcript: transcript) else {
                Darwin.close(fd)
                return .failure(TailDeskError(message: L10n.t("Host identity signature verification failed (possible MITM)", "被控端身份签名校验失败（疑似中间人劫持）")))
            }
            // Verify host trust locally: NEVER trust the unauthenticated `resp.viaTailscale` wire flag!
            // Check pinned trust store first to avoid spawning `tailscale status --json` (~170ms) on repeat connects.
            let isLoopback = (ep.peerIP == "127.0.0.1" || ep.peerIP == "::1")
            if trustStore.isTrusted(pubKeyB64: resp.hostEdPub) {
                trustStore.touch(pubKeyB64: resp.hostEdPub)
            } else if !isLoopback && TailscalePeerVerifier.shared.verifyOwnTailscalePeer(peerIP: ep.peerIP, localIP: ep.localIP).verified {
                _ = trustStore.trust(name: resp.hostName.isEmpty ? host : resp.hostName, pubKeyB64: resp.hostEdPub, viaTailscale: true)
            } else if !(allowLoopback && isLoopback) {
                Darwin.close(fd)
                return .failure(TailDeskError(message: "PAIRING_REQUIRED"))
            }
            guard let derived = TailLinkSessionCipher.derive(
                localPrivateKey: priv,
                peerPublicKeyBase64: resp.hostPubKey,
                sessionID: resp.sessionID,
                isHost: false,
                transcriptHash: transcript
            ) else {
                Darwin.close(fd)
                return .failure(TailDeskError(message: L10n.t("Key agreement failed", "密钥协商失败")))
            }
            let tag = derived.sessionTag
            let cKey = (derived.ctrlKey0, derived.ctrlKey1)
            let udpTargetHost = (useDualStackV6 && !ep.isIPv6) ? "::ffff:\(ep.peerIP)" : ep.peerIP
            let udpFamily: Int32 = useDualStackV6 ? AF_INET6 : AF_INET
            guard Self.connectUDPSocket(fd: fd, host: udpTargetHost, port: resp.hostUDPPort, family: udpFamily) else {
                Darwin.close(fd)
                return .failure(TailDeskError(message: L10n.t("Failed to connect UDP peer", "无法建立 UDP 直连")))
            }
            sessionLifecycleLock.lock()
            stopSessionUnlocked()
            startSession(fd: fd, cipher: derived, tag: tag, ctrlKey: cKey, payloadMTU: resp.maxPayload, isHost: false, filePeer: resp.hostEdPub, peerLabel: "\(ep.peerIP):\(resp.hostUDPPort)")
            sessionLifecycleLock.unlock()
            return .success(resp)
        }
    }

    /// Initiates Pairing A (mode = "sas" or "code") and verifies the host's Ed25519 signature over the pairing transcript.
    func startPairing(host: String, port: UInt16, mode: String) -> Result<(requestID: String, sasCode: String, hostName: String, hostEdPub: String, clientNonce: String, hostNonce: String, transcript: Data), TailDeskError> {
        let clientEdPub = identity.publicKeyBase64
        let clientNonce = TailLinkSecurity.randomNonceBase64()
        let initDigest = Data(SHA256.hash(data: Data("TailLink-pair-init:\(clientEdPub):\(clientNonce)".utf8)))
        let sig = TailLinkSecurity.sign(privateKey: identity.privateKey, label: "client-pair-init", transcript: initDigest)
        let req = TailLinkPairInitRequest(
            protoVersion: TailLinkSecurity.protocolVersion,
            mode: mode,
            clientName: HostEnvironment.localInfo().hostname,
            clientEdPub: clientEdPub,
            clientNonce: clientNonce,
            clientSig: sig
        )
        switch TailLinkSignalingClient.pairInit(host: host, port: port, request: req) {
        case .failure(let err):
            return .failure(err)
        case .success(let resp):
            let transcript = TailLinkSecurity.transcriptHash(
                clientEdPubB64: clientEdPub,
                hostEdPubB64: resp.hostEdPub,
                clientX25519B64: "",
                hostX25519B64: "",
                sessionID: resp.requestID,
                clientNonce: clientNonce,
                hostNonce: resp.hostNonce
            )
            guard TailLinkSecurity.verify(pubKeyB64: resp.hostEdPub, signatureB64: resp.hostSig, label: "host-pair-init", transcript: transcript) else {
                return .failure(TailDeskError(message: L10n.t("Host pairing signature invalid", "被控端配对签名无效")))
            }
            let localSAS = TailLinkSecurity.sasCode6(transcript: transcript)
            return .success((resp.requestID, localSAS, resp.hostName, resp.hostEdPub, clientNonce, resp.hostNonce, transcript))
        }
    }

    /// Completes Pairing A: either submits a PBKDF2 proof for an 8-char one-time code, or polls SAS approval.
    func completePairing(
        host: String,
        port: UInt16,
        requestID: String,
        hostName: String,
        hostEdPub: String,
        clientNonce: String,
        hostNonce: String,
        transcript: Data,
        pairingCode: String?
    ) -> Result<String, TailDeskError> {
        let salt = Data("\(clientNonce):\(hostNonce)".utf8)
        let proof: String? = pairingCode.map {
            TailLinkSecurity.pairingProof(code: $0, salt: salt, label: "client-code-proof", transcript: transcript)
        }
        let req = TailLinkPairCompleteRequest(requestID: requestID, clientEdPub: identity.publicKeyBase64, codeProof: proof)
        switch TailLinkSignalingClient.pairComplete(host: host, port: port, request: req) {
        case .failure(let err):
            return .failure(err)
        case .success(let resp):
            if resp.ok && resp.status == "approved" {
                if let respKey = resp.hostEdPub, !respKey.isEmpty, respKey != hostEdPub {
                    return .failure(TailDeskError(message: L10n.t("Host identity changed during pairing (possible MITM)", "配对过程中被控端身份发生变化（疑似中间人）")))
                }
                if let code = pairingCode {
                    let expectedHostProof = TailLinkSecurity.pairingProof(code: code, salt: salt, label: "host-code-proof", transcript: transcript)
                    guard let hp = resp.hostProof, TailLinkSecurity.constantTimeEqual(hp, expectedHostProof) else {
                        return .failure(TailDeskError(message: L10n.t("Host pairing code proof mismatch (possible MITM)", "被控端配对证明不匹配（疑似中间人）")))
                    }
                }
                // Always pin the transcript-verified `hostEdPub` from `startPairing`, never an unauthenticated key from `resp`.
                _ = trustStore.trust(name: resp.hostName ?? hostName, pubKeyB64: hostEdPub, viaTailscale: false)
                return .success("approved")
            }
            if resp.status == "pending" {
                return .success("pending")
            }
            return .failure(TailDeskError(message: resp.error ?? L10n.t("Pairing rejected (\(resp.status))", "配对未通过 (\(resp.status))")))
        }
    }

    func disconnect() {
        stopSession()
        lock.lock()
        let isHosting = signalingServer != nil
        role = isHosting ? "host" : "idle"
        state = isHosting ? "listening" : "idle"
        lock.unlock()
        onState?(isHosting ? "listening" : "idle", isHosting ? L10n.t("Waiting for connections", "等待连接") : L10n.t("Disconnected", "已断开"))
    }

    // MARK: - Session Management

    private func startSession(
        fd: Int32,
        cipher: TailLinkSessionCipher?,
        tag: UInt32,
        ctrlKey: (UInt64, UInt64),
        payloadMTU: Int,
        isHost: Bool,
        filePeer: String,
        peerLabel: String,
        udpAlreadyConnected: Bool = true,
        initialPeerAddr: (sockaddr_storage, socklen_t)? = nil
    ) {
        lock.lock()
        udpFD = fd
        udpConnected = udpAlreadyConnected
        hostPeerLatched = udpAlreadyConnected
        if let initial = initialPeerAddr {
            udpPeerAddr = initial.0
            udpPeerAddrLen = initial.1
        } else {
            udpPeerAddr = sockaddr_storage()
            udpPeerAddrLen = 0
        }
        rxFromAddr = sockaddr_storage()
        rxFromAddrLen = 0
        self.cipher = cipher
        self.sessionTag = tag
        trafficSnapshot = nil
        self.ctrlKey0 = ctrlKey.0
        self.ctrlKey1 = ctrlKey.1
        maxPayload = max(800, min(1440, payloadMTU))
        peerSupportsDynamicMTU = false
        mtuDiscovery = TLPathMTUDiscovery(initialMTU: maxPayload, now: tlNowNs())
        isHostSession = isHost
        sessionActive = true
        running = true
        role = isHost ? "host" : "client"
        state = "connected"
        txVideoQueue.removeAll()
        txAudioQueue.removeAll()
        txLane0Queue.removeAll()
        txLane1Queue.removeAll()
        peerSupportsBulkClipboard = false
        sendingBulkClipboard = false
        pendingMotion = nil
        motionTx = 0
        motionRx = 0
        deferredMotion = nil
        bulkHead = 0
        txLTRAcks.removeAll()
        txRefreshReqPending = false
        encoderNeedsIDR = false
        clipboardMessage.removeAll()
        txLane0Queue.append((.control, Data(#"{"type":"tl_bulk_clip_v1"}"#.utf8)))
        filePeerID = hexSHA256(SHA256.hash(data: Data(filePeer.utf8)))
        peerSupportsFileReceipts = false
        txLane0Queue.append((.control, Data(#"{"type":"tl_file_receipts_v1"}"#.utf8)))
        txLane0Queue.append((.control, Data(#"{"type":"tl_mtu_v1"}"#.utf8)))
        txFileMeta.removeAll()
        let q = quality
        lock.unlock()

        let sessionFileGen = fileIOQueue.sync { () -> UInt64 in
            for (_, f) in incomingFiles { f.abortAndCleanup(keepPartial: true) }
            incomingFiles.removeAll()
            fileIOGen &+= 1
            return fileIOGen
        }
        lock.withLock { activeFileGen = sessionFileGen }

        // Reset ioThread-local state before thread starts.
        nextFrameID = 1
        nextAudioSeq = 1
        lane0TxSeq = 1
        lane1TxSeq = 1
        for slot in txRing { slot.fid = 0; slot.wireLen = 0; slot.parityLen = 0 }
        txRingCursor = 0
        txRingByFID.removeAll(keepingCapacity: true)
        txReliableLane0.removeAll()
        txReliableLane1.removeAll()
        txPendingFileEnds.removeAll()
        lane0RxExpected = 1
        lane0OOO.removeAll()
        lane0FragBuf.removeAll()
        lane0FragTotal.removeAll()
        lane1RxExpected = 1
        lane1OOO.removeAll()
        for slot in framePool { slot.inUse = false }
        highestCompletedFrameID = 0
        completedFrameMask = 0
        readyFrames.removeAll()
        txReference = 0
        rxReference = 0
        lastVideoPacketNs = 0
        lastProbedReference = 0
        lastDelivered = 0
        waitingForIDR = false
        lastIDRRequestNs = 0
        txNeedsIDR = false
        queuedKeyBytes = 0
        keyProbe = nil
        keyBurst = nil
        keyBackoffUntilNs = 0
        keyDrainUntilNs = 0
        targetBitrateMbps = max(q.minBitrateMbps, min(q.maxBitrateMbps, q.preset == .sharp ? 45.0 : (q.preset == .balanced ? 24.0 : 32.0)))
        lastEmittedBitrateMbps = targetBitrateMbps
        activeFecK = 0
        observedRemoteLossPct = 0
        lastFeedbackLossPct = 0
        lastDeliveryMbps = 0
        smoothedDeliveryMbps = 0
        fastRttMs = 0
        smoothedRttMs = 0
        minRttMs = 9999
        lastRttMs = 0
        prevRttQueue = 0
        rxOwdHasPrev = false
        rxOwdPrevTxTick = 0
        rxOwdPrevRxNs = 0
        rxOwdTrendMs = 0.0
        owdTrendMs = 0.0
        prevOwdTrendMs = 0.0
        rttSamples.removeAll()
        recent5Rtts.removeAll()
        txBytesLocal = 0
        rxBytesLocal = 0
        rxFeedbackBytes = 0
        txTotalBytesSession = 0
        sentDatagramBytes = 0
        txAckedBytesSession = 0
        rxTotalBytesSession = 0
        confirmedBytes = 0
        lastRxTotalKB16 = 0
        hasRxTotalKB16 = false
        lastFeedbackRxNs = 0
        lastTxWireNs = 0
        framesSentLocal = 0
        framesRecvLocal = 0
        kfReqLocal = 0
        rxVideoUniquePkts = 0
        rxVideoMissingPkts = 0
        rxFecHealedWindow = 0
        let now = tlNowNs()
        pacerRetxQ.removeAll()
        pacerRetxHead = 0
        pacerVideoQ.removeAll()
        pacerVideoHead = 0
        pacerBulkQ.removeAll()
        pacerBulkHead = 0
        pacerVideoBytes = 0
        pacerBulkBytes = 0
        pacerTokensBytes = Double(10 * maxPayload)
        pacerLastRefillNs = now
        pacingRateMbps = max(10.0, targetBitrateMbps * 1.10)
        drainUntilNs = 0
        pacerVideoBurstCounter = 0
        pendingAudioDups.removeAll()
        highestAudioSeq = 0
        audioSeenMask = 0
        lane1Cwnd = 24
        lane1HighestAcked = 0
        lane1AckCounter = 0
        bulkLanPaceMbps = 120.0
        lastStatsNs = now
        lastAbrNs = now
        lastFeedbackNs = now
        lastPingNs = now - 50_000_000
        lastPeerActivityNs = now
        cleanStreak = 0
        lossStreak = 0
        pingSeq = 1
        pendingPings.removeAll()
        ctrlEncTxSeq = 1
        ctrlEncRxMaxSeq = 0

        let t = Thread { [weak self] in self?.ioLoop() }
        t.name = isHost ? "com.taildesk.taillink.host" : "com.taildesk.taillink.client"
        t.qualityOfService = .userInteractive
        t.start()
        lock.lock(); ioThread = t; lock.unlock()

        onState?("connected", "TailLink (AES-256-GCM · Ed25519) · \(peerLabel)")
    }

    private func stopSession() {
        sessionLifecycleLock.lock()
        defer { sessionLifecycleLock.unlock() }
        stopSessionUnlocked()
    }

    private func stopSessionUnlocked() {
        lock.lock()
        let wasRunning = running
        let fd = udpFD
        let tag = sessionTag
        let ciph = cipher
        let tasks = txFileTasks.values
        txFileTasks.removeAll()
        let remainingTxMeta = txFileMeta
        txFileMeta.removeAll()
        running = false
        sessionActive = false
        udpFD = -1
        cipher = nil
        let thread = ioThread
        ioThread = nil
        activePeerEdPub = ""
        activePeerName = ""
        lock.unlock()

        for task in tasks { task.cancel() }
        for (tid, meta) in remainingTxMeta {
            emitSendResult(tid, meta: meta, error: L10n.t("Disconnected", "连接已断开"))
        }
        fileIOQueue.async { [weak self] in
            guard let self else { return }
            self.fileIOGen &+= 1
            let aborted = Array(self.incomingFiles.values)
            self.incomingFiles.removeAll()
            for f in aborted {
                f.abortAndCleanup(keepPartial: f.receivedBytes > 0)
                self.emitFileEvent([
                    "type": "failed",
                    "transfer_id": f.transferID,
                    "direction": "receive",
                    "file_name": f.fileName,
                    "total_bytes": f.totalBytes,
                    "error": L10n.t("Disconnected", "连接已断开"),
                ])
            }
        }

        if let thread, thread !== Thread.current, thread.isExecuting {
            wakePipe.wake()
            let deadline = tlNowNs() + 300_000_000
            while thread.isExecuting && tlNowNs() < deadline {
                usleep(2000)
            }
        }

        if wasRunning && fd >= 0 {
            // Replay-safe AES-256-GCM encrypted BYE with monotonic sequence numbers (send twice for UDP reliability; distinct nonces).
            let aad = UnsafeMutablePointer<UInt8>.allocate(capacity: kTLHeader)
            let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 128)
            defer { aad.deallocate(); scratch.deallocate() }
            var tagLE = tag.littleEndian
            let byeSeq = max(ctrlEncTxSeq &+ 1, 0x7FFF_0000)
            withUnsafeBytes(of: &tagLE) { raw in
                for attempt in 0..<2 {
                    _ = sendPacket(
                        fd: fd, type: .bye, baseFlags: 0, id: byeSeq &+ UInt32(attempt),
                        payload: raw.baseAddress!, len: 4, cipher: ciph, aadHdr: aad, txScratch: scratch
                    )
                }
            }
            Darwin.close(fd)
        } else if fd >= 0 {
            Darwin.close(fd)
        }
    }

    // MARK: - Public Send APIs

    func sendHEVCFrame(
        data: Data,
        ptsUs: UInt64,
        isKeyframe: Bool,
        isDroppable: Bool = false,
        ltrToken: UInt32 = 0,
        timing: FrameStageTimestamps? = nil
    ) {
        guard !data.isEmpty else { return }
        var droppedBaseFrame = false
        lock.lock()
        guard sessionActive else { lock.unlock(); return }
        if data.count + 64 > kTLMaxFrameBytes {
            if !isDroppable { encoderNeedsIDR = true }
            lock.unlock()
            if !isDroppable { onKeyframeReq?() }
            return
        }
        if encoderNeedsIDR && !isKeyframe { lock.unlock(); return }
        if isKeyframe {
            encoderNeedsIDR = false
            txVideoQueue.removeAll(keepingCapacity: true)
        } else if txVideoQueue.count >= 4 {
            if let index = txVideoQueue.firstIndex(where: { $0.3 }) {
                txVideoQueue.remove(at: index)
            } else if isDroppable {
                lock.unlock()
                return
            } else {
                encoderNeedsIDR = true
                droppedBaseFrame = true
            }
        }
        if !droppedBaseFrame {
            txVideoQueue.append((data, ptsUs, isKeyframe, isDroppable && !isKeyframe, ltrToken, timing))
        }
        lock.unlock()
        wakePipe.wake()
        if droppedBaseFrame {
            onKeyframeReq?()
        }
    }

    func sendControlJSON(_ json: String) {
        let payload = Data(json.utf8)
        if json.contains("clipboard_"),
           let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
           let type = obj["type"] as? String, type.hasPrefix("clipboard_") {
            lock.lock()
            guard sessionActive else { lock.unlock(); return }
            // Pin a whole transfer to one lane even if capabilities arrive mid-copy.
            if type == "clipboard_begin" { sendingBulkClipboard = peerSupportsBulkClipboard }
            // Keep single-datagram text ordered with the user's subsequent Cmd-V.
            let useBulk = type == "clipboard_text" ? (peerSupportsBulkClipboard && payload.count > maxPayload - 32)
                : sendingBulkClipboard
            if type == "clipboard_end" { sendingBulkClipboard = false }
            if useBulk {
                let strideBytes = maxPayload - 32
                for start in stride(from: 0, to: payload.count, by: strideBytes) {
                    let end = min(payload.count, start + strideBytes)
                    var chunk = Data([end == payload.count ? 1 : 0])
                    chunk.append(payload[start..<end])
                    txLane1Queue.append((.clipboard, chunk))
                }
            } else {
                txLane0Queue.append((.control, payload))
            }
            lock.unlock()
            wakePipe.wake()
            return
        }
        enqueueLane0(type: .control, payload: payload)
    }

    func sendInputJSON(_ json: String) {
        sendInputPayload(Data(json.utf8), motion: false)
    }

    func sendInputPayload(_ data: Data, motion: Bool) {
        lock.lock()
        guard sessionActive else { lock.unlock(); return }
        if motion {
            pendingMotion = data
        } else {
            if let last = pendingMotion {
                txLane0Queue.append((.input, last))
                pendingMotion = nil
            }
            txLane0Queue.append((.input, data))
        }
        lock.unlock()
        wakePipe.wake()
    }

    func sendAudio(_ pcmData: Data) {
        guard !pcmData.isEmpty else { return }
        lock.lock()
        guard sessionActive else { lock.unlock(); return }
        if txAudioQueue.count >= 8 { txAudioQueue.removeFirst() }
        txAudioQueue.append(pcmData)
        lock.unlock()
        wakePipe.wake()
    }

    func requestKeyframe() {
        sendControlJSON(#"{"type":"keyframe_req"}"#)
    }

    func sendLTRAck(token: UInt32) {
        guard token != 0 else { return }
        lock.lock()
        guard sessionActive else { lock.unlock(); return }
        if txLTRAcks.count >= 8 { txLTRAcks.removeFirst() }
        txLTRAcks.append(token)
        lock.unlock()
        wakePipe.wake()
    }

    func requestRefresh() {
        lock.lock()
        guard sessionActive else { lock.unlock(); return }
        txRefreshReqPending = true
        lock.unlock()
        wakePipe.wake()
    }

    func cancelFile(transferID tid: UInt64, receiving: Bool = false) {
        if receiving {
            let gen = lock.withLock { activeFileGen }
            fileIOQueue.async { [weak self] in
                guard let self, self.fileIOGen == gen else { return }
                self.cancelIncoming(tid, generation: gen)
            }
        } else {
            finishSending(tid, error: L10n.t("Cancelled", "已取消"), notifyPeer: true)
        }
    }

    private func finishSending(_ tid: UInt64, error: String?, notifyPeer: Bool = false) {
        lock.lock()
        guard let meta = txFileMeta.removeValue(forKey: tid) else { lock.unlock(); return }
        let task = txFileTasks.removeValue(forKey: tid)
        if notifyPeer && sessionActive {
            let data = withUnsafeBytes(of: tid.littleEndian) { Data($0) }
            txLane1Queue.append((.fileCancel, data))
        }
        lock.unlock()
        task?.cancel()
        meta.ready?.finish()
        if notifyPeer { wakePipe.wake() }
        emitSendResult(tid, meta: meta, error: error)
    }

    private func emitSendResult(_ tid: UInt64, meta: OutgoingFile, error: String?) {
        var event: [String: Any] = [
            "type": error == nil ? "completed" : "failed", "direction": "send",
            "transfer_id": tid, "file_name": meta.name, "total_bytes": meta.totalBytes,
            "verified": error == nil && meta.needsReceipt,
            "source_path": meta.source, "file_peer": meta.peer,
        ]
        if let error { event["error"] = error }
        emitFileEvent(event)
    }

    @discardableResult
    func sendFile(path: String, retryPeer: String? = nil) -> UInt64? {
        let source = URL(fileURLWithPath: path)
        var folder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &folder) else { return nil }
        let archive = folder.boolValue
        let name = source.lastPathComponent + (archive ? ".zip" : "")
        lock.lock()
        guard sessionActive, retryPeer == nil || retryPeer == filePeerID else { lock.unlock(); return nil }
        let tid = nextTransferID
        nextTransferID &+= 1
        let peer = filePeerID
        txFileMeta[tid] = OutgoingFile(name: name, source: path, peer: peer)
        txFileTasks[tid] = Task.detached(priority: .utility) { [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.emitFileEvent([
                "type": "progress", "transfer_id": tid, "direction": "send", "file_name": name,
                "source_path": path, "file_peer": peer, "total_bytes": 0, "transferred_bytes": 0,
            ])
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("TailDesk-\(tid)-\(UUID().uuidString).zip")
            defer { if archive { try? FileManager.default.removeItem(at: tmp) } }
            do {
                if archive {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                    proc.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", path, tmp.path]
                    let (statuses, continuation) = AsyncStream<Int32>.makeStream()
                    proc.terminationHandler = { process in
                        continuation.yield(process.terminationStatus)
                        continuation.finish()
                    }
                    try Task.checkCancellation()
                    try proc.run()
                    // Wait for ditto to exit before unlinking, including on cancellation.
                    let completion = Task.detached {
                        var iterator = statuses.makeAsyncIterator()
                        return await iterator.next()
                    }
                    let status = await withTaskCancellationHandler {
                        await completion.value
                    } onCancel: {
                        if proc.isRunning { proc.terminate() }
                    }
                    guard status == 0 else {
                        throw TailDeskError(message: L10n.t("Could not archive folder", "无法打包文件夹"))
                    }
                }
                try Task.checkCancellation()
                let fh = try FileHandle(forReadingFrom: archive ? tmp : source)
                defer { try? fh.close() }
                var hasher = SHA256()
                var size: UInt64 = 0
                while let chunk = try fh.read(upToCount: 256 * 1024), !chunk.isEmpty {
                    try Task.checkCancellation()
                    hasher.update(data: chunk)
                    size += UInt64(chunk.count)
                }
                // A negotiated retry always asks again, even if a previous cancel
                // reported an offset. Only the receiver owns the current checkpoint.
                // A just-reconnected peer may still be announcing capabilities.
                // Bound the wait for older builds, then fall back to a fresh send.
                for _ in 0..<50 {
                    if self.lock.withLock({ self.peerSupportsFileReceipts }) { break }
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                let (offsets, ready) = AsyncStream<UInt64>.makeStream()
                let receipts = self.lock.withLock {
                    let enabled = self.peerSupportsFileReceipts
                    self.txFileMeta[tid]?.totalBytes = size
                    self.txFileMeta[tid]?.needsReceipt = enabled
                    if enabled && retryPeer != nil { self.txFileMeta[tid]?.ready = ready }
                    return enabled
                }
                let resume = receipts && retryPeer != nil
                let start = try JSONSerialization.data(withJSONObject: [
                    "id": tid, "name": name, "size": size, "sha256": hexSHA256(hasher.finalize()),
                    "offset": 0, "resume": resume, "receipt": receipts,
                ] as [String: Any])
                self.enqueueFile(tid, type: .fileStart, payload: start)
                var offset: UInt64 = 0
                if resume {
                    var iterator = offsets.makeAsyncIterator()
                    guard let confirmed = await iterator.next(), confirmed <= size else {
                        throw TailDeskError(message: L10n.t("Invalid resume offset", "续传位置无效"))
                    }
                    offset = confirmed
                }
                try Task.checkCancellation()
                try fh.seek(toOffset: offset)
                var sent = offset
                let startNs = tlNowNs()
                var lastProgNs: UInt64 = 0
                while sent < size {
                    try Task.checkCancellation()
                    let (queuedBulk, curPayload) = self.lock.withLock { (self.txLane1Queue.count - self.bulkHead, self.maxPayload) }
                    if queuedBulk > 256 {
                        try await Task.sleep(nanoseconds: 1_000_000)
                        continue
                    }
                    let chunkMTU = max(512, curPayload - 16)
                    guard let chunk = try fh.read(upToCount: Int(min(UInt64(chunkMTU), size - sent))), !chunk.isEmpty else {
                        throw TailDeskError(message: L10n.t("File changed during transfer", "传输期间文件已变化"))
                    }
                    var pkt = withUnsafeBytes(of: tid.littleEndian) { Data($0) }
                    pkt.append(chunk)
                    self.enqueueFile(tid, type: .fileChunk, payload: pkt)
                    sent += UInt64(chunk.count)
                    let now = tlNowNs()
                    if now &- lastProgNs >= 100_000_000 || sent == size {
                        lastProgNs = now
                        let secs = max(0.001, Double(now &- startNs) / 1_000_000_000.0)
                        self.emitFileEvent([
                            "type": "progress", "transfer_id": tid, "direction": "send",
                            "file_name": name, "source_path": path, "file_peer": peer,
                            "transferred_bytes": sent, "total_bytes": size,
                            "speed_mbps": (Double(sent - offset) * 8.0) / (secs * 1_000_000.0),
                        ])
                    }
                }
                guard try fh.seekToEnd() == size else {
                    throw TailDeskError(message: L10n.t("File changed during transfer", "传输期间文件已变化"))
                }
                self.enqueueFile(tid, type: .fileEnd, payload: withUnsafeBytes(of: tid.littleEndian) { Data($0) })
            } catch {
                self.finishSending(tid, error: error.localizedDescription, notifyPeer: true)
            }
        }
        lock.unlock()
        return tid
    }

    private func enqueueLane0(type: TLMType, payload: Data) {
        lock.lock()
        guard sessionActive else { lock.unlock(); return }
        txLane0Queue.append((type, payload))
        lock.unlock()
        wakePipe.wake()
    }

    private func enqueueFile(_ tid: UInt64, type: TLMType, payload: Data) {
        lock.lock()
        guard sessionActive, txFileMeta[tid] != nil else { lock.unlock(); return }
        txLane1Queue.append((type, payload))
        lock.unlock()
        wakePipe.wake()
    }

    private func emitFileEvent(_ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let json = String(data: data, encoding: .utf8) else { return }
        onFileEventJSON?(json)
    }

    // MARK: - Core Lock-Free Non-Blocking I/O Loop

    private func ioLoop() {
        let rxBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 2048)
        defer { rxBuf.deallocate() }
        let decBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 2048)
        defer { decBuf.deallocate() }
        let aadHdr = UnsafeMutablePointer<UInt8>.allocate(capacity: kTLHeader)
        defer { aadHdr.deallocate() }
        let txScratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 2048)
        defer { txScratch.deallocate() }
        let txFramePlainSlab = UnsafeMutablePointer<UInt8>.allocate(capacity: kTLMaxFrameBytes + 64)
        defer { txFramePlainSlab.deallocate() }
        let rxFramePlainSlab = UnsafeMutablePointer<UInt8>.allocate(capacity: kTLMaxFrameBytes + 64)
        defer { rxFramePlainSlab.deallocate() }

        let kq = Darwin.kqueue()
        defer { if kq >= 0 { Darwin.close(kq) } }
        var registeredFD: Int32 = -1
        var kevs = [kevent(), kevent()]
        if kq >= 0 {
            var wakeEv = kevent(
                ident: UInt(wakePipe.readFD),
                filter: Int16(EVFILT_READ),
                flags: UInt16(EV_ADD | EV_ENABLE),
                fflags: 0, data: 0, udata: nil
            )
            _ = kevent(kq, &wakeEv, 1, nil, 0, nil)
        }
        var pfds = [
            pollfd(fd: udpFD, events: Int16(POLLIN), revents: 0),
            pollfd(fd: wakePipe.readFD, events: Int16(POLLIN), revents: 0),
        ]

        var peerDisconnected = false
        var peerSentBye = false

        while true {
            lock.lock()
            let alive = running
            let fd = udpFD
            let ciph = cipher
            let tag = sessionTag
            let ck0 = ctrlKey0
            let ck1 = ctrlKey1
            let mtu = maxPayload
            let curQuality = quality
            let curToggles = toggles
            trafficSnapshot = (tag, rxTotalBytesSession, sentDatagramBytes)
            lock.unlock()
            if !alive || fd < 0 { break }
            activeToggles = curToggles

            let hasPacedWork = (pacerRetxQ.count > pacerRetxHead) || (pacerVideoQ.count > pacerVideoHead) || (pacerBulkQ.count > pacerBulkHead) || !pendingAudioDups.isEmpty
            var udpReadable = false
            var wakeReadable = false
            if curToggles.kqueuePacing && kq >= 0 {
                if fd != registeredFD {
                    if registeredFD >= 0 {
                        var delEv = kevent(ident: UInt(registeredFD), filter: Int16(EVFILT_READ), flags: UInt16(EV_DELETE), fflags: 0, data: 0, udata: nil)
                        _ = kevent(kq, &delEv, 1, nil, 0, nil)
                    }
                    var addEv = kevent(ident: UInt(fd), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD | EV_ENABLE), fflags: 0, data: 0, udata: nil)
                    _ = kevent(kq, &addEv, 1, nil, 0, nil)
                    registeredFD = fd
                }
                // Adaptive kqueue timeout:
                // - 0.4ms when pacer has queued shards (sub-ms pacing precision)
                // - 2ms when reassembling incomplete video frames (fast NACK responsiveness)
                // - 10ms when idle (5x fewer kernel wakeups; TX wakePipe & RX udpFD still wake instantly)
                let hasIncompleteVideo = framePool.contains(where: { $0.inUse && !$0.completed })
                let waitNs = hasPacedWork ? 400_000 : (hasIncompleteVideo ? 2_000_000 : 10_000_000)
                var ts = timespec(tv_sec: 0, tv_nsec: waitNs)
                let nev = kevent(kq, nil, 0, &kevs, 2, &ts)
                if nev > 0 {
                    for i in 0..<Int(nev) {
                        if Int32(kevs[i].ident) == fd { udpReadable = true }
                        else if Int32(kevs[i].ident) == wakePipe.readFD { wakeReadable = true }
                    }
                }
            } else {
                pfds[0].fd = fd
                pfds[0].revents = 0
                pfds[1].revents = 0
                _ = Darwin.poll(&pfds, 2, hasPacedWork ? 1 : 2)
                udpReadable = (pfds[0].revents & Int16(POLLIN)) != 0
                wakeReadable = (pfds[1].revents & Int16(POLLIN)) != 0
            }

            if wakeReadable {
                wakePipe.drain()
            }

            // 1. Drain all incoming UDP packets immediately (0 locks + 1 batched clock read per burst!)
            if udpReadable {
                let batchNow = tlNowNs()
                var batch = 0
                while batch < 512 {
                    let n: Int
                    if udpConnected {
                        n = Darwin.recv(fd, rxBuf, 2048, 0)
                    } else {
                        rxFromAddrLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                        n = withUnsafeMutablePointer(to: &rxFromAddr) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                Darwin.recvfrom(fd, rxBuf, 2048, 0, $0, &rxFromAddrLen)
                            }
                        }
                    }
                    if n <= 0 { break }
                    batch += 1
                    guard n >= kTLHeader, rxBuf[0] == kTLMagic else { continue }
                    if udpConnected {
                        rxBytesLocal &+= UInt64(n)
                        rxFeedbackBytes &+= UInt64(n)
                        rxTotalBytesSession &+= UInt64(n)
                        lastPeerActivityNs = batchNow
                    }

                    if handleIncomingPacket(
                        fd: fd, raw: rxBuf, len: n, decBuf: decBuf, rxFramePlainSlab: rxFramePlainSlab,
                        cipher: ciph, tag: tag, ck0: ck0, ck1: ck1, mtu: mtu, curQuality: curQuality,
                        aadHdr: aadHdr, txScratch: txScratch, now: batchNow
                    ) {
                        peerSentBye = (rxBuf[1] == TLMType.bye.rawValue)
                        peerDisconnected = true
                        break
                    }
                }
            }
            if peerDisconnected { break }

            let now = tlNowNs()

            // Drain input before spending tokens on video and background traffic.
            flushLTRControl(fd: fd, ck0: ck0, ck1: ck1)
            flushLane0(fd: fd, cipher: ciph, mtu: mtu, aadHdr: aadHdr, txScratch: txScratch, now: now)
            flushAudioQueue(fd: fd, cipher: ciph, mtu: mtu, aadHdr: aadHdr, txScratch: txScratch, now: now)
            drainAudioDups(fd: fd, now: now)
            if hasPacedWork {
                drainPacer(fd: fd, cipher: ciph, mtu: mtu, aadHdr: aadHdr, txScratch: txScratch, now: now)
            }
            flushVideoQueue(
                fd: fd, cipher: ciph, mtu: mtu, wifiPacing: curQuality.wifiPacing,
                txScratch: txScratch, txFramePlainSlab: txFramePlainSlab, now: now
            )
            flushLane1(fd: fd, cipher: ciph, wifiPacing: curQuality.wifiPacing, aadHdr: aadHdr, txScratch: txScratch, now: now)

            // 3. Dual-attempt RTT-adaptive Fast NACK & expiration for incomplete video frames
            checkIncompleteVideoFrames(fd: fd, ck0: ck0, ck1: ck1, now: now, paced: curQuality.wifiPacing)

            // 4. Fast retransmit unacked reliable packets (Lane 0 urgent bypasses pacer; Lane 1 uses fast retx + safe RTO)
            retransmitLane(fd: fd, lane: 0, cipher: ciph, wifiPacing: curQuality.wifiPacing, aadHdr: aadHdr, txScratch: txScratch, now: now)
            retransmitLane(fd: fd, lane: 1, cipher: ciph, wifiPacing: curQuality.wifiPacing, aadHdr: aadHdr, txScratch: txScratch, now: now)

            // Drain newly enqueued paced items cleanly up to current token budget.
            if curQuality.wifiPacing {
                drainPacer(fd: fd, cipher: ciph, mtu: mtu, aadHdr: aadHdr, txScratch: txScratch, now: now)
            }

            // 5. Receiver-side delivery-rate + pre-FEC loss + OWD + inflight feedback (replay-safe AES-256-GCM).
            // Keep 50ms window on LAN/Wi-Fi (avoids bursty delivery-rate overestimation); tighten to 25ms on WAN (>= 20ms RTT)
            // while video is actively flowing to halve WAN inflight/ABR feedback tail latency (~0.9 KB/s extra).
            let activeVideoRx = (rxFeedbackBytes > 0 || rxVideoUniquePkts > 0 || rxVideoMissingPkts > 0)
            let feedbackIntervalNs: UInt64 = (activeVideoRx && smoothedRttMs >= 20.0) ? 25_000_000 : 50_000_000
            if now &- lastFeedbackNs >= feedbackIntervalNs {
                sendReceiverFeedback(fd: fd, cipher: ciph, aadHdr: aadHdr, txScratch: txScratch, now: now)
            }

            // 6. Fast multi-in-flight heartbeat ping (every 100ms, matched token, 160 B/s) & dead-peer detection (6s silence)
            if now &- lastPingNs >= 100_000_000 || keyProbe?.startNs == now {
                lastPingNs = now
                pingSeq &+= 1
                pendingPings[pingSeq] = now
                if pendingPings.count > 20 {
                    let cutoff = now > 2_000_000_000 ? now - 2_000_000_000 : 0
                    pendingPings = pendingPings.filter { $0.value >= cutoff }
                }
                sendTaggedControl(fd: fd, type: .ping, id: pingSeq, ck0: ck0, ck1: ck1)
            }
            if queuedKeyBytes >= 16 * 1024, keyBurst?.needsMarker(sentBytes: txTotalBytesSession) == true {
                pingSeq &+= 1
                keyBurst?.mark(id: pingSeq, now: now, sentBytes: txTotalBytesSession)
                sendTaggedControl(fd: fd, type: .ping, id: pingSeq, ck0: ck0, ck1: ck1)
            }
            // 6b. Dynamic Path MTU Discovery (host validates active MTU and probes upward when peer supports tl_mtu_v1)
            if isHostSession && hostPeerLatched {
                let canProbeUp = lock.withLock { peerSupportsDynamicMTU }
                switch mtuDiscovery.tick(now: now, canProbeHigher: canProbeUp) {
                case .none:
                    break
                case .sendProbe(let probeID, let probePayload):
                    sendMTUPing(fd: fd, id: probeID, payloadSize: probePayload, ck0: ck0, ck1: ck1)
                case .stepDown(let newMTU):
                    lock.withLock {
                        maxPayload = newMTU
                        txLane0Queue.append((.control, Data(#"{"type":"tl_mtu_v1","mtu":\#(newMTU)}"#.utf8)))
                    }
                    onKeyframeReq?()
                case .stepUp(let newMTU):
                    lock.withLock {
                        maxPayload = newMTU
                        txLane0Queue.append((.control, Data(#"{"type":"tl_mtu_v1","mtu":\#(newMTU)}"#.utf8)))
                    }
                }
            }

            if now &- lastPeerActivityNs >= 6_000_000_000 {
                peerDisconnected = true
                break
            }

            // 7. Periodic ABR (150ms fallback timer) + SessionStats (500ms)
            if TLABRFeedback.timerDue(now: now, lastDecision: lastAbrNs, lastFeedback: lastFeedbackRxNs,
                                      paced: curQuality.wifiPacing) {
                runABR(cfg: curQuality, now: now)
            }
            if now &- lastStatsNs >= 500_000_000 {
                emitStats(now: now)
            }
        }

        if peerDisconnected {
            lock.lock()
            let wasRunning = running
            let fdToClose = udpFD
            running = false
            sessionActive = false
            udpFD = -1
            cipher = nil
            activePeerEdPub = ""
            activePeerName = ""
            let tasks = Array(txFileTasks.values)
            txFileTasks.removeAll()
            let remainingTxMeta = txFileMeta
            txFileMeta.removeAll()
            let isHosting = signalingServer != nil
            state = isHosting ? "listening" : "disconnected"
            lock.unlock()
            if fdToClose >= 0 { Darwin.close(fdToClose) }
            for task in tasks { task.cancel() }
            for (tid, meta) in remainingTxMeta {
                emitSendResult(tid, meta: meta, error: L10n.t("Disconnected", "连接已断开"))
            }
            fileIOQueue.async { [weak self] in
                guard let self else { return }
                self.fileIOGen &+= 1
                let aborted = Array(self.incomingFiles.values)
                self.incomingFiles.removeAll()
                for f in aborted {
                    f.abortAndCleanup(keepPartial: f.receivedBytes > 0)
                    self.emitFileEvent([
                        "type": "failed",
                        "transfer_id": f.transferID,
                        "direction": "receive",
                        "file_name": f.fileName,
                        "total_bytes": f.totalBytes,
                        "error": L10n.t("Disconnected", "连接已断开"),
                    ])
                }
            }
            if wasRunning {
                if peerSentBye {
                    onPeerBye?()
                    onState?(isHosting ? "listening" : "disconnected", L10n.t("Disconnected by peer", "对方已断开连接"))
                } else {
                    onState?(isHosting ? "listening" : "disconnected", L10n.t("Peer disconnected", "远端连接已断开"))
                }
            }
        }
    }

    // MARK: - Low-Level Emission (L1 Single-Buffer `Darwin.send` + `EAGAIN/ENOBUFS` Retry)

    @inline(__always)
    private func writeHeader(
        _ hdr: UnsafeMutablePointer<UInt8>,
        type: TLMType,
        flags: UInt8,
        extra: UInt8 = 0,
        id: UInt32,
        shard: UInt16 = 0,
        total: UInt16 = 0,
        payloadLen: UInt16 = 0,
        meta: UInt16 = 0
    ) {
        hdr[0] = kTLMagic
        hdr[1] = type.rawValue
        hdr[2] = flags
        hdr[3] = extra
        hdr[4] = UInt8(id & 0xFF)
        hdr[5] = UInt8((id >> 8) & 0xFF)
        hdr[6] = UInt8((id >> 16) & 0xFF)
        hdr[7] = UInt8((id >> 24) & 0xFF)
        hdr[8] = UInt8(shard & 0xFF)
        hdr[9] = UInt8(shard >> 8)
        hdr[10] = UInt8(total & 0xFF)
        hdr[11] = UInt8(total >> 8)
        hdr[12] = UInt8(payloadLen & 0xFF)
        hdr[13] = UInt8(payloadLen >> 8)
        hdr[14] = UInt8(meta & 0xFF)
        hdr[15] = UInt8(meta >> 8)
    }

    @inline(__always)
    private func reliableSend(_ fd: Int32, _ buf: UnsafeRawPointer, _ len: Int) {
        if !udpConnected && udpPeerAddrLen == 0 { return }
        var tries = 0
        while tries < 8 {
            let r: Int
            if udpConnected {
                r = Darwin.send(fd, buf, len, 0)
            } else {
                r = withUnsafePointer(to: &udpPeerAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.sendto(fd, buf, len, 0, $0, udpPeerAddrLen)
                    }
                }
            }
            if r >= 0 {
                sentDatagramBytes &+= UInt64(r)
                return
            }
            let e = errno
            if e == EAGAIN || e == EWOULDBLOCK || e == ENOBUFS {
                tries += 1
                usleep(25)
            } else {
                return
            }
        }
    }

    @inline(__always)
    private func sendTaggedControl(fd: Int32, type: TLMType, flags: UInt8 = 0, id: UInt32, shard: UInt16 = 0, total: UInt16 = 0, payloadLen: UInt16 = 0, ck0: UInt64, ck1: UInt64) {
        let mac = TailLinkSessionCipher.ctrlMac24(
            k0: ck0, k1: ck1, type: type.rawValue, flags: flags, id: id, shard: shard, total: total, payloadLen: payloadLen
        )
        var hdr = [UInt8](repeating: 0, count: kTLHeader)
        hdr.withUnsafeMutableBufferPointer { raw in
            let base = raw.baseAddress!
            writeHeader(base, type: type, flags: flags, extra: UInt8((mac >> 16) & 0xFF), id: id, shard: shard, total: total, payloadLen: payloadLen, meta: UInt16(mac & 0xFFFF))
            reliableSend(fd, base, kTLHeader)
        }
    }

    /// Sends a DF-marked padded authenticated PING probe of `16 + payloadSize` wire bytes for DPLPMTUD.
    private func sendMTUPing(fd: Int32, id: UInt32, payloadSize: Int, ck0: UInt64, ck1: UInt64) {
        guard payloadSize >= 64, payloadSize <= 1440 else { return }
        let payloadLen16 = UInt16(payloadSize)
        let mac = TailLinkSessionCipher.ctrlMac24(
            k0: ck0, k1: ck1, type: TLMType.ping.rawValue, flags: 0, id: id, shard: 0, total: 0, payloadLen: payloadLen16
        )
        var pkt = [UInt8](repeating: 0, count: kTLHeader + payloadSize)
        pkt.withUnsafeMutableBufferPointer { raw in
            let base = raw.baseAddress!
            writeHeader(base, type: .ping, flags: 0, extra: UInt8((mac >> 16) & 0xFF), id: id, shard: 0, total: 0, payloadLen: payloadLen16, meta: UInt16(mac & 0xFFFF))
            var dfOn: Int32 = 1
            var dfOff: Int32 = 0
            let kIPv6DontFrag: Int32 = 62 // IPV6_DONTFRAG (netinet6/in6.h)
            let isV6 = udpPeerAddr.ss_family == sa_family_t(AF_INET6)
            if isV6 {
                setsockopt(fd, IPPROTO_IPV6, kIPv6DontFrag, &dfOn, socklen_t(MemoryLayout<Int32>.size))
            }
            setsockopt(fd, IPPROTO_IP, IP_DONTFRAG, &dfOn, socklen_t(MemoryLayout<Int32>.size))
            reliableSend(fd, base, kTLHeader + payloadSize)
            if isV6 {
                setsockopt(fd, IPPROTO_IPV6, kIPv6DontFrag, &dfOff, socklen_t(MemoryLayout<Int32>.size))
            }
            setsockopt(fd, IPPROTO_IP, IP_DONTFRAG, &dfOff, socklen_t(MemoryLayout<Int32>.size))
        }
    }

    @inline(__always)
    private func verifyControlMAC(
        type: TLMType,
        flags: UInt8,
        extra: UInt8,
        id: UInt32,
        shard: UInt16,
        total: UInt16,
        payloadLen: UInt16,
        meta: UInt16,
        ck0: UInt64,
        ck1: UInt64
    ) -> Bool {
        let expected = TailLinkSessionCipher.ctrlMac24(
            k0: ck0, k1: ck1, type: type.rawValue, flags: flags, id: id, shard: shard, total: total, payloadLen: payloadLen
        )
        return extra == UInt8((expected >> 16) & 0xFF) && meta == UInt16(expected & 0xFFFF)
    }

    /// Zero-copy 2-iovec scatter-gather datagram emission for already-prepared video / videoFEC shards.
    /// Eliminates per-shard `memcpy(txScratch + 16, payload, len)` on the hot video path!
    @inline(__always)
    private func sendVideoRawShard(
        fd: Int32,
        type: TLMType,
        flags: UInt8,
        extra: UInt8 = 0,
        id: UInt32,
        shard: UInt16,
        total: UInt16,
        lastShardLen: UInt16,
        payload: UnsafeRawPointer,
        len: Int,
        txScratch: UnsafeMutablePointer<UInt8>
    ) {
        if !udpConnected && udpPeerAddrLen == 0 { return }
        writeHeader(txScratch, type: type, flags: flags, extra: extra, id: id, shard: shard, total: total, payloadLen: UInt16(len), meta: lastShardLen)
        let wireLen = kTLHeader + len
        var iovs = (
            iovec(iov_base: UnsafeMutableRawPointer(txScratch), iov_len: kTLHeader),
            iovec(iov_base: UnsafeMutableRawPointer(mutating: payload), iov_len: len)
        )
        let sendConnected = udpConnected
        var dstAddr = udpPeerAddr
        let dstLen = udpPeerAddrLen
        withUnsafeMutablePointer(to: &iovs) { ptr in
            ptr.withMemoryRebound(to: iovec.self, capacity: 2) { iovPtr in
                var msg = msghdr()
                msg.msg_iov = iovPtr
                msg.msg_iovlen = len > 0 ? 2 : 1
                let emit: () -> Int = {
                    if sendConnected {
                        return Darwin.sendmsg(fd, &msg, 0)
                    }
                    return withUnsafeMutablePointer(to: &dstAddr) { addrPtr in
                        msg.msg_name = UnsafeMutableRawPointer(addrPtr)
                        msg.msg_namelen = dstLen
                        return Darwin.sendmsg(fd, &msg, 0)
                    }
                }
                var tries = 0
                while tries < 8 {
                    let r = emit()
                    if r >= 0 {
                        sentDatagramBytes &+= UInt64(r)
                        break
                    }
                    let e = errno
                    if e == EAGAIN || e == EWOULDBLOCK || e == ENOBUFS {
                        tries += 1
                        usleep(25)
                    } else {
                        break
                    }
                }
            }
        }
        txBytesLocal &+= UInt64(wireLen)
        txTotalBytesSession &+= UInt64(wireLen)
    }

    /// Per-packet authenticated/encrypted L1 single-buffer emission for control, input, audio & files.
    @discardableResult
    @inline(__always)
    private func sendPacket(
        fd: Int32,
        type: TLMType,
        baseFlags: UInt8,
        extra: UInt8 = 0,
        id: UInt32,
        shard: UInt16 = 0,
        total: UInt16 = 0,
        meta: UInt16 = 0,
        payload: UnsafeRawPointer,
        len: Int,
        cipher: TailLinkSessionCipher?,
        aadHdr: UnsafeMutablePointer<UInt8>,
        txScratch: UnsafeMutablePointer<UInt8>
    ) -> Int {
        if let cipher, len > 0 {
            let flags = baseFlags | kTLFlagEncrypted
            writeHeader(txScratch, type: type, flags: flags, extra: extra, id: id, shard: shard, total: total, payloadLen: UInt16(len), meta: meta)
            memcpy(aadHdr, txScratch, kTLHeader)
            aadHdr[2] &= ~kTLFlagRetransmit // Canonical AAD so retransmits verify cleanly!
            let sealedLen = cipher.seal(
                plaintext: payload,
                length: len,
                aad: aadHdr,
                aadLength: kTLHeader,
                msgType: type.rawValue,
                id: id,
                shard: shard,
                nonceFlags: baseFlags & ~kTLFlagRetransmit,
                into: txScratch.advanced(by: kTLHeader)
            )
            guard sealedLen > 0 else { return 0 }
            let wireLen = kTLHeader + sealedLen
            reliableSend(fd, txScratch, wireLen)
            txBytesLocal &+= UInt64(wireLen)
            txTotalBytesSession &+= UInt64(wireLen)
            return wireLen
        } else {
            writeHeader(txScratch, type: type, flags: baseFlags, extra: extra, id: id, shard: shard, total: total, payloadLen: UInt16(len), meta: meta)
            if len > 0 {
                memcpy(txScratch.advanced(by: kTLHeader), payload, len)
            }
            let wireLen = kTLHeader + len
            reliableSend(fd, txScratch, wireLen)
            txBytesLocal &+= UInt64(wireLen)
            txTotalBytesSession &+= UInt64(wireLen)
            return wireLen
        }
    }

    // MARK: - Non-Blocking Zero-Copy Token-Bucket Pacer (ioThread Only)

    private func clearStaleNonKeyframePacedItems(droppableOnly: Bool = false) {
        // Only drop stale non-keyframe items from pacerVideoQ; NEVER drop NACK retransmits in pacerRetxQ!
        if pacerVideoHead < pacerVideoQ.count {
            var kept: [PacedItem] = []
            kept.reserveCapacity(pacerVideoQ.count - pacerVideoHead)
            for idx in pacerVideoHead..<pacerVideoQ.count {
                let item = pacerVideoQ[idx]
                let shouldDrop = droppableOnly ? item.isDroppable : !item.isKeyframe
                if !shouldDrop {
                    kept.append(item)
                } else {
                    pacerVideoBytes = max(0, pacerVideoBytes - item.payloadBytes)
                }
            }
            pacerVideoQ = kept
            pacerVideoHead = 0
        }
    }

    private func drainPacer(
        fd: Int32,
        cipher: TailLinkSessionCipher?,
        mtu: Int,
        aadHdr: UnsafeMutablePointer<UInt8>,
        txScratch: UnsafeMutablePointer<UInt8>,
        now: UInt64
    ) {
        let dtS = pacerLastRefillNs > 0 ? min(0.02, Double(now &- pacerLastRefillNs) / 1e9) : 0.002
        pacerLastRefillNs = now
        let rttQ = (minRttMs < 9000 && fastRttMs > 0) ? max(0.0, fastRttMs - minRttMs) : 0.0
        let hasBulkQueued = pacerBulkHead < pacerBulkQ.count
        // Adaptive Frame-Burst Pacing: on clean low-queue links, drain a single video frame in ~4ms
        // instead of stretching it across a full 16.7ms frame interval; instantly revert to smooth pacing on any queue/loss!
        var effectivePaceMbps = max(6.0, pacingRateMbps)
        if now < keyDrainUntilNs {
            effectivePaceMbps = max(6.0, effectivePaceMbps * 0.90)
        }
        var cleanBurst = false
        var ultraCleanLAN = false
        var bulkLanBurst = false
        let isUltraClean = TLLANPolicy.isUltraCleanLAN(
            minRttMs: minRttMs, rttQueueMs: rttQ,
            observedLossPct: observedRemoteLossPct,
            lastFeedbackLossPct: lastFeedbackLossPct, owdTrendMs: owdTrendMs
        )
        if activeToggles.frameBurstPacing && now >= keyBackoffUntilNs && now >= keyDrainUntilNs && !hasBulkQueued && pacerVideoBytes > 0 &&
            rttQ < 6.5 && observedRemoteLossPct < 0.15 && now >= drainUntilNs && owdTrendMs < 4.0 {
            // Ultra-clean Gigabit LAN (`minRtt < 3ms`, zero queue & zero loss): drain large 4K/HiDPI scroll
            // frames in ~1.2–1.5ms instead of stretching across multiple pacing ticks, while instantly
            // falling back to smooth pacing on any Wi-Fi/WAN RTT or loss.
            ultraCleanLAN = isUltraClean
            let steadyLAN = ultraCleanLAN && cleanStreak >= 6
            let drainWindowSec = steadyLAN ? 0.0012 : (ultraCleanLAN ? 0.0015 : 0.003)
            let wantFrameBurstMbps = (Double(pacerVideoBytes) * 8.0) / (drainWindowSec * 1_000_000.0)
            // Taper burst headroom as shallow-queue RTT rises above 2.5ms.
            let taper = rttQ <= 2.5 ? 1.0 : max(0.35, 1.0 - (rttQ - 2.5) / 5.0)
            let burstMult = steadyLAN ? 3.0 : (ultraCleanLAN ? 2.2 : (1.0 + 0.50 * taper))
            let deliveryFloor = steadyLAN ? 140.0 : (ultraCleanLAN ? 95.0 : (rttQ <= 2.5 ? 40.0 : 32.0))
            let maxBurstMbps = steadyLAN ? 320.0 : (ultraCleanLAN ? 160.0 : 68.0)
            let deliveryCap = min(maxBurstMbps, max(deliveryFloor, smoothedDeliveryMbps * burstMult))
            let capMbps = max(effectivePaceMbps * burstMult, deliveryCap)
            effectivePaceMbps = max(effectivePaceMbps, min(capMbps, wantFrameBurstMbps))
            cleanBurst = true
        } else if hasBulkQueued && now >= drainUntilNs && minRttMs < 3.0 && rttQ < 2.0 && observedRemoteLossPct < 0.05 && lastFeedbackLossPct == 0 {
            // Gigabit LAN file transfer decoupling: when video is idle/light, let Lane 1 utilize
            // clean LAN headroom up to bulkLanPaceMbps (<= 480 Mbps), yielding immediately when
            // video frames arrive or queue RTT rises.
            if pacerVideoBytes < 8 * 1024 {
                effectivePaceMbps = max(effectivePaceMbps, bulkLanPaceMbps)
                bulkLanBurst = true
            } else {
                effectivePaceMbps = max(effectivePaceMbps, min(220.0, bulkLanPaceMbps * 0.55))
            }
        }
        if let burst = keyBurst {
            if !cleanBurst || !burst.active(at: now) || queuedKeyBytes == 0 ||
                pacerRetxHead < pacerRetxQ.count || lastFeedbackLossPct > 0 {
                keyBurst = nil
            } else if rttQ <= 5.5 && burst.canAccelerate(now: now, sentBytes: txTotalBytesSession) {
                let keyDrainMbps = Double(queuedKeyBytes) * 8 / 3000 // remaining bytes over 3 ms
                let stageCap = ultraCleanLAN ? 260.0 : (burst.level >= 2 ? 115.0 : 62.0)
                effectivePaceMbps = max(effectivePaceMbps, min(stageCap, effectivePaceMbps * burst.rateMultiplier, keyDrainMbps))
            }
        }
        let rateBps = effectivePaceMbps * 1_000_000.0 / 8.0
        let maxBurst: Double
        if ultraCleanLAN && cleanStreak >= 6 {
            maxBurst = max(Double(24 * mtu), min(Double(96 * mtu), rateBps * 0.006))
        } else if ultraCleanLAN || bulkLanBurst {
            maxBurst = max(Double(12 * mtu), min(Double(64 * mtu), rateBps * 0.005))
        } else if cleanBurst {
            maxBurst = max(Double(6 * mtu), min(Double(18 * mtu), rateBps * 0.0045))
        } else {
            maxBurst = max(Double(4 * mtu), min(Double(10 * mtu), rateBps * 0.003))
        }
        pacerTokensBytes = min(maxBurst, pacerTokensBytes + rateBps * dtS)

        // Predict only since the last feedback snapshot. Do not add a measured
        // delivery delta to bytes already extrapolated over the same interval.
        if lastFeedbackRxNs > 0 && now >= lastFeedbackRxNs {
            let horizon = min(0.10, Double(now - lastFeedbackRxNs) / 1e9)
            let predicted = UInt64(smoothedDeliveryMbps * 125_000 * horizon)
            txAckedBytesSession = min(txTotalBytesSession, confirmedBytes &+ predicted)
        }
        let effRttS = max(0.025, (minRttMs < 9000 ? minRttMs : 25.0) / 1000.0)
        let effRateBps = max(6.0, smoothedDeliveryMbps > 1.0 ? smoothedDeliveryMbps : pacingRateMbps) * 125_000
        let bdpBytes = effRateBps * (effRttS + 0.035)
        let cwndGain = now < drainUntilNs ? 1.10 : 1.50
        let maxInflightBytes = max(64 * mtu, Int(bdpBytes * cwndGain))
        let inflightActive = activeToggles.inflightCap && hasRxTotalKB16 && lastFeedbackRxNs > 0 && (now &- lastFeedbackRxNs) < 220_000_000 && (rttQ > 12.0 || now < drainUntilNs)

        while pacerTokensBytes >= 0 {
            let hasRetx = pacerRetxHead < pacerRetxQ.count
            let inflight = txTotalBytesSession > txAckedBytesSession ? Int(txTotalBytesSession - txAckedBytesSession) : 0
            let probeBlocked = keyProbe.map { now &- $0.startNs < 85_000_000 && txTotalBytesSession >= $0.byteLimit } ?? false
            let cwndBlocked = probeBlocked || (inflightActive && inflight > maxInflightBytes)
            let hasVideo = !cwndBlocked && (pacerVideoHead < pacerVideoQ.count)
            let hasBulk = !cwndBlocked && (pacerBulkHead < pacerBulkQ.count)
            // Keep video responsive during concurrent file transfers: yield bulk traffic
            // once queue RTT rises to 10ms and interleave at most 1 bulk packet per 4 video packets.
            let allowBulk = hasBulk && (
                !hasVideo ||
                (pacerVideoBurstCounter >= 4 && rttQ < 10.0 && now >= drainUntilNs)
            )
            let item: PacedItem
            if hasRetx {
                // Priority 0: Video NACK retransmits jump straight to front!
                item = pacerRetxQ[pacerRetxHead]
                pacerRetxHead += 1
                if pacerRetxHead == pacerRetxQ.count {
                    pacerRetxQ.removeAll(keepingCapacity: true)
                    pacerRetxHead = 0
                } else if pacerRetxHead > 256 {
                    pacerRetxQ.removeFirst(pacerRetxHead)
                    pacerRetxHead = 0
                }
            } else if allowBulk && (!hasVideo || pacerVideoBurstCounter >= 4) {
                // Priority 2 fair-share: Lane 1 file packets interleave cleanly without starving video or files
                pacerVideoBurstCounter = 0
                item = pacerBulkQ[pacerBulkHead]
                pacerBulkHead += 1
                if pacerBulkHead == pacerBulkQ.count {
                    pacerBulkQ.removeAll(keepingCapacity: true)
                    pacerBulkHead = 0
                } else if pacerBulkHead > 256 {
                    pacerBulkQ.removeFirst(pacerBulkHead)
                    pacerBulkHead = 0
                }
            } else if hasVideo {
                // Priority 1: Video shards immediately followed by their own FEC parity shards (zero FEC starvation!)
                pacerVideoBurstCounter += 1
                item = pacerVideoQ[pacerVideoHead]
                pacerVideoHead += 1
                if pacerVideoHead == pacerVideoQ.count {
                    pacerVideoQ.removeAll(keepingCapacity: true)
                    pacerVideoHead = 0
                } else if pacerVideoHead > 256 {
                    pacerVideoQ.removeFirst(pacerVideoHead)
                    pacerVideoHead = 0
                }
            } else {
                break
            }

            switch item {
            case .videoShard(let fid, let shard, let total, let lastLen, let flags, let off, let len):
                pacerVideoBytes = max(0, pacerVideoBytes - len)
                if item.isKeyframe && (flags & kTLFlagRetransmit) == 0 { queuedKeyBytes = max(0, queuedKeyBytes - len) }
                guard let idx = txRingByFID[fid] else { continue }
                let slot = txRing[idx]
                guard slot.fid == fid, off + len <= slot.wireLen else { continue }
                let txTick = UInt8((now / 2_000_000) & 0xFF)
                sendVideoRawShard(
                    fd: fd, type: .video, flags: flags, extra: txTick, id: fid,
                    shard: shard, total: total, lastShardLen: lastLen,
                    payload: slot.wirePtr.advanced(by: off), len: len, txScratch: txScratch
                )
                if (flags & kTLFlagRetransmit) != 0 {
                    slot.repairs.emitted(shard)
                } else {
                    slot.repairs.sentEnd = Int(shard) + 1
                }
                pacerTokensBytes -= Double(kTLHeader + len)
            case .videoFEC(let fid, let stripe, let nStripes, let total, let lastLen, let flags, let len):
                pacerVideoBytes = max(0, pacerVideoBytes - len)
                if item.isKeyframe { queuedKeyBytes = max(0, queuedKeyBytes - len) }
                guard let idx = txRingByFID[fid] else { continue }
                let slot = txRing[idx]
                let off = Int(stripe) * mtu
                guard slot.fid == fid, off + len <= slot.parityLen else { continue }
                sendVideoRawShard(
                    fd: fd, type: .videoFEC, flags: flags, extra: nStripes, id: fid,
                    shard: stripe, total: total, lastShardLen: lastLen,
                    payload: slot.parityPtr.advanced(by: off), len: len, txScratch: txScratch
                )
                pacerTokensBytes -= Double(kTLHeader + len)
            case .lane1Packet(let seq, let type, let flags, let payload):
                pacerBulkBytes = max(0, pacerBulkBytes - payload.count)
                guard txReliableLane1[seq] != nil else { continue }
                txReliableLane1[seq]?.inPacer = false
                txReliableLane1[seq]?.lastSentNs = now
                var wireLen = 0
                payload.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    wireLen = sendPacket(
                        fd: fd, type: type, baseFlags: flags, id: seq, shard: 0, total: 1,
                        payload: base, len: payload.count, cipher: cipher, aadHdr: aadHdr, txScratch: txScratch
                    )
                }
                if wireLen > 0 {
                    pacerTokensBytes -= Double(wireLen)
                }
            }
        }
    }

    private func drainAudioDups(fd: Int32, now: UInt64) {
        guard !pendingAudioDups.isEmpty else { return }
        var idx = 0
        while idx < pendingAudioDups.count {
            if pendingAudioDups[idx].sendAtNs <= now {
                let wire = pendingAudioDups.remove(at: idx).wireBytes
                wire.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    reliableSend(fd, base, wire.count)
                    txBytesLocal &+= UInt64(wire.count)
                }
            } else {
                idx += 1
            }
        }
    }

    // MARK: - TX Queue Drainers (Dual-Lane Reliable + Frame-AES Video + Interleaved NEON FEC)

    private func flushLTRControl(fd: Int32, ck0: UInt64, ck1: UInt64) {
        lock.lock()
        let acks = txLTRAcks
        txLTRAcks.removeAll(keepingCapacity: true)
        let wantRefresh = txRefreshReqPending
        txRefreshReqPending = false
        lock.unlock()
        for tok in acks {
            sendTaggedControl(fd: fd, type: .ltrAck, id: tok, ck0: ck0, ck1: ck1)
        }
        if wantRefresh {
            sendTaggedControl(fd: fd, type: .refreshReq, id: highestCompletedFrameID, ck0: ck0, ck1: ck1)
        }
    }

    private func flushLane0(
        fd: Int32,
        cipher: TailLinkSessionCipher?,
        mtu: Int,
        aadHdr: UnsafeMutablePointer<UInt8>,
        txScratch: UnsafeMutablePointer<UInt8>,
        now: UInt64
    ) {
        lock.lock()
        var motion = pendingMotion
        pendingMotion = nil
        if let last = motion, !peerSupportsBulkClipboard {
            txLane0Queue.append((.input, last))
            motion = nil
        }
        let items = txLane0Queue
        txLane0Queue.removeAll(keepingCapacity: true)
        lock.unlock()
        // Carry the next reliable sequence as a fence. A delayed move cannot
        // cross a click, drag, or modifier change that already reached the host.
        defer {
            if let motion, motion.count <= mtu {
                motionTx &+= 1
                motion.withUnsafeBytes { raw in
                    guard let p = raw.baseAddress else { return }
                    sendPacket(fd: fd, type: .motion, baseFlags: 0, id: motionTx,
                               shard: UInt16(truncatingIfNeeded: lane0TxSeq), total: UInt16(lane0TxSeq >> 16),
                               payload: p, len: motion.count, cipher: cipher, aadHdr: aadHdr, txScratch: txScratch)
                }
            }
        }
        guard !items.isEmpty else { return }

        let fragMTU = max(512, mtu - 32)
        for (type, payload) in items {
            let totalFrags = max(1, (payload.count + fragMTU - 1) / fragMTU)
            guard totalFrags <= 4096 else { continue }
            for f in 0..<totalFrags {
                let off = f * fragMTU
                let end = min(payload.count, off + fragMTU)
                let slice = totalFrags == 1 ? payload : payload.subdata(in: off..<end)
                let seq = lane0TxSeq
                lane0TxSeq &+= 1
                let entry = PendingReliable(lane: 0, seq: seq, msgType: type, fragIdx: UInt16(f), fragTotal: UInt16(totalFrags), payload: slice, lastSentNs: now, attempts: 1)
                txReliableLane0[seq] = entry
                slice.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    sendPacket(
                        fd: fd, type: type, baseFlags: 0, id: seq, shard: UInt16(f), total: UInt16(totalFrags),
                        payload: base, len: slice.count, cipher: cipher, aadHdr: aadHdr, txScratch: txScratch
                    )
                }
            }
        }
    }

    private func flushLane1(
        fd: Int32,
        cipher: TailLinkSessionCipher?,
        wifiPacing: Bool,
        aadHdr: UnsafeMutablePointer<UInt8>,
        txScratch: UnsafeMutablePointer<UInt8>,
        now: UInt64
    ) {
        let rttQ = (minRttMs < 9000 && fastRttMs > 0) ? max(0.0, fastRttMs - minRttMs) : 0.0
        let bulkQueueCap = (minRttMs < 3.0 && rttQ < 2.0 && observedRemoteLossPct < 0.05) ? 192 : 32
        while txReliableLane1.count < lane1Cwnd {
            if wifiPacing && (pacerBulkQ.count - pacerBulkHead) >= bulkQueueCap { break }
            lock.lock()
            guard bulkHead < txLane1Queue.count else { lock.unlock(); break }
            let (type, payload) = txLane1Queue[bulkHead]
            bulkHead += 1
            if bulkHead == txLane1Queue.count || (bulkHead >= 256 && bulkHead * 2 >= txLane1Queue.count) {
                txLane1Queue.removeFirst(bulkHead)
                bulkHead = 0
            }
            lock.unlock()

            let seq = lane1TxSeq
            lane1TxSeq &+= 1
            if type == .fileEnd, payload.count >= 8 {
                let tid = payload.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self) }
                txPendingFileEnds[tid] = seq
            }
            txReliableLane1[seq] = PendingReliable(lane: 1, seq: seq, msgType: type, fragIdx: 0, fragTotal: 1, payload: payload, lastSentNs: now, attempts: 1, inPacer: wifiPacing)
            if wifiPacing {
                pacerBulkQ.append(.lane1Packet(seq: seq, type: type, flags: kTLFlagLane1, payload: payload))
                pacerBulkBytes += payload.count
            } else {
                payload.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    sendPacket(
                        fd: fd, type: type, baseFlags: kTLFlagLane1, id: seq, shard: 0, total: 1,
                        payload: base, len: payload.count, cipher: cipher, aadHdr: aadHdr, txScratch: txScratch
                    )
                }
            }
        }
    }

    private func retransmitLane(
        fd: Int32,
        lane: UInt8,
        cipher: TailLinkSessionCipher?,
        wifiPacing: Bool,
        aadHdr: UnsafeMutablePointer<UInt8>,
        txScratch: UnsafeMutablePointer<UInt8>,
        now: UInt64
    ) {
        let map = lane == 0 ? txReliableLane0 : txReliableLane1
        if map.isEmpty { return }
        let rtt = smoothedRttMs > 0 ? smoothedRttMs : 8.0
        if lane == 0 {
            let rttBaseNs = UInt64(max(12.0, rtt * 1.5 + 4.0)) * 1_000_000
            for (seq, var entry) in map {
                let backoff = min(120_000_000, rttBaseNs * UInt64(min(entry.attempts, 6)))
                if now &- entry.lastSentNs >= backoff {
                    entry.lastSentNs = now
                    entry.attempts += 1
                    txReliableLane0[seq] = entry
                    entry.payload.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        sendPacket(
                            fd: fd, type: entry.msgType, baseFlags: kTLFlagRetransmit, id: entry.seq,
                            shard: entry.fragIdx, total: entry.fragTotal, payload: base, len: entry.payload.count,
                            cipher: cipher, aadHdr: aadHdr, txScratch: txScratch
                        )
                    }
                }
            }
        } else {
            let rtoNs = UInt64(max(50.0, rtt * 2.4 + 25.0)) * 1_000_000
            let fastRetxNs = UInt64(max(15.0, rtt * 1.15)) * 1_000_000
            var sentCount = 0
            for (seq, var entry) in map {
                if sentCount >= 16 { break }
                if entry.inPacer { continue } // Still queued in pacerBulkQ; never duplicate before wire emit!
                let elapsed = now &- entry.lastSentNs
                let isFastRetx = Int32(bitPattern: lane1HighestAcked &- entry.seq) >= 3 && elapsed >= fastRetxNs
                let isTimeout = elapsed >= min(500_000_000, rtoNs * UInt64(min(entry.attempts, 6)))
                guard isFastRetx || isTimeout else { continue }
                entry.lastSentNs = now
                entry.attempts += 1
                entry.inPacer = wifiPacing
                txReliableLane1[seq] = entry
                sentCount += 1
                if wifiPacing {
                    pacerBulkQ.append(.lane1Packet(seq: entry.seq, type: entry.msgType, flags: kTLFlagLane1 | kTLFlagRetransmit, payload: entry.payload))
                    pacerBulkBytes += entry.payload.count
                } else {
                    entry.payload.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        sendPacket(
                            fd: fd, type: entry.msgType, baseFlags: kTLFlagLane1 | kTLFlagRetransmit, id: entry.seq,
                            shard: entry.fragIdx, total: entry.fragTotal, payload: base, len: entry.payload.count,
                            cipher: cipher, aadHdr: aadHdr, txScratch: txScratch
                        )
                    }
                }
            }
        }
    }

    private func flushAudioQueue(
        fd: Int32,
        cipher: TailLinkSessionCipher?,
        mtu: Int,
        aadHdr: UnsafeMutablePointer<UInt8>,
        txScratch: UnsafeMutablePointer<UInt8>,
        now: UInt64
    ) {
        lock.lock()
        let items = txAudioQueue
        txAudioQueue.removeAll(keepingCapacity: true)
        lock.unlock()
        let wantDup = observedRemoteLossPct >= 0.20 || activeFecK > 0
        for pcm in items where pcm.count <= mtu {
            let seq = nextAudioSeq
            nextAudioSeq &+= 1 // Strictly unique nonce per audio packet!
            var wireLen = 0
            pcm.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                wireLen = sendPacket(
                    fd: fd, type: .audio, baseFlags: 0, id: seq, payload: base, len: pcm.count,
                    cipher: cipher, aadHdr: aadHdr, txScratch: txScratch
                )
            }
            if wantDup && wireLen > 0 {
                if pendingAudioDups.count >= 8 { pendingAudioDups.removeFirst() }
                pendingAudioDups.append((sendAtNs: now &+ 22_000_000, wireBytes: Data(bytes: txScratch, count: wireLen)))
            }
        }
    }

    private func flushVideoQueue(
        fd: Int32,
        cipher: TailLinkSessionCipher?,
        mtu: Int,
        wifiPacing: Bool,
        txScratch: UnsafeMutablePointer<UInt8>,
        txFramePlainSlab: UnsafeMutablePointer<UInt8>,
        now: UInt64
    ) {
        lock.lock()
        let frames = txVideoQueue
        txVideoQueue.removeAll(keepingCapacity: true)
        lock.unlock()

        guard !frames.isEmpty else { return }
        let rateBps = max(6.0, pacingRateMbps) * 125_000
        // Count P-frame debt separately to avoid requesting another IDR
        // while a large Retina IDR is still being transmitted.
        let maxVideoPacerBytes = max(12 * mtu, Int(rateBps * 0.085))
        let svcShedThresholdBytes = max(6 * mtu, Int(rateBps * 0.030))
        let curRttQ = (minRttMs < 9000 && fastRttMs > 0) ? max(0.0, fastRttMs - minRttMs) : 0.0

        let owdCheck = activeToggles.owdBwe ? owdTrendMs : 0.0
        for (frameData, ptsUs, isKF, isDroppable, ltrToken, rawTiming) in frames {
            if isKF {
                keyBurst = nil
                keyProbe = nil
                txNeedsIDR = false
                clearStaleNonKeyframePacedItems()
            } else if txNeedsIDR {
                continue
            } else if wifiPacing {
                // A lone Wi-Fi sleep/wake spike must not halve the frame rate
                // for several RTT samples when the local queue is already empty.
                let pressure = now < drainUntilNs || curRttQ > 18 || owdCheck > 12
                if isDroppable && pacerVideoBytes > (pressure ? svcShedThresholdBytes / 3 : svcShedThresholdBytes) {
                    continue
                }
                if pacerVideoBytes - queuedKeyBytes > maxVideoPacerBytes {
                    clearStaleNonKeyframePacedItems(droppableOnly: true)
                    if pacerVideoBytes - queuedKeyBytes > maxVideoPacerBytes {
                        txNeedsIDR = true
                        onKeyframeReq?()
                        continue
                    }
                }
            }

            // frame prefix: [ptsUs: 8B][ltrToken: 4B][frameFlags: 1B] + optional [24B stage timing]
            let includeTiming = activeToggles.stageTiming && (rawTiming != nil)
            let prefixLen = 13 + (includeTiming ? FrameStageTimestamps.wireSize : 0)
            let plainLen = prefixLen + frameData.count
            guard plainLen + 16 <= kTLMaxFrameBytes + 64 else { continue }
            let fid = nextFrameID
            nextFrameID &+= 1

            // Claim next pre-allocated TX slab in the 32-slot ring (ZERO per-frame Data malloc/free!)
            let slotIdx = txRingCursor
            txRingCursor = (txRingCursor + 1) & 31
            let slot = txRing[slotIdx]
            if slot.fid != 0 {
                txRingByFID.removeValue(forKey: slot.fid)
            }
            slot.ensureWireCap(plainLen + 16)

            let writePrefix: (UnsafeMutablePointer<UInt8>) -> Void = { dst in
                var ptsLE = ptsUs.littleEndian
                _ = withUnsafeBytes(of: &ptsLE) { memcpy(dst, $0.baseAddress!, 8) }
                var ltrLE = ltrToken.littleEndian
                _ = withUnsafeBytes(of: &ltrLE) { memcpy(dst.advanced(by: 8), $0.baseAddress!, 4) }
                let distance = !isKF && self.txReference != 0 ? fid &- self.txReference : 0
                dst[12] = (includeTiming ? 1 : 0) | (distance <= 127 ? UInt8(distance) << 1 : 0)
                if includeTiming, var st = rawTiming {
                    st.txEnterNs = tailDeskUptimeNs()
                    st.writeWire(to: dst.advanced(by: 13))
                }
                frameData.withUnsafeBytes { raw in
                    if let base = raw.baseAddress, frameData.count > 0 {
                        memcpy(dst.advanced(by: prefixLen), base, frameData.count)
                    }
                }
            }

            let wireBodyLen: Int
            var baseFlags: UInt8 = (isKF ? kTLFlagKeyframe : 0) | (isDroppable ? kTLFlagDroppable : 0)
            if let cipher {
                writePrefix(txFramePlainSlab)
                let sealedLen = cipher.sealFrame(
                    plaintext: txFramePlainSlab,
                    length: plainLen,
                    frameID: fid,
                    isKeyframe: isKF,
                    into: slot.wirePtr
                )
                guard sealedLen > 0 else { continue }
                wireBodyLen = sealedLen
                baseFlags |= kTLFlagEncrypted
            } else {
                writePrefix(slot.wirePtr)
                wireBodyLen = plainLen
            }

            let totalShards = (wireBodyLen + mtu - 1) / mtu
            let rem = wireBodyLen % mtu
            let lastShardLen = UInt16(rem == 0 ? mtu : rem)

            // Congestion-safe proactive IDR protection + Interleaved GF(2^8) Cauchy RS (or XOR fallback if toggled off for bisecting)
            var fecK = activeFecK
            // Protect large references even after an idle period.
            // NACK-only repair costs at least one RTT and blocks every dependent
            // frame. Never add this floor during congestion drain or for tiny AUs.
            if wifiPacing && !isDroppable && fecK == 0 && totalShards >= 6 &&
                now >= drainUntilNs && curRttQ < 20 && owdCheck < 12 {
                fecK = isKF ? 12 : 24
            }
            let rttQueue = (minRttMs < 9000 && smoothedRttMs > 0) ? max(0.0, smoothedRttMs - minRttMs) : 0.0
            if isKF && observedRemoteLossPct >= 0.15 && now >= drainUntilNs && rttQueue < 22.0 {
                fecK = fecK == 0 ? 10 : min(fecK, 6)
            }
            var useRS = activeToggles.rsFEC
            var totalParityShards = 0
            var rsExtra: UInt8 = 0
            if fecK > 0 {
                if useRS {
                    let rawParity = max(1, (totalShards + fecK - 1) / fecK)
                    let rsBlocks = min(16, max(1, (totalShards + 31) / 32))
                    var rsParitiesPerBlock = min(6, max(1, (rawParity + rsBlocks - 1) / rsBlocks))
                    while rsBlocks * rsParitiesPerBlock > kTLMaxStripes && rsParitiesPerBlock > 1 {
                        rsParitiesPerBlock -= 1
                    }
                    totalParityShards = rsBlocks * rsParitiesPerBlock
                    rsExtra = UInt8((rsBlocks << 3) | (rsParitiesPerBlock - 1))

                    let rs = TailLinkRS.shared
                    var dPtrs: [UnsafePointer<UInt8>] = []
                    var dLens: [Int] = []
                    var pPtrs: [UnsafeMutablePointer<UInt8>] = []
                    dPtrs.reserveCapacity(32)
                    dLens.reserveCapacity(32)
                    pPtrs.reserveCapacity(rsParitiesPerBlock)

                    for b in 0..<rsBlocks {
                        dPtrs.removeAll(keepingCapacity: true)
                        dLens.removeAll(keepingCapacity: true)
                        pPtrs.removeAll(keepingCapacity: true)
                        var s = b
                        while s < totalShards {
                            let off = s * mtu
                            dPtrs.append(UnsafePointer(slot.wirePtr.advanced(by: off)))
                            dLens.append(min(mtu, wireBodyLen - off))
                            s += rsBlocks
                        }
                        for p in 0..<rsParitiesPerBlock {
                            pPtrs.append(slot.parityPtr.advanced(by: (b * rsParitiesPerBlock + p) * mtu))
                        }
                        rs.encode(dataPtrs: dPtrs, dataLens: dLens, parityPtrs: pPtrs, shardLen: mtu)
                    }
                } else {
                    let nStripes = min(kTLMaxStripes, max(1, (totalShards + fecK - 1) / fecK))
                    totalParityShards = nStripes
                    rsExtra = UInt8(nStripes)
                    memset(slot.parityPtr, 0, nStripes * mtu)
                    for s in 0..<totalShards {
                        let off = s * mtu
                        let sLen = min(mtu, wireBodyLen - off)
                        xorSIMD(slot.parityPtr.advanced(by: (s % nStripes) * mtu), slot.wirePtr.advanced(by: off), count: sLen)
                    }
                }
            } else {
                useRS = false
            }

            if !isDroppable { txReference = fid }
            slot.repairs.reset()
            slot.fid = fid
            slot.wireLen = wireBodyLen
            slot.parityLen = totalParityShards * mtu
            slot.shardMTU = mtu
            slot.isKF = isKF
            slot.encrypted = (cipher != nil)
            txRingByFID[fid] = slotIdx
            framesSentLocal += 1
            lastTxWireNs = now

            if wifiPacing {
                if isKF && activeToggles.inflightCap && wireBodyLen >= 160 * 1024 {
                    let rttSeconds = min(0.15, max(0.005, smoothedRttMs / 1000))
                    let credit = max(144 * 1024, UInt64(rateBps * rttSeconds * 1.5))
                    keyProbe = (now, txTotalBytesSession &+ credit)
                }
                // Pace video before its parity so repair packets never displace the data.
                for s in 0..<totalShards {
                    let off = s * mtu
                    let sLen = min(mtu, wireBodyLen - off)
                    pacerVideoQ.append(.videoShard(fid: fid, shard: UInt16(s), total: UInt16(totalShards), lastLen: lastShardLen, flags: baseFlags, off: off, len: sLen))
                    pacerVideoBytes += sLen
                    if isKF { queuedKeyBytes += sLen }
                }
                if totalParityShards > 0 {
                    let fecFlags = useRS ? (baseFlags | kTLFlagRSFEC) : baseFlags
                    for pIdx in 0..<totalParityShards {
                        pacerVideoQ.append(.videoFEC(fid: fid, stripe: UInt16(pIdx), nStripes: rsExtra, total: UInt16(totalShards), lastLen: lastShardLen, flags: fecFlags, len: mtu))
                        pacerVideoBytes += mtu
                        if isKF { queuedKeyBytes += mtu }
                    }
                }
            } else {
                let txTick = UInt8((now / 2_000_000) & 0xFF)
                for s in 0..<totalShards {
                    let off = s * mtu
                    let sLen = min(mtu, wireBodyLen - off)
                    sendVideoRawShard(
                        fd: fd, type: .video, flags: baseFlags, extra: txTick, id: fid,
                        shard: UInt16(s), total: UInt16(totalShards), lastShardLen: lastShardLen,
                        payload: slot.wirePtr.advanced(by: off), len: sLen, txScratch: txScratch
                    )
                }
                slot.repairs.sentEnd = totalShards
                if totalParityShards > 0 {
                    let fecFlags = useRS ? (baseFlags | kTLFlagRSFEC) : baseFlags
                    for pIdx in 0..<totalParityShards {
                        sendVideoRawShard(
                            fd: fd, type: .videoFEC, flags: fecFlags, extra: rsExtra, id: fid,
                            shard: UInt16(pIdx), total: UInt16(totalShards), lastShardLen: lastShardLen,
                            payload: slot.parityPtr.advanced(by: pIdx * mtu), len: mtu, txScratch: txScratch
                        )
                    }
                }
            }
        }
    }

    // MARK: - RX Handling (Zero-Lock Hot Path)

    /// Latches the host UDP peer on initial connect and seamlessly hot-migrates mid-session if NAT
    /// or a local proxy (e.g. FlClash) rebinds the client's UDP source port/IP.
    /// Initial latch accepts SipHash or AES-GCM; mid-session migration requires full 128-bit AES-256-GCM (`strongAuth`).
    @inline(__always)
    private func latchPeerIfNeeded(fd: Int32, len: Int, strongAuth: Bool, now: UInt64) {
        if udpConnected { return }
        rxBytesLocal &+= UInt64(len)
        rxFeedbackBytes &+= UInt64(len)
        rxTotalBytesSession &+= UInt64(len)
        lastPeerActivityNs = now
        guard isHostSession, rxFromAddrLen > 0 else { return }

        if !hostPeerLatched {
            udpPeerAddr = rxFromAddr
            udpPeerAddrLen = rxFromAddrLen
            hostPeerLatched = true
            // First authenticated packet proves the client's UDP ioLoop is live (and latches
            // any NAT/proxy-rewritten source port). Flush pending Lane 0 controls (displays,
            // codec_info) immediately and trigger an IDR keyframe for static displays.
            for seq in Array(txReliableLane0.keys) {
                txReliableLane0[seq]?.lastSentNs = 0
            }
            onKeyframeReq?()
            return
        }

        // Fast path: 99.999% of packets match the already-latched peer address.
        if Self.sockaddrsEqual(udpPeerAddr, udpPeerAddrLen, rxFromAddr, rxFromAddrLen) {
            return
        }
        // Mid-session NAT/Wi-Fi migration requires 128-bit AES-256-GCM authentication (unforgeable).
        guard strongAuth else { return }
        udpPeerAddr = rxFromAddr
        udpPeerAddrLen = rxFromAddrLen
        for seq in Array(txReliableLane0.keys) {
            txReliableLane0[seq]?.lastSentNs = 0
        }
        mtuDiscovery.resetAfterMigration(now: now)
        onKeyframeReq?()
    }

    private func handleIncomingPacket(
        fd: Int32,
        raw: UnsafeMutablePointer<UInt8>,
        len: Int,
        decBuf: UnsafeMutablePointer<UInt8>,
        rxFramePlainSlab: UnsafeMutablePointer<UInt8>,
        cipher: TailLinkSessionCipher?,
        tag: UInt32,
        ck0: UInt64,
        ck1: UInt64,
        mtu: Int,
        curQuality: QualityConfig,
        aadHdr: UnsafeMutablePointer<UInt8>,
        txScratch: UnsafeMutablePointer<UInt8>,
        now: UInt64
    ) -> Bool {
        guard let type = TLMType(rawValue: raw[1]) else { return false }
        let flags = raw[2]
        let extra = raw[3]
        let id = UInt32(raw[4]) | (UInt32(raw[5]) << 8) | (UInt32(raw[6]) << 16) | (UInt32(raw[7]) << 24)
        let shard = UInt16(raw[8]) | (UInt16(raw[9]) << 8)
        let total = UInt16(raw[10]) | (UInt16(raw[11]) << 8)
        let rawPayloadLen16 = UInt16(raw[12]) | (UInt16(raw[13]) << 8)
        let rawPayloadLen = Int(rawPayloadLen16)
        let meta = UInt16(raw[14]) | (UInt16(raw[15]) << 8)

        switch type {
        case .ping:
            guard len >= kTLHeader + rawPayloadLen else { return false }
            guard verifyControlMAC(type: type, flags: flags, extra: extra, id: id, shard: shard, total: total, payloadLen: rawPayloadLen16, meta: meta, ck0: ck0, ck1: ck1) else { return false }
            latchPeerIfNeeded(fd: fd, len: len, strongAuth: false, now: now)
            sendTaggedControl(fd: fd, type: .pong, id: id, ck0: ck0, ck1: ck1)
            return false
        case .ltrAck:
            guard verifyControlMAC(type: type, flags: flags, extra: extra, id: id, shard: shard, total: total, payloadLen: rawPayloadLen16, meta: meta, ck0: ck0, ck1: ck1) else { return false }
            latchPeerIfNeeded(fd: fd, len: len, strongAuth: false, now: now)
            if id != 0 { onLTRAck?(id) }
            return false
        case .refreshReq:
            guard verifyControlMAC(type: type, flags: flags, extra: extra, id: id, shard: shard, total: total, payloadLen: rawPayloadLen16, meta: meta, ck0: ck0, ck1: ck1) else { return false }
            latchPeerIfNeeded(fd: fd, len: len, strongAuth: false, now: now)
            if let cb = onRefreshReq {
                cb()
            } else {
                onKeyframeReq?()
            }
            return false
        case .pong:
            guard verifyControlMAC(type: type, flags: flags, extra: extra, id: id, shard: shard, total: total, payloadLen: rawPayloadLen16, meta: meta, ck0: ck0, ck1: ck1) else { return false }
            latchPeerIfNeeded(fd: fd, len: len, strongAuth: false, now: now)
            if isHostSession {
                switch mtuDiscovery.acceptPong(id: id, now: now) {
                case .stepUp(let newMTU):
                    lock.withLock {
                        maxPayload = newMTU
                        txLane0Queue.append((.control, Data(#"{"type":"tl_mtu_v1","mtu":\#(newMTU)}"#.utf8)))
                    }
                    return false
                case .stepDown(let newMTU):
                    lock.withLock {
                        maxPayload = newMTU
                        txLane0Queue.append((.control, Data(#"{"type":"tl_mtu_v1","mtu":\#(newMTU)}"#.utf8)))
                    }
                    onKeyframeReq?()
                    return false
                case .none, .sendProbe:
                    if id >= 0x7000_0000 { return false }
                    mtuDiscovery.noteSmallPong()
                }
            }
            let pongNow = tlNowNs()
            if keyBurst?.accept(id: id, now: pongNow, sentBytes: txTotalBytesSession) == true {
                if keyBurst?.queueGrew == true {
                    // Brief BBR-style drain clears the small probe excess in ~1 RTT
                    // before delta frames arrive behind the IDR.
                    keyDrainUntilNs = pongNow + 18_000_000
                    keyBackoffUntilNs = pongNow + 35_000_000
                }
                return false
            }
            if let sentNs = pendingPings.removeValue(forKey: id) {
                if let probe = keyProbe, sentNs >= probe.startNs {
                    keyProbe = nil
                    if sentNs == probe.startNs && queuedKeyBytes >= 64 * 1024 && activeToggles.frameBurstPacing {
                        keyBurst = TLKeyBurst(rttNs: pongNow - sentNs, now: pongNow, sentBytes: txTotalBytesSession)
                    }
                }
                let rtt = Double(pongNow &- sentNs) / 1_000_000.0
                if rtt >= 0 && rtt < 5000 {
                    lastRttMs = rtt
                    fastRttMs = fastRttMs == 0 ? rtt : (fastRttMs * 0.40 + rtt * 0.60)
                    smoothedRttMs = smoothedRttMs == 0 ? rtt : (smoothedRttMs * 0.70 + rtt * 0.30)

                    // Windowed 4s minRttMs with LOSS-GUARDED flat-plateau re-anchor:
                    // Re-anchors warmup 0.4ms -> 60ms/120ms WAN shifts in 300ms while NEVER locking onto a tail-drop queue!
                    rttSamples.append((ns: pongNow, rtt: rtt))
                    let cutoff = pongNow > 4_000_000_000 ? pongNow - 4_000_000_000 : 0
                    while let first = rttSamples.first, first.ns < cutoff {
                        rttSamples.removeFirst()
                    }
                    recent5Rtts.append(rtt)
                    if recent5Rtts.count > 5 { recent5Rtts.removeFirst() }
                    var curMin = rttSamples.first?.rtt ?? rtt
                    for s in rttSamples where s.rtt < curMin { curMin = s.rtt }
                    if recent5Rtts.count >= 3 && observedRemoteLossPct < 2.0 && lastFeedbackLossPct < 2.2 {
                        let tail3 = recent5Rtts.suffix(3)
                        if let lo = tail3.min(), let hi = tail3.max(), (hi - lo) < 3.5 && lo > curMin + 6.0 {
                            rttSamples = [(ns: pongNow, rtt: lo)]
                            curMin = lo
                        }
                    }
                    minRttMs = curMin
                }
            }
            return false
        case .ack:
            guard verifyControlMAC(type: type, flags: flags, extra: extra, id: id, shard: shard, total: total, payloadLen: rawPayloadLen16, meta: meta, ck0: ck0, ck1: ck1) else { return false }
            latchPeerIfNeeded(fd: fd, len: len, strongAuth: false, now: now)
            if (flags & kTLFlagLane1) != 0 {
                if txReliableLane1.removeValue(forKey: id) != nil {
                    if id > lane1HighestAcked { lane1HighestAcked = id }
                    lane1AckCounter += 1
                    let rttQ = (minRttMs < 9000 && fastRttMs > 0) ? max(0.0, fastRttMs - minRttMs) : 0.0
                    let maxCwnd = TLLANPolicy.lane1MaxCwnd(minRttMs: minRttMs, rttQueueMs: rttQ, observedLossPct: observedRemoteLossPct)
                    if rttQ < 20.0 {
                        let step = maxCwnd > 64 ? 2 : 1
                        lane1Cwnd = min(maxCwnd, lane1Cwnd + step)
                    }
                    if maxCwnd > 64 {
                        bulkLanPaceMbps = min(480.0, bulkLanPaceMbps + 2.5)
                    } else if rttQ >= 2.5 {
                        bulkLanPaceMbps = max(80.0, bulkLanPaceMbps * 0.92)
                    }
                    if !txPendingFileEnds.isEmpty {
                        var completedTIDs: [UInt64] = []
                        for (tid, endSeq) in txPendingFileEnds {
                            let hasUnackedUpToEnd = txReliableLane1.keys.contains {
                                Int32(bitPattern: endSeq &- $0) >= 0
                            }
                            if !hasUnackedUpToEnd {
                                completedTIDs.append(tid)
                            }
                        }
                        for tid in completedTIDs {
                            txPendingFileEnds.removeValue(forKey: tid)
                            // A lane ACK confirms delivery, not a successful disk commit.
                            let legacy = lock.withLock { txFileMeta[tid]?.needsReceipt == false }
                            if legacy { finishSending(tid, error: nil) }
                        }
                    }
                }
            } else {
                txReliableLane0.removeValue(forKey: id)
            }
            return false
        case .nack:
            guard verifyControlMAC(type: type, flags: flags, extra: extra, id: id, shard: shard, total: total, payloadLen: rawPayloadLen16, meta: meta, ck0: ck0, ck1: ck1) else { return false }
            latchPeerIfNeeded(fd: fd, len: len, strongAuth: false, now: now)
            let count = Int(shard)
            guard len >= kTLHeader + count * 2, let slotIdx = txRingByFID[id] else { return false }
            let slot = txRing[slotIdx]
            guard slot.fid == id else { return false }
            let slotMTU = max(512, slot.shardMTU)
            let wireLen = slot.wireLen
            let totalShards = (wireLen + slotMTU - 1) / slotMTU
            let rem = wireLen % slotMTU
            let lastShardLen = UInt16(rem == 0 ? slotMTU : rem)
            var baseFlags: UInt8 = (slot.isKF ? kTLFlagKeyframe : 0) | kTLFlagRetransmit
            if slot.encrypted { baseFlags |= kTLFlagEncrypted }
            let rttQ = (minRttMs < 9000 && fastRttMs > 0) ? max(0.0, fastRttMs - minRttMs) : 0.0
            let isHeavy = rttQ > 28.0 || now < drainUntilNs
            let maxShards = min(count, isHeavy ? 8 : 32)
            if curQuality.wifiPacing {
                var accepted = 0
                for i in 0..<min(count, 32) {
                    if accepted >= maxShards { break }
                    let s = Int(UInt16(raw[kTLHeader + i * 2]) | (UInt16(raw[kTLHeader + i * 2 + 1]) << 8))
                    guard s < totalShards, slot.repairs.enqueue(UInt16(s)) else { continue }
                    accepted += 1
                    let off = s * slotMTU
                    let sLen = min(slotMTU, wireLen - off)
                    pacerRetxQ.append(.videoShard(fid: id, shard: UInt16(s), total: UInt16(totalShards), lastLen: lastShardLen, flags: baseFlags, off: off, len: sLen))
                    pacerVideoBytes += sLen
                }
            } else {
                let txTick = UInt8((now / 2_000_000) & 0xFF)
                for i in 0..<maxShards {
                    let s = Int(UInt16(raw[kTLHeader + i * 2]) | (UInt16(raw[kTLHeader + i * 2 + 1]) << 8))
                    guard s < totalShards else { continue }
                    let off = s * slotMTU
                    let sLen = min(slotMTU, wireLen - off)
                    sendVideoRawShard(
                        fd: fd, type: .video, flags: baseFlags, extra: txTick, id: id,
                        shard: UInt16(s), total: UInt16(totalShards), lastShardLen: lastShardLen,
                        payload: slot.wirePtr.advanced(by: off), len: sLen, txScratch: txScratch
                    )
                }
            }
            return false
        case .video, .videoFEC:
            // Frame-Level AES-256-GCM: shards carry raw ciphertext (or raw plaintext if unencrypted)
            // and are authenticated+decrypted ONCE when the full frame is reassembled!
            let pktEncrypted = (flags & kTLFlagEncrypted) != 0
            guard pktEncrypted == (cipher != nil) else { return false }
            let frameMTU: Int
            if type == .videoFEC {
                frameMTU = rawPayloadLen
            } else if total > 1 && Int(shard) < Int(total) - 1 {
                frameMTU = rawPayloadLen
            } else {
                frameMTU = max(mtu, rawPayloadLen)
            }
            guard total > 0, frameMTU >= 512, frameMTU <= 1440, Int(total) * frameMTU <= kTLMaxFrameBytes + 64, rawPayloadLen > 0, rawPayloadLen <= 1440, len >= kTLHeader + rawPayloadLen else {
                return false
            }
            handleVideoPacket(
                type: type, flags: flags, nStripesHint: Int(extra),
                frameID: id, shard: Int(shard), total: Int(total), lastShardLen: Int(meta),
                mtu: frameMTU, ptr: UnsafePointer(raw.advanced(by: kTLHeader)), len: rawPayloadLen,
                cipher: cipher, rxFramePlainSlab: rxFramePlainSlab, now: now
            )
            return false
        default:
            break
        }

        // Authenticate & decrypt per-packet streams (control, input, audio, files)
        var payloadPtr: UnsafePointer<UInt8> = UnsafePointer(raw.advanced(by: kTLHeader))
        var plainLen = rawPayloadLen
        if (flags & kTLFlagEncrypted) != 0 {
            guard let cipher else { return false }
            memcpy(aadHdr, raw, kTLHeader)
            aadHdr[2] &= ~kTLFlagRetransmit
            let decoded = cipher.open(
                sealed: raw.advanced(by: kTLHeader),
                sealedLength: len - kTLHeader,
                aad: aadHdr,
                aadLength: kTLHeader,
                msgType: type.rawValue,
                id: id,
                shard: shard,
                nonceFlags: flags & ~(kTLFlagEncrypted | kTLFlagRetransmit),
                into: decBuf
            )
            guard decoded >= 0 else { return false }
            payloadPtr = UnsafePointer(decBuf)
            plainLen = decoded
            latchPeerIfNeeded(fd: fd, len: len, strongAuth: true, now: now)
        } else {
            guard cipher == nil, len >= kTLHeader + plainLen else { return false }
            latchPeerIfNeeded(fd: fd, len: len, strongAuth: true, now: now)
        }

        switch type {
        case .bye:
            // Strict anti-replay check on AES-256-GCM authenticated BYE
            guard id > ctrlEncRxMaxSeq, plainLen >= 4 else { return false }
            let rxTag = UInt32(littleEndian: UnsafeRawPointer(payloadPtr).loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            guard rxTag == tag else { return false }
            ctrlEncRxMaxSeq = id
            return true
        case .feedback:
            // Strict anti-replay check on AES-256-GCM authenticated feedback (12-byte body)
            guard id > ctrlEncRxMaxSeq, plainLen >= 12 else { return false }
            ctrlEncRxMaxSeq = id
            let rawP = UnsafeRawPointer(payloadPtr)
            let deliveryKbps = UInt32(littleEndian: rawP.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            let rxTotalKB16 = UInt16(littleEndian: rawP.loadUnaligned(fromByteOffset: 4, as: UInt16.self))
            let permille = UInt16(littleEndian: rawP.loadUnaligned(fromByteOffset: 6, as: UInt16.self))
            let owdFlag = payloadPtr[10]
            let delivMbps = Double(deliveryKbps) / 1000.0
            if delivMbps > 0.05 {
                lastDeliveryMbps = delivMbps
                smoothedDeliveryMbps = smoothedDeliveryMbps == 0 ? delivMbps : (smoothedDeliveryMbps * 0.4 + delivMbps * 0.6)
            }
            lastFeedbackLossPct = Double(permille) / 10.0
            observedRemoteLossPct = observedRemoteLossPct * 0.35 + lastFeedbackLossPct * 0.65
            let instOwd = Double(owdFlag) / 4.0
            owdTrendMs = owdTrendMs * 0.5 + instOwd * 0.5
            if hasRxTotalKB16 {
                let deltaKB = UInt16(truncatingIfNeeded: rxTotalKB16 &- lastRxTotalKB16)
                if deltaKB < 32768 {
                    let deliveredDelta = UInt64(deltaKB) << 10
                    confirmedBytes = min(txTotalBytesSession, confirmedBytes &+ deliveredDelta)
                }
            } else {
                confirmedBytes = min(txTotalBytesSession, UInt64(rxTotalKB16) << 10)
                hasRxTotalKB16 = true
            }
            txAckedBytesSession = confirmedBytes
            lastRxTotalKB16 = rxTotalKB16
            lastFeedbackRxNs = now
            let fbRttQ = (minRttMs < 9000 && fastRttMs > 0) ? max(0.0, fastRttMs - minRttMs) : 0.0
            if fbRttQ < 6.0 || (pacerVideoHead >= pacerVideoQ.count && pacerBulkHead >= pacerBulkQ.count && pacerRetxHead >= pacerRetxQ.count && (now &- lastTxWireNs) > 30_000_000) {
                confirmedBytes = txTotalBytesSession
                txAckedBytesSession = confirmedBytes
            }
            if now &- lastAbrNs >= 100_000_000 {
                runABR(cfg: curQuality, now: now)
            }
        case .audio:
            if highestAudioSeq > 0 && id <= highestAudioSeq {
                let diff = highestAudioSeq - id
                if diff < 32 {
                    if (audioSeenMask & (UInt32(1) << diff)) != 0 { return false }
                } else if diff < 10000 {
                    return false
                }
            }
            if highestAudioSeq == 0 {
                highestAudioSeq = id
                audioSeenMask = 1
            } else if id > highestAudioSeq {
                let shift = id - highestAudioSeq
                audioSeenMask = shift >= 32 ? 1 : ((audioSeenMask << shift) | 1)
                highestAudioSeq = id
            } else {
                let diff = highestAudioSeq - id
                if diff < 32 { audioSeenMask |= (UInt32(1) << diff) }
            }
            onAudioFrame?(Data(bytes: payloadPtr, count: plainLen))
        case .motion:
            guard Int32(bitPattern: id &- motionRx) > 0 else { return false }
            motionRx = id
            deferredMotion = (UInt32(shard) | (UInt32(total) << 16), Data(bytes: payloadPtr, count: plainLen))
            deliverMotionIfReady()
        case .control, .input:
            sendTaggedControl(fd: fd, type: .ack, flags: 0, id: id, ck0: ck0, ck1: ck1)
            handleLane0Reliable(seq: id, type: type, fragIdx: shard, fragTotal: total, data: Data(bytes: payloadPtr, count: plainLen))
            deliverMotionIfReady()
        case .clipboard, .fileStart, .fileChunk, .fileEnd, .fileCancel:
            sendTaggedControl(fd: fd, type: .ack, flags: kTLFlagLane1, id: id, ck0: ck0, ck1: ck1)
            handleLane1Reliable(seq: id, type: type, data: Data(bytes: payloadPtr, count: plainLen))
        default:
            break
        }
        return false
    }

    // MARK: - Zero-Allocation Video Reassembly + Interleaved NEON XOR FEC + Frame-Level AES-GCM

    private func findOrAllocSlot(frameID: UInt32, isKF: Bool, isDroppable: Bool, total: Int, lastShardLen: Int, nStripes: Int, isRSFEC: Bool, mtu: Int, now: UInt64) -> TLFrameBuffer {
        for slot in framePool where slot.inUse && slot.frameID == frameID {
            return slot
        }
        if let free = framePool.first(where: { !$0.inUse }) {
            free.reset(frameID: frameID, isKeyframe: isKF, isDroppable: isDroppable, totalShards: total, lastShardLen: lastShardLen, nStripes: nStripes, isRSFEC: isRSFEC, mtu: mtu, now: now)
            return free
        }
        // Evict oldest in-flight frame & count its missing shards for true pre-FEC loss telemetry
        let oldest = framePool.min(by: { $0.createdNs < $1.createdNs })!
        if !oldest.completed {
            rxVideoMissingPkts &+= UInt64(max(0, oldest.totalShards - oldest.receivedCount))
        }
        oldest.reset(frameID: frameID, isKeyframe: isKF, isDroppable: isDroppable, totalShards: total, lastShardLen: lastShardLen, nStripes: nStripes, isRSFEC: isRSFEC, mtu: mtu, now: now)
        return oldest
    }

    private func handleVideoPacket(
        type: TLMType,
        flags: UInt8,
        nStripesHint: Int,
        frameID: UInt32,
        shard: Int,
        total: Int,
        lastShardLen: Int,
        mtu: Int,
        ptr: UnsafePointer<UInt8>,
        len: Int,
        cipher: TailLinkSessionCipher?,
        rxFramePlainSlab: UnsafeMutablePointer<UInt8>,
        now: UInt64
    ) {
        if type == .video && (flags & kTLFlagRetransmit) == 0 {
            // OWD (One-Way Delay) arrival-interval gradient tracking (2ms send tick in `extra` byte)
            // Sample only across >= 10ms send intervals to eliminate 2ms tick quantization noise!
            let txTick = UInt8(nStripesHint & 0xFF)
            if !rxOwdHasPrev {
                rxOwdHasPrev = true
                rxOwdPrevTxTick = txTick
                rxOwdPrevRxNs = now
            } else {
                let dtTxMs = Double(Int(txTick &- rxOwdPrevTxTick)) * 2.0
                let dtRxMs = Double(now &- rxOwdPrevRxNs) / 1_000_000.0
                if dtTxMs >= 10.0 && dtTxMs <= 160.0 && dtRxMs <= 250.0 {
                    let dOwd = max(-25.0, min(35.0, dtRxMs - dtTxMs))
                    if dOwd > 0 {
                        rxOwdTrendMs = rxOwdTrendMs * 0.85 + dOwd * 0.15
                    } else {
                        rxOwdTrendMs = max(0.0, rxOwdTrendMs * 0.80 + dOwd * 0.20)
                    }
                    rxOwdPrevTxTick = txTick
                    rxOwdPrevRxNs = now
                } else if dtTxMs > 160.0 || dtRxMs > 250.0 {
                    // Re-anchor after static-frame pause or 512ms wraparound
                    rxOwdPrevTxTick = txTick
                    rxOwdPrevRxNs = now
                    rxOwdTrendMs *= 0.5
                }
            }
        }

        guard frameID > lastDelivered, !waitingForIDR || (flags & kTLFlagKeyframe) != 0 else { return }
        lastVideoPacketNs = now
        if highestCompletedFrameID > 0 && frameID <= highestCompletedFrameID {
            let diff = highestCompletedFrameID - frameID
            if diff < 32 {
                // Already completed -> ignore late duplicate/FEC shards; still allow in-flight NACK recovery!
                if (completedFrameMask & (UInt32(1) << diff)) != 0 { return }
            } else if diff < 10000 {
                return
            }
        }
        let isRS = (flags & kTLFlagRSFEC) != 0
        let slot = findOrAllocSlot(
            frameID: frameID,
            isKF: (flags & kTLFlagKeyframe) != 0,
            isDroppable: (flags & kTLFlagDroppable) != 0,
            total: total,
            lastShardLen: lastShardLen,
            nStripes: type == .videoFEC ? nStripesHint : 0,
            isRSFEC: type == .videoFEC && isRS,
            mtu: mtu,
            now: now
        )
        slot.lastPktNs = now
        if lastShardLen > 0 && slot.lastShardLen == 0 { slot.lastShardLen = lastShardLen }

        if type == .videoFEC {
            if isRS {
                if !slot.isRSFEC && nStripesHint > 0 {
                    slot.configureRS(packedExtra: nStripesHint)
                }
                if slot.isRSFEC && shard < slot.nStripes && !slot.parityPresent[shard] {
                    slot.parityPresent[shard] = true
                    let b = shard / slot.rsParitiesPerBlock
                    if b < slot.rsBlocks { slot.rsBlockParityCount[b] += 1 }
                    let cl = min(len, mtu)
                    let dst = slot.parityPtr.advanced(by: shard * mtu)
                    memcpy(dst, ptr, cl)
                    if cl < mtu { memset(dst.advanced(by: cl), 0, mtu - cl) }
                }
            } else {
                if slot.nStripes == 0 && nStripesHint > 0 {
                    slot.configureStripes(nStripesHint)
                }
                if shard < slot.nStripes && !slot.parityPresent[shard] {
                    slot.parityPresent[shard] = true
                    let cl = min(len, mtu)
                    let dst = slot.parityPtr.advanced(by: shard * mtu)
                    memcpy(dst, ptr, cl)
                    if cl < mtu { memset(dst.advanced(by: cl), 0, mtu - cl) }
                }
            }
        } else {
            guard shard < slot.totalShards, slot.shardsPresent[shard] == 0 else { return }
            slot.shardsPresent[shard] = 1
            slot.dataEnd = max(slot.dataEnd, shard + 1)
            slot.receivedCount += 1
            rxVideoUniquePkts &+= 1
            let off = shard * mtu
            if off + len <= slot.dataCap {
                memcpy(slot.dataPtr.advanced(by: off), ptr, len)
                // Only the final shard can ever be < mtu; zero-pad its tail for linear FEC.
                if len < mtu && off + mtu <= slot.dataCap {
                    memset(slot.dataPtr.advanced(by: off + len), 0, mtu - len)
                }
            }
            if slot.isRSFEC && slot.rsBlocks > 0 {
                slot.rsBlockDataCount[shard % slot.rsBlocks] += 1
            } else if slot.nStripes > 0 {
                slot.stripeCount[shard % slot.nStripes] += 1
            }
        }

        // 0-RTT Erasure Recovery: GF(2^8) Cauchy Reed-Solomon (any <= M drops/block!) or legacy XOR
        if slot.isRSFEC && slot.rsBlocks > 0 {
            let B = slot.rsBlocks
            let M = slot.rsParitiesPerBlock
            let rs = TailLinkRS.shared
            for b in 0..<B {
                let expK = slot.rsBlockDataExpected[b]
                let haveD = slot.rsBlockDataCount[b]
                let missing = expK - haveD
                if missing > 0 && slot.rsBlockParityCount[b] >= missing {
                    var dPtrs: [UnsafeMutablePointer<UInt8>] = []
                    var dPres: [Bool] = []
                    var pPtrs: [UnsafePointer<UInt8>] = []
                    var pPres: [Bool] = []
                    dPtrs.reserveCapacity(expK)
                    dPres.reserveCapacity(expK)
                    pPtrs.reserveCapacity(M)
                    pPres.reserveCapacity(M)
                    var k = b
                    while k < slot.totalShards {
                        let outOff = k * mtu
                        guard outOff + mtu <= slot.dataCap else { break }
                        dPtrs.append(slot.dataPtr.advanced(by: outOff))
                        dPres.append(slot.shardsPresent[k] != 0)
                        k += B
                    }
                    guard dPtrs.count == expK else { continue }
                    for p in 0..<M {
                        let pIdx = b * M + p
                        pPtrs.append(UnsafePointer(slot.parityPtr.advanced(by: pIdx * mtu)))
                        pPres.append(slot.parityPresent[pIdx])
                    }
                    if rs.reconstruct(dataPtrs: dPtrs, dataPresent: dPres, parityPtrs: pPtrs, parityPresent: pPres, shardLen: mtu) {
                        var idx = b
                        var healed = 0
                        while idx < slot.totalShards {
                            if slot.shardsPresent[idx] == 0 {
                                slot.shardsPresent[idx] = 1
                                healed += 1
                            }
                            idx += B
                        }
                        slot.receivedCount += healed
                        slot.rsBlockDataCount[b] = expK
                        rxFecHealedWindow &+= UInt64(healed)
                        rxVideoMissingPkts &+= UInt64(healed) // True pre-FEC loss telemetry!
                    }
                }
            }
        } else if slot.nStripes > 0 {
            let S = slot.nStripes
            for s in 0..<S where slot.parityPresent[s] && slot.stripeCount[s] == slot.stripeExpected[s] - 1 {
                var missing = -1
                var k = s
                while k < slot.totalShards {
                    if slot.shardsPresent[k] == 0 { missing = k; break }
                    k += S
                }
                if missing >= 0 {
                    let outOff = missing * mtu
                    if outOff + mtu <= slot.dataCap {
                        let dst = slot.dataPtr.advanced(by: outOff)
                        memcpy(dst, slot.parityPtr.advanced(by: s * mtu), mtu)
                        var j = s
                        while j < slot.totalShards {
                            if j != missing {
                                let jOff = j * mtu
                                if jOff + mtu <= slot.dataCap {
                                    xorSIMD(dst, slot.dataPtr.advanced(by: jOff), count: mtu)
                                }
                            }
                            j += S
                        }
                    }
                    slot.shardsPresent[missing] = 1
                    slot.receivedCount += 1
                    slot.stripeCount[s] += 1
                    rxFecHealedWindow &+= 1
                    rxVideoMissingPkts &+= 1 // Count true pre-FEC wire loss so ABR/FEC never oscillates!
                }
            }
        }

        if slot.receivedCount >= slot.totalShards && !slot.completed {
            slot.completed = true
            slot.inUse = false
            let bodyLen = min(slot.exactBodyLen, slot.dataCap)
            let plainBase: UnsafePointer<UInt8>
            let plainLen: Int
            if let cipher {
                guard bodyLen > 29 else { return }
                let decLen = cipher.openFrame(
                    sealed: slot.dataPtr,
                    sealedLength: bodyLen,
                    frameID: frameID,
                    isKeyframe: slot.isKeyframe,
                    into: rxFramePlainSlab
                )
                guard decLen > 13 else {
                    if !slot.isDroppable { requestCleanFrame(now) }
                    return
                }
                plainBase = UnsafePointer(rxFramePlainSlab)
                plainLen = decLen
            } else {
                guard bodyLen > 13 else { return }
                plainBase = UnsafePointer(slot.dataPtr)
                plainLen = bodyLen
            }
            markFrameCompleted(frameID)
            let rxLastNs = tailDeskUptimeNs()
            let ptsUs = UInt64(littleEndian: UnsafeRawPointer(plainBase).loadUnaligned(fromByteOffset: 0, as: UInt64.self))
            let ltrToken = UInt32(littleEndian: UnsafeRawPointer(plainBase).loadUnaligned(fromByteOffset: 8, as: UInt32.self))
            let frameFlags = plainBase[12]
            var payloadOff = 13
            var stageTiming: FrameStageTimestamps?
            if (frameFlags & 0x01) != 0 && plainLen > 13 + FrameStageTimestamps.wireSize {
                var st = FrameStageTimestamps.readWire(from: UnsafeRawPointer(plainBase.advanced(by: 13)))
                st.rxFirstNs = slot.firstPktUptimeNs
                st.rxLastNs = rxLastNs
                stageTiming = st
                payloadOff = 13 + FrameStageTimestamps.wireSize
            } else {
                // Zero-wire-cost receiver-local stage timing (tx_drain, decode, present_wait, presented_fps)
                // so real cross-Mac sessions populate live HUD & benchmark metrics without TAILDESK_STAGE_TIMING.
                stageTiming = FrameStageTimestamps(rxFirstNs: slot.firstPktUptimeNs, rxLastNs: rxLastNs)
            }
            let annexB = Data(bytes: plainBase.advanced(by: payloadOff), count: plainLen - payloadOff)
            let delta = UInt32(frameFlags >> 1)
            let ready = ReadyFrame(id: frameID, reference: delta == 0 ? 0 : frameID &- delta,
                                   key: slot.isKeyframe, disposable: slot.isDroppable,
                                   bytes: annexB, pts: ptsUs, token: ltrToken, timing: stageTiming, readyNs: now)
            if ready.key {
                waitingForIDR = false
                readyFrames.removeAll { $0.id <= frameID }
            } else if waitingForIDR {
                return
            }
            if ready.reference > rxReference && !ready.key {
                if readyFrames.count >= 12 { requestCleanFrame(now); return }
                readyFrames.append(ready)
                readyFrames.sort { $0.id < $1.id }
                return
            }
            deliverVideo(ready)
            while let first = readyFrames.first, first.reference <= rxReference {
                readyFrames.removeFirst()
                deliverVideo(first)
            }
        }
    }

    private func deliverVideo(_ frame: ReadyFrame) {
        guard frame.id > lastDelivered else { return }
        guard frame.key || frame.reference == 0 || frame.reference == rxReference else { return }
        lastDelivered = frame.id
        if !frame.disposable { rxReference = frame.id }
        for slot in framePool where slot.inUse && slot.frameID <= lastDelivered { slot.inUse = false }
        framesRecvLocal += 1
        if let cb = onVideoFrameWithMeta {
            cb(frame.bytes, frame.key, frame.pts, frame.token, frame.timing)
        } else {
            onVideoFrame?(frame.bytes, frame.key, frame.pts)
        }
    }

    private func requestCleanFrame(_ now: UInt64) {
        if !waitingForIDR {
            readyFrames.removeAll(keepingCapacity: true)
            for slot in framePool where !slot.isKeyframe { slot.inUse = false }
            waitingForIDR = true
            onFrameLost?()
        } else if now &- lastIDRRequestNs < 300_000_000 { return }
        lastIDRRequestNs = now
        kfReqLocal += 1
        requestKeyframe()
    }

    @inline(__always)
    private func markFrameCompleted(_ frameID: UInt32) {
        if highestCompletedFrameID == 0 {
            highestCompletedFrameID = frameID
            completedFrameMask = 1
        } else if frameID > highestCompletedFrameID {
            let shift = frameID - highestCompletedFrameID
            completedFrameMask = shift >= 32 ? 1 : ((completedFrameMask << shift) | 1)
            highestCompletedFrameID = frameID
        } else {
            let diff = highestCompletedFrameID - frameID
            if diff < 32 {
                completedFrameMask |= (UInt32(1) << diff)
            }
        }
    }

    private func sendMissing(_ miss: [UInt16], frameID: UInt32, fd: Int32, ck0: UInt64, ck1: UInt64) {
        var buf = [UInt8](repeating: 0, count: kTLHeader + miss.count * 2)
        let mac = TailLinkSessionCipher.ctrlMac24(
            k0: ck0, k1: ck1, type: TLMType.nack.rawValue, flags: 0,
            id: frameID, shard: UInt16(miss.count), total: 0, payloadLen: UInt16(miss.count * 2)
        )
        buf.withUnsafeMutableBufferPointer { raw in
            let base = raw.baseAddress!
            writeHeader(
                base, type: .nack, flags: 0, extra: UInt8((mac >> 16) & 0xFF),
                id: frameID, shard: UInt16(miss.count),
                payloadLen: UInt16(miss.count * 2), meta: UInt16(mac & 0xFFFF)
            )
            for i in 0..<miss.count {
                base[kTLHeader + i * 2] = UInt8(miss[i] & 0xFF)
                base[kTLHeader + i * 2 + 1] = UInt8(miss[i] >> 8)
            }
            reliableSend(fd, base, kTLHeader + miss.count * 2)
        }
    }

    private func checkIncompleteVideoFrames(fd: Int32, ck0: UInt64, ck1: UInt64, now: UInt64, paced: Bool) {
        let rtt = smoothedRttMs > 0 ? smoothedRttMs : 8.0
        let firstNackNs = UInt64(max(3.0, min(10.0, rtt * 0.25 + 1.0)) * 1_000_000)
        let expireNs = UInt64(max(55.0, min(340.0, rtt * 2.5 + 45.0)) * 1_000_000)
        let retryNackNs = UInt64(max(5.0, min(180.0, rtt * 1.15 + 5.0))) * 1_000_000
        // A completely missing reference has no slot to time out.
        var needIDR = waitingForIDR
        // No packets at all usually means a link stall, not an isolated lost
        // reference. Give the burst time to arrive before forcing a large IDR.
        let quiet = now >= lastVideoPacketNs && now - lastVideoPacketNs > 15_000_000
        let gapBudget = quiet ? max(expireNs, 140_000_000) : expireNs
        if let first = readyFrames.first, now >= first.readyNs {
            let age = now - first.readyNs
            if age > gapBudget {
                needIDR = true
            } else if age >= firstNackNs && first.reference > rxReference &&
                        first.reference != lastProbedReference &&
                        !framePool.contains(where: { $0.inUse && $0.frameID == first.reference }) {
                // A lost one-packet reference has no assembly slot. Recover it
                // directly; if larger, shard 0 seeds the ordinary NACK loop.
                lastProbedReference = first.reference
                sendMissing([0], frameID: first.reference, fd: fd, ck0: ck0, ck1: ck1)
            }
        }

        for slot in framePool where slot.inUse && !slot.completed {
            let ageNs = now >= slot.createdNs ? (now - slot.createdNs) : 0
            let idleNs = now >= slot.lastPktNs ? (now - slot.lastPktNs) : 0
            // SVC-lite zero-NACK drop: droppable enhancement frames NEVER waste NACK bandwidth or trigger IDR!
            if activeToggles.svcZeroNack && slot.isDroppable && !slot.isKeyframe {
                let dropNs = UInt64(max(20.0, min(45.0, rtt * 0.6))) * 1_000_000
                if ageNs > dropNs && idleNs > 12_000_000 {
                    rxVideoMissingPkts &+= UInt64(max(0, slot.totalShards - slot.receivedCount))
                    slot.inUse = false
                }
                continue
            }
            let frameExpireNs = slot.isKeyframe ? max(expireNs, 300_000_000) : gapBudget
            let hardExpireNs: UInt64 = slot.isKeyframe ? 500_000_000 : max(expireNs, 220_000_000)
            if ageNs > hardExpireNs || (ageNs > frameExpireNs && idleNs > 25_000_000) {
                rxVideoMissingPkts &+= UInt64(max(0, slot.totalShards - slot.receivedCount))
                slot.inUse = false
                needIDR = true
                continue
            }
            let newerComplete = highestCompletedFrameID > slot.frameID
            let window = TLVideoRepairWindow(total: slot.totalShards, dataEnd: slot.dataEnd,
                                             hasParity: slot.nStripes > 0, newerComplete: newerComplete,
                                             idleNs: idleNs, quiet: quiet, retryNs: retryNackNs, paced: paced)
            guard slot.receivedCount < window.end else { continue }
            let shouldNack: Bool
            if slot.nackAttempts == 0 {
                shouldNack = idleNs >= firstNackNs || (newerComplete && idleNs >= 1_000_000)
            } else if slot.nackAttempts == 1 {
                shouldNack = window.end == slot.totalShards && idleNs >= firstNackNs &&
                    now >= slot.lastNackNs && now - slot.lastNackNs >= window.retryNs
            } else {
                shouldNack = false
            }
            if shouldNack {
                var miss: [UInt16] = []
                miss.reserveCapacity(32)
                for i in 0..<window.end where slot.shardsPresent[i] == 0 {
                    miss.append(UInt16(i))
                    if miss.count >= 32 { break }
                }
                if !miss.isEmpty {
                    slot.nackAttempts += 1
                    slot.lastNackNs = now
                    sendMissing(miss, frameID: slot.frameID, fd: fd, ck0: ck0, ck1: ck1)
                }
            }
        }
        if needIDR && !framePool.contains(where: { $0.inUse && $0.isKeyframe }) {
            requestCleanFrame(now)
        }
    }

    // MARK: - Input fencing and reliable reassembly

    private func deliverMotionIfReady() {
        guard let pending = deferredMotion, Int32(bitPattern: lane0RxExpected &- pending.fence) >= 0 else { return }
        deferredMotion = nil
        if pending.fence == lane0RxExpected {
            dispatchLane0(type: .input, data: pending.data)
        }
    }

    private func handleLane0Reliable(seq: UInt32, type: TLMType, fragIdx: UInt16, fragTotal: UInt16, data: Data) {
        if seq < lane0RxExpected { return }
        if seq > lane0RxExpected {
            if seq &- lane0RxExpected <= 256 && lane0OOO.count < 256 {
                lane0OOO[seq] = (type, fragIdx, fragTotal, data)
            }
            return
        }
        deliverLane0Fragment(type: type, fragIdx: Int(fragIdx), fragTotal: Int(fragTotal), data: data)
        lane0RxExpected &+= 1
        while let next = lane0OOO.removeValue(forKey: lane0RxExpected) {
            deliverLane0Fragment(type: next.0, fragIdx: Int(next.1), fragTotal: Int(next.2), data: next.3)
            lane0RxExpected &+= 1
        }
    }

    private func deliverLane0Fragment(type: TLMType, fragIdx: Int, fragTotal: Int, data: Data) {
        if fragTotal <= 1 {
            dispatchLane0(type: type, data: data)
            return
        }
        guard fragTotal <= 4096, fragIdx >= 0, fragIdx < fragTotal else { return }
        let key = type.rawValue
        if fragIdx == 0 {
            lane0FragBuf[key] = [0: data]
            lane0FragTotal[key] = fragTotal
        } else {
            guard let expected = lane0FragTotal[key], expected == fragTotal else { return }
            lane0FragBuf[key, default: [:]][fragIdx] = data
        }
        if let expected = lane0FragTotal[key], let map = lane0FragBuf[key], map.count == expected {
            var totalBytes = 0
            for i in 0..<expected { totalBytes += map[i]?.count ?? 0 }
            lane0FragBuf.removeValue(forKey: key)
            lane0FragTotal.removeValue(forKey: key)
            guard totalBytes <= 8 * 1024 * 1024 else { return }
            var full = Data(capacity: totalBytes)
            for i in 0..<expected {
                if let c = map[i] { full.append(c) }
            }
            dispatchLane0(type: type, data: full)
        }
    }

    // File replies are reliable lane-0 controls for both roles. Never enqueue
    // a completion from the previous session onto a replacement connection.
    private func fileReply(_ type: String, _ tid: UInt64, generation: UInt64,
                           offset: UInt64 = 0, success: Bool = false, cancelled: Bool = false) {
        guard let data = try? JSONSerialization.data(withJSONObject: [
            "type": type, "transfer_id": tid, "offset": offset, "success": success, "cancelled": cancelled,
        ] as [String: Any]) else { return }
        lock.lock()
        guard sessionActive, activeFileGen == generation else { lock.unlock(); return }
        txLane0Queue.append((.control, data))
        lock.unlock()
        wakePipe.wake()
    }

    private func cancelIncoming(_ tid: UInt64, generation: UInt64, error: String? = nil) {
        guard let file = incomingFiles.removeValue(forKey: tid) else { return }
        let offset = file.abortAndCleanup(keepPartial: error == nil)
        if offset > 0 {
            fileReply("file_resume_ready", tid, generation: generation, offset: offset)
        }
        fileReply("file_result", tid, generation: generation, cancelled: error == nil)
        emitFileEvent([
            "type": "failed", "transfer_id": tid, "direction": "receive", "file_name": file.fileName,
            "transferred_bytes": offset, "total_bytes": file.totalBytes,
            "error": error ?? L10n.t("Cancelled", "已取消"),
        ])
    }

    private func handleFileControl(_ data: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tid = (obj["transfer_id"] as? NSNumber)?.uint64Value else { return false }
        switch obj["type"] as? String {
        case "file_resume_ready":
            if let offset = (obj["offset"] as? NSNumber)?.uint64Value {
                let ready = lock.withLock {
                    let pending = txFileMeta[tid]?.ready
                    txFileMeta[tid]?.ready = nil
                    return pending
                }
                ready?.yield(offset)
                ready?.finish()
            }
            return false // Also update the host/viewer's confirmed resume indicator.
        case "file_result":
            let ok = obj["success"] as? Bool == true
            let cancelled = obj["cancelled"] as? Bool == true
            let error = cancelled ? L10n.t("Cancelled by receiver", "接收方已取消")
                : L10n.t("Receiver could not verify or save the file", "接收方未能校验或保存文件")
            finishSending(tid, error: ok ? nil : error)
            return true
        default:
            return false
        }
    }

    private func dispatchLane0(type: TLMType, data: Data) {
        guard let s = String(data: data, encoding: .utf8) else { return }
        if type == .input {
            onInputJSON?(s)
        } else if s == #"{"type":"tl_bulk_clip_v1"}"# {
            lock.lock(); peerSupportsBulkClipboard = true; lock.unlock()
        } else if s == #"{"type":"tl_file_receipts_v1"}"# {
            lock.withLock { peerSupportsFileReceipts = true }
        } else if s.contains("tl_mtu_v1"),
                  let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  message["type"] as? String == "tl_mtu_v1" {
            lock.withLock {
                peerSupportsDynamicMTU = true
                if let newMTU = (message["mtu"] as? NSNumber)?.intValue, newMTU >= 800, newMTU <= 1440 {
                    maxPayload = newMTU
                }
            }
        } else if s.contains("file_"), handleFileControl(data) {
            return
        } else if s.contains("keyframe_req"),
                  let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  message["type"] as? String == "keyframe_req" {
            onKeyframeReq?()
        } else {
            onControlJSON?(s)
        }
    }

    private func handleLane1Reliable(seq: UInt32, type: TLMType, data: Data) {
        if seq < lane1RxExpected { return }
        if seq > lane1RxExpected {
            if seq &- lane1RxExpected <= 512 && lane1OOO.count < 512 {
                lane1OOO[seq] = (type, data)
            }
            return
        }
        dispatchLane1(type: type, data: data)
        lane1RxExpected &+= 1
        while let next = lane1OOO.removeValue(forKey: lane1RxExpected) {
            dispatchLane1(type: next.0, data: next.1)
            lane1RxExpected &+= 1
        }
    }

    private func dispatchLane1(type: TLMType, data: Data) {
        switch type {
        case .clipboard:
            guard let final = data.first, clipboardMessage.count + data.count <= 128 * 1024 else {
                clipboardMessage.removeAll()
                return
            }
            clipboardMessage.append(data.dropFirst())
            if final == 1 {
                if let json = String(data: clipboardMessage, encoding: .utf8) { onControlJSON?(json) }
                clipboardMessage.removeAll(keepingCapacity: true)
            }
        case .fileStart:
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tid = (obj["id"] as? NSNumber)?.uint64Value,
                  let name = obj["name"] as? String,
                  let total = (obj["size"] as? NSNumber)?.uint64Value,
                  let sha = obj["sha256"] as? String, sha.utf8.count == 64,
                  sha.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return }
            let receipts = obj["receipt"] as? Bool == true
            let resume = receipts && obj["resume"] as? Bool == true
            let (dir, peer, gen) = lock.withLock { (downloadDir, filePeerID, activeFileGen) }
            fileIOQueue.async { [weak self] in
                guard let self, self.fileIOGen == gen, self.incomingFiles[tid] == nil else { return }
                guard self.allowFileReceive?() != false else {
                    self.fileReply("file_result", tid, generation: gen)
                    return
                }
                let f = TLIncomingFile(id: tid, name: name, totalBytes: total, sha256: sha,
                                       dir: dir, peerID: peer, resume: resume, needsReceipt: receipts)
                if let err = f.writeError {
                    self.fileReply("file_result", tid, generation: gen)
                    f.abortAndCleanup()
                    self.emitFileEvent([
                        "type": "failed",
                        "transfer_id": tid,
                        "direction": "receive",
                        "file_name": f.fileName,
                        "total_bytes": total,
                        "error": err,
                    ])
                    return
                }
                self.incomingFiles[tid] = f
                if resume {
                    self.fileReply("file_resume_ready", tid, generation: gen, offset: f.receivedBytes)
                }
                self.emitFileEvent([
                    "type": "progress", "transfer_id": tid, "direction": "receive", "file_name": f.fileName,
                    "transferred_bytes": f.receivedBytes, "total_bytes": total, "speed_mbps": 0.0,
                ])
            }
        case .fileChunk:
            guard data.count >= 8 else { return }
            let tid = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self) }
            let chunk = data.subdata(in: 8..<data.count)
            let gen = activeFileGen
            fileIOQueue.async { [weak self] in
                guard let self, self.fileIOGen == gen, let f = self.incomingFiles[tid] else { return }
                guard self.allowFileReceive?() != false else {
                    self.cancelIncoming(tid, generation: gen)
                    return
                }
                f.writeChunk(chunk)
                if let error = f.writeError {
                    self.cancelIncoming(tid, generation: gen, error: error)
                    return
                }
                let now = tlNowNs()
                if now &- f.lastStatsNs >= 100_000_000 {
                    f.lastStatsNs = now
                    let secs = max(0.001, Double(now &- f.startNs) / 1_000_000_000.0)
                    self.emitFileEvent([
                        "type": "progress", "transfer_id": tid, "direction": "receive", "file_name": f.fileName,
                        "transferred_bytes": f.receivedBytes, "total_bytes": f.totalBytes,
                        "speed_mbps": (Double(f.receivedBytes) * 8.0) / (secs * 1_000_000.0),
                    ])
                }
            }
        case .fileEnd:
            guard data.count >= 8 else { return }
            let tid = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self) }
            let gen = activeFileGen
            fileIOQueue.async { [weak self] in
                guard let self, self.fileIOGen == gen, let f = self.incomingFiles.removeValue(forKey: tid) else { return }
                if self.allowFileReceive?() == false {
                    f.writeError = L10n.t("Blocked in View-Only mode", "只读模式禁止写入")
                }
                let result = f.finalizeAndCommit()
                if f.needsReceipt {
                    self.fileReply("file_result", tid, generation: gen, success: result.verified)
                }
                if let err = result.error {
                    self.emitFileEvent([
                        "type": "failed",
                        "transfer_id": tid,
                        "direction": "receive",
                        "file_name": f.fileName,
                        "total_bytes": f.totalBytes,
                        "verified": false,
                        "error": err,
                    ])
                } else {
                    self.emitFileEvent([
                        "type": "completed",
                        "transfer_id": tid,
                        "direction": "receive",
                        "file_name": f.fileName,
                        "total_bytes": f.totalBytes,
                        "verified": result.verified,
                        "saved_path": result.savedPath ?? f.saveURL.path,
                    ])
                }
            }
        case .fileCancel:
            guard data.count >= 8 else { return }
            let tid = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self) }
            let gen = activeFileGen
            fileIOQueue.async { [weak self] in
                guard let self, self.fileIOGen == gen else { return }
                self.cancelIncoming(tid, generation: gen)
            }
        default:
            break
        }
    }

    // MARK: - Receiver Feedback, Wi-Fi-Aware ABR & Stats

    private func sendReceiverFeedback(
        fd: Int32,
        cipher: TailLinkSessionCipher?,
        aadHdr: UnsafeMutablePointer<UInt8>,
        txScratch: UnsafeMutablePointer<UInt8>,
        now: UInt64
    ) {
        let elapsedS = max(0.015, Double(now &- lastFeedbackNs) / 1e9)
        lastFeedbackNs = now
        let totalPkts = rxVideoUniquePkts + rxVideoMissingPkts
        guard rxFeedbackBytes > 0 || totalPkts > 0 else { return }
        let deliveryKbps = UInt32(min(Double(UInt32.max), (Double(rxFeedbackBytes) * 8.0) / (elapsedS * 1000.0)))
        let lossPct = totalPkts > 0 ? (Double(rxVideoMissingPkts) / Double(totalPkts)) * 100.0 : 0.0
        let permille = UInt16(min(1000, max(0, (lossPct * 10.0).rounded())))
        let rxTotalKB16 = UInt16((rxTotalBytesSession >> 10) & 0xFFFF)
        let pktCount16 = UInt16(min(65535, totalPkts))
        let owdFlag = UInt8(min(255, max(0, Int((rxOwdTrendMs * 4.0).rounded()))))
        rxOwdTrendMs *= 0.70 // Decay gently between 100ms feedback windows
        rxFeedbackBytes = 0
        rxVideoUniquePkts = 0
        rxVideoMissingPkts = 0
        rxFecHealedWindow = 0
        var body = [UInt8](repeating: 0, count: 12)
        body.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: deliveryKbps.littleEndian, toByteOffset: 0, as: UInt32.self)
            raw.storeBytes(of: rxTotalKB16.littleEndian, toByteOffset: 4, as: UInt16.self)
            raw.storeBytes(of: permille.littleEndian, toByteOffset: 6, as: UInt16.self)
            raw.storeBytes(of: pktCount16.littleEndian, toByteOffset: 8, as: UInt16.self)
            raw[10] = owdFlag
            raw[11] = 0
        }
        let seq = ctrlEncTxSeq
        ctrlEncTxSeq &+= 1
        body.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            sendPacket(
                fd: fd, type: .feedback, baseFlags: 0, id: seq,
                payload: base, len: 12, cipher: cipher, aadHdr: aadHdr, txScratch: txScratch
            )
        }
    }

    private func runABR(cfg: QualityConfig, now: UInt64) {
        lastAbrNs = now
        let lossPct = observedRemoteLossPct
        let instLoss = lastFeedbackLossPct
        let deliv = smoothedDeliveryMbps
        let rttQueue = (minRttMs < 9000 && fastRttMs > 0) ? max(0.0, fastRttMs - minRttMs) : 0.0
        let sustainedQueue = rttQueue > 18.0 && prevRttQueue > 14.0
        let earlyOwdQueue = activeToggles.owdBwe && owdTrendMs > 12.0 && prevOwdTrendMs > 10.0 && rttQueue > 6.0
        let extremeQueue = rttQueue > 130.0 // Exceeds even a 98ms Wi-Fi beacon stall!
        let hasActiveFile = !txReliableLane1.isEmpty || (pacerBulkQ.count > pacerBulkHead)
        defer {
            prevRttQueue = rttQueue
            prevOwdTrendMs = owdTrendMs
        }

        let isHeavyCongestion = extremeQueue || (sustainedQueue && rttQueue > 32.0) || (instLoss >= 5.0 && rttQueue > 10.0) || (lossPct >= 8.0 && rttQueue > 8.0)
        let isMildCongestion = !isHeavyCongestion && (sustainedQueue || earlyOwdQueue || (rttQueue > 22.0 && instLoss >= 1.5) || (instLoss >= 2.5 && rttQueue > 6.0))
        let isRandomLossOnly = !isHeavyCongestion && !isMildCongestion && (lossPct >= 0.25 || instLoss >= 0.4)

        // Distinguish genuine link saturation from an app-limited static/idle desktop
        // (e.g. 2 Mbps idle traffic on a 32+ Mbps LAN) so a brief jitter blip never
        // crashes bitrate down to minBitrate and triggers resolution ping-pong.
        let appLimited = (deliv < max(6.0, targetBitrateMbps * 0.35)) && (pacerVideoBytes < 16 * 1024) && (lossStreak < 3)

        let ultraCleanLAN = TLLANPolicy.isUltraCleanLAN(
            minRttMs: minRttMs, rttQueueMs: rttQueue,
            observedLossPct: lossPct, lastFeedbackLossPct: instLoss, owdTrendMs: owdTrendMs
        )
        let effMaxBitrate = TLLANPolicy.effectiveMaxBitrateMbps(
            baseMaxMbps: cfg.maxBitrateMbps,
            isAutoPreset: cfg.preset == .auto,
            targetFps: Int(cfg.targetFps),
            prefer10Bit: cfg.prefer10bit,
            ultraCleanLAN: ultraCleanLAN,
            cleanStreak: cleanStreak
        )

        let reason: String
        if isHeavyCongestion {
            lossStreak += 1; cleanStreak = 0
            let severeLoss = instLoss >= 5.0 || lossPct >= 8.0
            let rawDelivCap = deliv > 2.0 ? max(cfg.minBitrateMbps, deliv * 0.85) : targetBitrateMbps * 0.75
            let delivCap = (appLimited && !severeLoss) ? max(targetBitrateMbps * 0.70, rawDelivCap) : rawDelivCap
            targetBitrateMbps = max(cfg.minBitrateMbps, min(targetBitrateMbps * 0.75, delivCap))
            drainUntilNs = now &+ 280_000_000
            let rawPaceCap = deliv > 2.0 ? deliv * 0.78 : targetBitrateMbps * 0.85
            let paceCap = (appLimited && !severeLoss) ? max(targetBitrateMbps * 0.82, rawPaceCap) : rawPaceCap
            pacingRateMbps = max(cfg.minBitrateMbps, min(targetBitrateMbps * 0.88, paceCap))
            if hasActiveFile {
                targetBitrateMbps = min(targetBitrateMbps, max(cfg.minBitrateMbps, pacingRateMbps * 0.64))
            }
            // Anti-snowball FEC cap: never pour parity into an overflowing queue!
            activeFecK = 0
            lane1Cwnd = max(16, (lane1Cwnd * 2) / 3)
            bulkLanPaceMbps = max(60.0, bulkLanPaceMbps * 0.65)
            reason = "congestion_drain"
        } else if isMildCongestion {
            lossStreak += 1; cleanStreak = 0
            let rawDelivCap = (deliv > 2.0 && targetBitrateMbps > deliv * 0.94) ? deliv * 0.92 : targetBitrateMbps * 0.92
            let delivCap = appLimited ? max(targetBitrateMbps * 0.85, rawDelivCap) : rawDelivCap
            targetBitrateMbps = max(cfg.minBitrateMbps, min(targetBitrateMbps * 0.92, delivCap))
            pacingRateMbps = max(cfg.minBitrateMbps, min(effMaxBitrate * 1.12, targetBitrateMbps * 0.96))
            if hasActiveFile {
                targetBitrateMbps = min(targetBitrateMbps, max(cfg.minBitrateMbps, pacingRateMbps * 0.64))
            }
            activeFecK = (lossPct >= 1.2 && rttQueue < 22.0) ? 10 : 0
            lane1Cwnd = max(16, (lane1Cwnd * 4) / 5)
            bulkLanPaceMbps = max(60.0, bulkLanPaceMbps * 0.80)
            reason = "rtt_queue"
        } else if isRandomLossOnly {
            cleanStreak += 1; lossStreak = 0
            // Pure wireless/WAN random loss with healthy queue: heal with Interleaved NEON XOR FEC, account for overhead!
            if lossPct >= 2.2 || instLoss >= 3.0 {
                activeFecK = 5
            } else if lossPct >= 0.7 || instLoss >= 1.2 {
                activeFecK = 8
            } else {
                activeFecK = 10
            }
            let fecMult = activeFecK > 0 ? (1.0 + 1.0 / Double(activeFecK)) : 1.0
            if cleanStreak >= 3 && rttQueue < 8.0 && targetBitrateMbps * fecMult < effMaxBitrate * 0.85 {
                targetBitrateMbps = min(effMaxBitrate, targetBitrateMbps + min(1.5, targetBitrateMbps * 0.06))
            }
            pacingRateMbps = max(10.0, min(effMaxBitrate * 1.10, targetBitrateMbps * fecMult * 1.12))
            reason = "random_loss_fec"
        } else {
            cleanStreak += 1; lossStreak = 0
            if cleanStreak >= 6 && lossPct < 0.08 {
                activeFecK = 0
            }
            let fecMult = activeFecK > 0 ? (1.0 + 1.0 / Double(activeFecK)) : 1.0
            if hasActiveFile {
                // Decouple total link pacing budget from video's 64% fair share (leaves 33% for Lane 1 files, 0 backlog!)
                if cleanStreak >= 2 {
                    let paceInc = ultraCleanLAN
                        ? min(8.0, max(2.5, pacingRateMbps * 0.20))
                        : min(3.5, max(1.5, pacingRateMbps * 0.14))
                    pacingRateMbps = min(effMaxBitrate * 1.12, pacingRateMbps + paceInc)
                }
                if now < drainUntilNs {
                    pacingRateMbps = max(10.0, pacingRateMbps * 0.90)
                }
                targetBitrateMbps = max(cfg.minBitrateMbps, min(effMaxBitrate, (pacingRateMbps * 0.64) / fecMult))
            } else {
                if cleanStreak >= 2 {
                    let inc = ultraCleanLAN
                        ? min(8.0, max(2.5, targetBitrateMbps * 0.22))
                        : min(3.5, max(1.2, targetBitrateMbps * 0.13))
                    targetBitrateMbps = min(effMaxBitrate, targetBitrateMbps + inc)
                }
                let gain = now < drainUntilNs ? 0.85 : (1.12 * fecMult)
                pacingRateMbps = max(10.0, min(effMaxBitrate * 1.14, targetBitrateMbps * gain))
            }
            reason = "ramp_up"
        }
        targetBitrateMbps = max(cfg.minBitrateMbps, min(effMaxBitrate, targetBitrateMbps))

        if isHostSession && abs(targetBitrateMbps - lastEmittedBitrateMbps) >= 0.4 {
            lastEmittedBitrateMbps = targetBitrateMbps
            onBitrateUpdate?(BitrateUpdate(
                targetBitrateMbps: targetBitrateMbps,
                targetFps: cfg.targetFps,
                scale: cfg.scale,
                bweMbps: deliv > 0.5 ? deliv : targetBitrateMbps * 1.15,
                lossPct: lossPct,
                rttMs: fastRttMs,
                reason: reason
            ))
        }
    }

    private func emitStats(now: UInt64) {
        let secs = max(0.05, Double(now &- lastStatsNs) / 1_000_000_000.0)
        lastStatsNs = now
        let txMbps = (Double(txBytesLocal) * 8.0) / (secs * 1_000_000.0)
        let rxMbps = (Double(rxBytesLocal) * 8.0) / (secs * 1_000_000.0)
        txBytesLocal = 0
        rxBytesLocal = 0
        lock.lock()
        let r = role
        let s = state
        let active = sessionActive
        lock.unlock()
        onStats?(SessionStats(
            role: r,
            state: s,
            rttMs: lastRttMs,
            bweMbps: smoothedDeliveryMbps,
            txMbps: txMbps,
            rxMbps: rxMbps,
            lossPct: observedRemoteLossPct,
            targetBitrateMbps: targetBitrateMbps,
            keyframeRequests: kfReqLocal,
            framesSent: framesSentLocal,
            framesReceived: framesRecvLocal,
            controlOpen: active,
            inputOpen: active,
            filesOpen: active
        ))
    }

    // MARK: - Socket Helpers (IPv4 + MagicDNS / Bonjour Hostname Resolution)

    private static func probeUDPPort(_ port: UInt16) throws {
        // UDP has no TIME_WAIT; bind without SO_REUSEADDR so existing IPv4/IPv6 holders trigger EADDRINUSE.
        let fd4 = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd4 >= 0 else {
            throw TailDeskError(message: L10n.t("Failed to create UDP socket", "无法创建 UDP Socket"))
        }
        var addr4 = sockaddr_in()
        addr4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr4.sin_family = sa_family_t(AF_INET)
        addr4.sin_port = port.bigEndian
        addr4.sin_addr.s_addr = INADDR_ANY
        let br4 = withUnsafePointer(to: &addr4) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd4, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        let err4 = errno
        Darwin.close(fd4)
        guard br4 == 0 else {
            let errStr = String(cString: strerror(err4))
            throw TailDeskError(message: L10n.t("Failed to bind UDP port \(port): \(errStr)", "监听 UDP 端口 \(port) 失败: \(errStr)"))
        }

        let fd6 = Darwin.socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        if fd6 >= 0 {
            var v6Only: Int32 = 1
            setsockopt(fd6, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size))
            var addr6 = sockaddr_in6()
            addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_port = port.bigEndian
            addr6.sin6_addr = in6addr_any
            let br6 = withUnsafePointer(to: &addr6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd6, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            let err6 = errno
            Darwin.close(fd6)
            if br6 != 0 && (err6 == EADDRINUSE || err6 == EACCES) {
                let errStr = String(cString: strerror(err6))
                throw TailDeskError(message: L10n.t("Failed to bind UDP port \(port): \(errStr)", "监听 UDP 端口 \(port) 失败: \(errStr)"))
            }
        }
    }

    private static func openUDPSocket(localPort preferredLocalPort: UInt16 = 0, connectHost: String?, connectPort: UInt16, preferIPv6: Bool = false) -> (Int32, UInt16)? {
        let wantV6 = preferIPv6 || (connectHost?.contains(":") == true)
        let family: Int32 = wantV6 ? AF_INET6 : AF_INET
        let fd = Darwin.socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var rb: Int32 = 8 * 1024 * 1024
        var sb: Int32 = 8 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rb, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sb, socklen_t(MemoryLayout<Int32>.size))
        var qos: Int32 = 4 // NET_SERVICE_TYPE_VI
        setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &qos, socklen_t(MemoryLayout<Int32>.size))

        var localPort: UInt16 = 0
        if wantV6 {
            var v6Only: Int32 = 0
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size))
            var addr6 = sockaddr_in6()
            addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_port = preferredLocalPort.bigEndian
            addr6.sin6_addr = in6addr_any
            let br = withUnsafePointer(to: &addr6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            guard br == 0 else { Darwin.close(fd); return nil }
            var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
            _ = withUnsafeMutablePointer(to: &addr6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &len)
                }
            }
            localPort = UInt16(bigEndian: addr6.sin6_port)
        } else {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = preferredLocalPort.bigEndian
            addr.sin_addr.s_addr = INADDR_ANY
            let br = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard br == 0 else { Darwin.close(fd); return nil }
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &len)
                }
            }
            localPort = UInt16(bigEndian: addr.sin_port)
        }

        if let host = connectHost {
            guard connectPort > 0, connectUDPSocket(fd: fd, host: host, port: connectPort, family: family) else {
                Darwin.close(fd)
                return nil
            }
        }
        return (fd, localPort)
    }

    private static func resolveUDPAddress(host: String, port: UInt16, family: Int32) -> (sockaddr_storage, socklen_t)? {
        guard port > 0 else { return nil }
        let targetHost = (family == AF_INET6 && !host.contains(":")) ? "::ffff:\(host)" : host
        var hints = addrinfo()
        hints.ai_family = family
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        var resPtr: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(targetHost, String(port), &hints, &resPtr)
        guard rc == 0, let first = resPtr else { return nil }
        defer { freeaddrinfo(first) }
        guard let sa = first.pointee.ai_addr,
              Int(first.pointee.ai_addrlen) <= MemoryLayout<sockaddr_storage>.size else { return nil }
        var storage = sockaddr_storage()
        withUnsafeMutableBytes(of: &storage) { dst in
            dst.copyMemory(from: UnsafeRawBufferPointer(start: sa, count: Int(first.pointee.ai_addrlen)))
        }
        return (storage, first.pointee.ai_addrlen)
    }

    private static func sockaddrsEqual(_ a: sockaddr_storage, _ aLen: socklen_t, _ b: sockaddr_storage, _ bLen: socklen_t) -> Bool {
        guard a.ss_family == b.ss_family, aLen == bLen else { return false }
        if a.ss_family == sa_family_t(AF_INET) {
            var sa = a
            var sb = b
            return withUnsafeBytes(of: &sa) { ra in
                withUnsafeBytes(of: &sb) { rb in
                    let pa = ra.bindMemory(to: sockaddr_in.self).baseAddress!.pointee
                    let pb = rb.bindMemory(to: sockaddr_in.self).baseAddress!.pointee
                    return pa.sin_port == pb.sin_port && pa.sin_addr.s_addr == pb.sin_addr.s_addr
                }
            }
        }
        if a.ss_family == sa_family_t(AF_INET6) {
            var sa = a
            var sb = b
            return withUnsafeBytes(of: &sa) { ra in
                withUnsafeBytes(of: &sb) { rb in
                    let pa = ra.bindMemory(to: sockaddr_in6.self).baseAddress!.pointee
                    let pb = rb.bindMemory(to: sockaddr_in6.self).baseAddress!.pointee
                    guard pa.sin6_port == pb.sin6_port else { return false }
                    var ia = pa.sin6_addr
                    var ib = pb.sin6_addr
                    return memcmp(&ia, &ib, MemoryLayout<in6_addr>.size) == 0
                }
            }
        }
        return false
    }

    private static func connectUDPSocket(fd: Int32, host: String, port: UInt16, family: Int32 = AF_UNSPEC) -> Bool {
        var hints = addrinfo()
        hints.ai_family = family
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        var resPtr: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(host, String(port), &hints, &resPtr)
        guard rc == 0, let first = resPtr else { return false }
        defer { freeaddrinfo(first) }
        var cur: UnsafeMutablePointer<addrinfo>? = first
        while let ai = cur {
            if Darwin.connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 {
                return true
            }
            cur = ai.pointee.ai_next
        }
        return false
    }
}
