import Foundation

/// One slot per source refresh on average. Carry at most one frame of
/// unused credit through jitter, never an entire idle period's worth.
/// Confined to the ScreenCaptureKit sample queue.
struct FrameCadence {
    private var due: UInt64 = 0

    mutating func afterEmission(at now: UInt64, period: UInt64) -> UInt64 {
        // Don't compound timer slippage: charge the previous deadline, not
        // the callback time. Even with full credit, space frames by half a tick.
        due = max(due + period, now)
        return max(due, now + period / 2)
    }
}

/// Space back-to-back decoder completions after a network stall, without
/// synchronizing clocks or accumulating delay across the stream. Called
/// under the relay lock. The pending frame stays replaceable while waiting.
struct DecodeBurstPacing {
    private var lastPTS: UInt64?
    private var lastStart: UInt64 = 0

    mutating func submitted(ptsUs: UInt64?, at now: UInt64) {
        lastPTS = ptsUs
        lastStart = now
    }

    func deadline(ptsUs: UInt64?, now: UInt64) -> UInt64? {
        guard let ptsUs, let lastPTS, ptsUs > lastPTS, now >= lastStart else { return nil }
        let delta = ptsUs - lastPTS
        guard delta <= 50_000 else { return nil }
        // At most half a source frame and never more than 8 ms, even at 30 Hz.
        let spacing = min(delta * 500, 8_000_000)
        guard now - lastStart < spacing else { return nil }
        return lastStart + spacing
    }
}

/// Adaptive WAN jitter render smoother with hysteresis.
/// - Clean LAN (`rttMs < 7 && jitterMs < 1.5`): keeps `maxQueueDepth = 1` (zero extra buffering).
/// - Jittery WAN / Tailscale (`rttMs >= 10 || jitterMs >= 3.0`): expands to a strictly bounded
///   2-slot queue (`maxQueueDepth = 2`) so back-to-back burst frames pace onto consecutive VSync
///   intervals instead of overwriting and dropping decoded frames before Metal presentation.
struct AdaptiveRenderPacing {
    private(set) var wanMode = false
    private var burst = DecodeBurstPacing()
    private var lastPTS: UInt64?
    private var lastStart: UInt64 = 0
    private var lastVSyncNs: UInt64 = 0
    private var refreshPeriodNs: UInt64 = 16_666_667

    var maxQueueDepth: Int { wanMode ? 2 : 1 }

    mutating func updateNetwork(rttMs: Double, jitterMs: Double) {
        guard rttMs.isFinite, jitterMs.isFinite else { return }
        if !wanMode {
            if rttMs >= 10.0 || jitterMs >= 3.0 {
                wanMode = true
            }
        } else if rttMs > 0 && rttMs < 7.0 && jitterMs < 1.5 {
            wanMode = false
        }
    }

    /// Records the hardware display's latest Metal `presentedTime` VSync anchor and refresh rate
    /// so paced burst submissions align ahead of scanout instead of narrowly missing VSync.
    mutating func recordVSync(presentedNs: UInt64, refreshHz: Double) {
        if presentedNs > 0 {
            lastVSyncNs = presentedNs
        }
        if refreshHz.isFinite, refreshHz >= 24.0, refreshHz <= 240.0 {
            refreshPeriodNs = UInt64((1_000_000_000.0 / refreshHz).rounded())
        }
    }

    mutating func submitted(ptsUs: UInt64?, at now: UInt64) {
        burst.submitted(ptsUs: ptsUs, at: now)
        lastPTS = ptsUs
        lastStart = now
    }

    func deadline(ptsUs: UInt64?, now: UInt64, queuedCount: Int, wifiPacing: Bool) -> UInt64? {
        let rawDeadline: UInt64?
        if !wanMode {
            rawDeadline = wifiPacing ? burst.deadline(ptsUs: ptsUs, now: now) : nil
        } else if let ptsUs, let lastPTS, ptsUs > lastPTS, now >= lastStart {
            let delta = ptsUs - lastPTS
            if delta <= 50_000 {
                // When only a single frame is pending, only pace true back-to-back post-stall bursts
                // (< 5ms) so normal jittered arrivals (6-12ms) never get pushed past the next VSync.
                // When a 2nd frame is queued behind it, pace cleanly across consecutive VSync ticks (<= 7.5ms).
                let spacing: UInt64 = queuedCount > 0
                    ? min(delta * 450, 7_500_000)
                    : min(delta * 300, 5_000_000)
                rawDeadline = (now - lastStart < spacing) ? (lastStart + spacing) : nil
            } else {
                rawDeadline = nil
            }
        } else {
            rawDeadline = nil
        }
        guard let target = rawDeadline else { return nil }
        return alignBeforeVSync(rawDeadline: target, now: now)
    }

