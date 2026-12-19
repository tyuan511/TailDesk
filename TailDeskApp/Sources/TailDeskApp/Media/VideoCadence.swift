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