    /// If a burst pacing deadline lands in the VSync danger zone (within 3ms before or 1.5ms after
    /// an upcoming hardware VSync), pull it slightly earlier to `nextVSync - 3.0ms` (or submit now)
    /// so Metal GPU work finishes before scanout instead of dropping a full display refresh period.
    private func alignBeforeVSync(rawDeadline: UInt64, now: UInt64) -> UInt64? {
        guard lastVSyncNs > 0, refreshPeriodNs >= 4_000_000, now >= lastVSyncNs else { return rawDeadline }
        let elapsed = now - lastVSyncNs
        // Ignore stale VSync anchors older than 2 seconds (e.g. static screen idle).
        guard elapsed < 2_000_000_000 else { return rawDeadline }
        let leadNs: UInt64 = min(3_000_000, refreshPeriodNs / 3)
        let steps = (elapsed / refreshPeriodNs) + 1
        let nextVSync = lastVSyncNs &+ steps &* refreshPeriodNs
        let safeSubmit = nextVSync > leadNs ? (nextVSync - leadNs) : 0
        // If rawDeadline would wake up inside [safeSubmit, nextVSync + 1.5ms], snap to safeSubmit.
        if rawDeadline > safeSubmit && rawDeadline <= nextVSync &+ 1_500_000 {
            return safeSubmit > now ? safeSubmit : nil
        }
        return rawDeadline
    }
}

/// A 250 ms encoder rate window can spend most of its credit on one IDR.
/// Reserve a short Wi-Fi refresh budget just before the hardware GOP limit;
/// never wait for the network or defer a decoder's explicit refresh request.
struct KeyframePacing {
    static let gopSeconds = 10
    private static let refreshUs = UInt64(gopSeconds) * 1_000_000 - 50_000
    private var lastSyncUs: UInt64?
    private var deltaCount = 0

    enum Budget { case normal, refresh, earlyRecovery, midRecovery, lateRecovery }
    private(set) var budget: Budget = .normal

    mutating func submit(ptsUs: UInt64, fps: Int, requested: Bool, paced: Bool,
                         settle: Bool = false) -> Bool {
        let age = lastSyncUs.flatMap { ptsUs >= $0 ? ptsUs - $0 : nil }
        // Leave a frame of headroom before the hardware GOP limit. The rate
        // controller needs about 33 ms of advance notice to shed IDR credit.
        let framesLeft = fps * Self.gopSeconds - 2 - deltaCount
        let due = framesLeft <= 0 || (age ?? 0) >= Self.refreshUs
        let sync = requested || (paced && due)
        if sync {
            budget = paced && age != nil ? .refresh : .normal
            lastSyncUs = ptsUs
            deltaCount = 0
            return true
        }
        deltaCount += 1
        guard paced, let age, !settle else {
            budget = .normal
            return false
        }
        if framesLeft <= max(1, fps / 30) || age >= Self.refreshUs - 33_333 {
            budget = .refresh
        } else if budget != .normal {
            // Don't let the first few P-frames spend a full rate window
            // while the keyframe is still draining from the link.
            switch age {
            case ..<50_000: budget = .refresh
            case ..<95_000: budget = .earlyRecovery
            case ..<145_000: budget = .midRecovery
            case ..<195_000: budget = .lateRecovery
            default: budget = .normal
            }
        }
        return false
    }

    func targetMbps(_ rate: Double) -> Double {
        // Always use the latest ABR rate as the ceiling, including on recovery.
        switch budget {
        case .normal: return rate
        case .refresh: return min(rate, max(2, rate * 0.05))
        case .earlyRecovery: return min(rate, max(4, rate * 0.18))
        case .midRecovery: return min(rate, max(6, rate * 0.28))
        case .lateRecovery: return min(rate, max(8, rate * 0.48))
        }
    }
}

/// Aggregate on the codec callback thread. Only publish a sample to SwiftUI
/// twice a second instead of scheduling a main-actor task on every frame.
final class VideoMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var start: UInt64 = 0
    private var count = 0
    private var average = 0.0

    func reset() {
        lock.withLock {
            start = 0
            count = 0
            average = 0
        }
    }

    func record(_ ms: Double) -> (ms: Double, fps: Double)? {
        lock.withLock {
            let now = DispatchTime.now().uptimeNanoseconds
            if start == 0 {
                start = now
                average = ms
                return nil
            }
            count += 1
            average += 0.2 * (ms - average)
            let elapsed = now - start
            guard elapsed >= 500_000_000 else { return nil }
            let fps = Double(count) * 1e9 / Double(elapsed)
            start = now
            count = 0
            return ((average * 10).rounded() / 10, (fps * 10).rounded() / 10)
        }
    }
}
