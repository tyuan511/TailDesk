import AppKit
import CoreGraphics
import CoreText
import Foundation
import QuartzCore

/// Runtime feature toggles (env `TAILDESK_FEAT_*` or UserDefaults) for bisecting individual TailLink features.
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
        let ud = UserDefaults.standard
        func flag(_ envKey: String, _ udKey: String, defaultVal: Bool) -> Bool {
            if let v = env[envKey] {
                return v == "1" || v.lowercased() == "true"
            }
            if ud.object(forKey: udKey) != nil {
                return ud.bool(forKey: udKey)
            }
            return defaultVal
        }
        return TLFeatureToggles(
            rsFEC: flag("TAILDESK_RS_FEC", "tl.feat.rsFEC", defaultVal: true),
            inflightCap: flag("TAILDESK_INFLIGHT_CAP", "tl.feat.inflightCap", defaultVal: true),
            kqueuePacing: flag("TAILDESK_KQUEUE_PACING", "tl.feat.kqueuePacing", defaultVal: true),
            svcZeroNack: flag("TAILDESK_SVC_ZERO_NACK", "tl.feat.svcZeroNack", defaultVal: true),
            owdBwe: flag("TAILDESK_OWD_BWE", "tl.feat.owdBwe", defaultVal: true),
            frameBurstPacing: flag("TAILDESK_FRAME_BURST", "tl.feat.frameBurstPacing", defaultVal: true),
            stageTiming: flag("TAILDESK_STAGE_TIMING", "tl.feat.stageTiming", defaultVal: false)
        )
    }
}

private let kMachTimebase: mach_timebase_info_data_t = {
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    return tb
}()

/// Convert raw `mach_absolute_time` ticks (e.g. `SCStreamFrameInfo.displayTime`) to nanoseconds.
@inline(__always)
func machTicksToNs(_ ticks: UInt64) -> UInt64 {
    if kMachTimebase.numer == kMachTimebase.denom { return ticks }
    return (ticks &* UInt64(kMachTimebase.numer)) / UInt64(kMachTimebase.denom)
}

/// Shared hardware `mach_absolute_time` clock in nanoseconds — identical to `SCStreamFrameInfo.displayTime`
/// and `MTLDrawable.presentedTime` (`CACurrentMediaTime()`).
@inline(__always)
func tailDeskUptimeNs() -> UInt64 {
    machTicksToNs(mach_absolute_time())
}

/// Optional per-frame stage timing (24 bytes wire format inside encrypted frame prefix when enabled).
/// All timestamps use hardware `mach_absolute_time` nanoseconds, directly subtractable on a single Mac!
struct FrameStageTimestamps: Sendable {
    var displayNs: UInt64 = 0     // ScreenCaptureKit displayTime (when compositor finished frame)
    var encodeDoneNs: UInt64 = 0  // VideoToolbox encode callback completion
    var txEnterNs: UInt64 = 0     // Frame entered transport TX
    // Receiver-populated fields:
    var rxFirstNs: UInt64 = 0     // First UDP shard of frame arrived
    var rxLastNs: UInt64 = 0      // Final UDP shard arrived & frame reassembled/decrypted
    var decodeDoneNs: UInt64 = 0  // VideoToolbox decode callback completion
    var presentedNs: UInt64 = 0   // MTLDrawable.presentedTime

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

/// Records real encoded frame traces (`TAILDESK_TRACE=<csvPath>`) for realistic benchmark replay.
final class FrameTraceRecorder: @unchecked Sendable {
    static let shared = FrameTraceRecorder()

    private let lock = NSLock()
    private var handle: FileHandle?
    private var t0Ns: UInt64 = 0

    private init() {
        if let path = ProcessInfo.processInfo.environment["TAILDESK_TRACE"], !path.isEmpty {
            let resolved = path == "1" ? "/tmp/taildesk_trace.csv" : path
            FileManager.default.createFile(atPath: resolved, contents: Data("t_ms,bytes,is_kf,is_droppable,dirty_ratio,capture_ms,hold_ms,encode_ms\n".utf8))
            handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: resolved))
            _ = try? handle?.seekToEnd()
        }
    }

    func record(bytes: Int, isKeyframe: Bool, isDroppable: Bool, dirtyRatio: Double,
                displayNs: UInt64, arrivalNs: UInt64, startNs: UInt64, doneNs: UInt64) {
        lock.lock()
        guard let h = handle else { lock.unlock(); return }
        let now = tailDeskUptimeNs()
        if t0Ns == 0 { t0Ns = now }
        let tMs = Double(now &- t0Ns) / 1_000_000.0
        func delta(_ a: UInt64, _ b: UInt64) -> Double {
            a > 0 && b >= a ? Double(b - a) / 1e6 : -1
        }
        let line = String(format: "%.2f,%d,%d,%d,%.4f,%.3f,%.3f,%.3f\n",
                          tMs, bytes, isKeyframe ? 1 : 0, isDroppable ? 1 : 0, dirtyRatio,
                          delta(displayNs, arrivalNs), delta(arrivalNs, startNs), delta(startNs, doneNs))
        try? h.write(contentsOf: Data(line.utf8))
        lock.unlock()
    }
}

/// Aggregates end-to-end stage latency distributions and freeze/recovery metrics for local testing.
final class BenchMetricsCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var presentations: [FrameStageTimestamps] = []

    // Keep cold-start timing separate from the steady-state distributions.
    // All differences here use only receiver-side timestamps.
    func firstFrameMetrics(since start: UInt64) -> [String: Double] {
        guard let st = lock.withLock({ presentations.first }), st.presentedNs >= start else { return [:] }
        var values = ["connect_to_present_ms": Double(st.presentedNs - start) / 1e6]
        if st.rxFirstNs >= start && st.rxLastNs >= st.rxFirstNs && st.presentedNs >= st.rxLastNs {
            values["first_frame_receive_ms"] = Double(st.rxLastNs - st.rxFirstNs) / 1e6
            values["first_frame_decode_present_ms"] = Double(st.presentedNs - st.rxLastNs) / 1e6
        }
        return values
    }
    private var decoded = 0
    private var committed = 0
    private var missingView = 0
    private var missingTiming = 0
    private let startNs = tailDeskUptimeNs()

    func recordDecoded(hasTiming: Bool) {
        lock.withLock {
            decoded += 1
            if !hasTiming { missingTiming += 1 }
        }
    }

    func recordRender(hasView: Bool, submitted: Bool) {
        lock.withLock {
            if !hasView { missingView += 1 }
            if submitted { committed += 1 }
        }
    }

    func recordPresented(_ st: FrameStageTimestamps) {
        lock.lock()
        defer { lock.unlock() }
        guard st.presentedNs > 0 else { return }
        presentations.append(st)
    }

    func summaryDict(startTraffic: BenchTraffic?, endTraffic: BenchTraffic?,
                     client: BenchProcessLoad?, host: BenchProcessLoad?,
                     stagesPath: String? = nil) -> [String: Any] {
        lock.lock()
        let elapsed = Double(tailDeskUptimeNs() - startNs) / 1e9
        let samples = presentations
        let frames = samples.count
        let counts = (decoded, committed, missingView, missingTiming)
        lock.unlock()

        // Defer all computation and optional trace I/O until after measurement.
        // Only real Metal presentations are represented, never dropped drawables.
        func durations(_ from: KeyPath<FrameStageTimestamps, UInt64>,
                       _ to: KeyPath<FrameStageTimestamps, UInt64>) -> [Double] {
            samples.compactMap { sample -> Double? in
                let a = sample[keyPath: from], b = sample[keyPath: to]
                guard a > 0, b >= a, b - a < 5_000_000_000 else { return nil }
                return Double(b - a) / 1e6
            }.sorted()
        }
        let g2g = durations(\.displayNs, \.presentedNs)
        let capEnc = durations(\.displayNs, \.encodeDoneNs)
        let tx = durations(\.rxFirstNs, \.rxLastNs)
        let net = durations(\.txEnterNs, \.rxFirstNs)
        let dec = durations(\.rxLastNs, \.decodeDoneNs)
        let pres = durations(\.decodeDoneNs, \.presentedNs)
        if let stagesPath, !stagesPath.isEmpty {
            var csv = "display,encode,tx,rxFirst,rxLast,decode,present\n"
            for st in samples.sorted(by: { $0.presentedNs < $1.presentedNs }) {
                csv += "\(st.displayNs),\(st.encodeDoneNs),\(st.txEnterNs),\(st.rxFirstNs),\(st.rxLastNs),\(st.decodeDoneNs),\(st.presentedNs)\n"
            }
            do {
                try csv.write(toFile: stagesPath, atomically: true, encoding: .utf8)
            } catch {
                FileHandle.standardError.write(Data("TAILDESK_BENCH_STAGES: \(error)\n".utf8))
            }
        }
        let frameTimes = BenchFrameTimes(timestampsNs: samples.map(\.presentedNs))
        let gaps = frameTimes.gapsMs
        let bandwidth = BenchBandwidth(start: startTraffic, end: endTraffic, seconds: elapsed)
        func pct(_ a: [Double], _ p: Double) -> Double {
            guard !a.isEmpty else { return 0 }
            let idx = min(a.count - 1, max(0, Int((Double(a.count - 1) * p).rounded())))
            return (a[idx] * 100).rounded() / 100
        }

        return [
            "frames": frames,
            "measured_seconds": elapsed,
            "presented_fps": (Double(frames) / max(0.001, elapsed) * 100).rounded() / 100,
            "decoded_frames": counts.0,
            "metal_submissions": counts.1,
            "missing_view": counts.2,
            "missing_timing": counts.3,
            "freezes_gt_100ms": gaps.count { $0 > 100 },
            "fps_1pct_low": benchJSON(frameTimes.onePercentLowFPS),
            "interframe_p99_ms": benchJSON(frameTimes.p99Ms),
            "bandwidth_mbps": benchJSON(bandwidth?.totalMbps),
            "rx_mbps": benchJSON(bandwidth?.rxMbps),
            "tx_mbps": benchJSON(bandwidth?.txMbps),
            "client_cpu_pct": benchJSON(client?.cpuPercent),
            "client_rss_mib": benchJSON(client?.rssMiB),
            "client_peak_rss_mib": benchJSON(client?.peakRSSMiB),
            "host_cpu_pct": benchJSON(host?.cpuPercent),
            "host_rss_mib": benchJSON(host?.rssMiB),
            "host_peak_rss_mib": benchJSON(host?.peakRSSMiB),
            // These aren't carried in the current timing prefix. Zero would
            // incorrectly imply the receiver measured both.
            "recovery_idrs": NSNull(),
            "g2g_p50_ms": pct(g2g, 0.50),
            "g2g_p95_ms": pct(g2g, 0.95),
            "g2g_p99_ms": pct(g2g, 0.99),
            "capture_plus_encode_p50_ms": pct(capEnc, 0.50),
            "encode_p50_ms": NSNull(),
            "tx_drain_p50_ms": pct(tx, 0.50),
            "tx_drain_p95_ms": pct(tx, 0.95),
            "net_oneway_p50_ms": pct(net, 0.50),
            "decode_p50_ms": pct(dec, 0.50),
            "present_wait_p50_ms": pct(pres, 0.50),
            "interframe_p95_ms": pct(gaps, 0.95),
            "interframe_max_ms": gaps.last ?? 0,
        ]
    }
}

/// Deterministic test-content scenes captured via single-window SCContentFilter (eliminates hall-of-mirrors).
enum BenchSceneKind: String, CaseIterable {
    case code     // Scrolling syntax-highlighted code editor
    case drag     // Dragging UI cards across a crisp desktop canvas
    case video    // Procedural moving gradient + high-frequency chroma/luma noise
    case typing   // Mostly static desktop with periodic blinking cursor + character typing
}

@MainActor
final class BenchSceneView: NSView {
    let scene: BenchSceneKind
    private var tick: Int = 0
    private var link: CADisplayLink?

    // Keep layout out of the per-refresh NSString drawing path. Only the
    // scroll offset changes between successive six-tick line advances.
    private var codeRows: [CTLine] = []
    private var firstCodeRow = -1
    private static let codeFont = NSFont.monospacedSystemFont(ofSize: 15, weight: .regular)
    private static let codeColors = [
        NSColor(calibratedRed: 0.52, green: 0.80, blue: 0.98, alpha: 1),
        NSColor(calibratedRed: 0.88, green: 0.89, blue: 0.92, alpha: 1),
        NSColor(calibratedRed: 0.65, green: 0.88, blue: 0.62, alpha: 1)
    ]

    private static let sampleCodeLines: [String] = [
        "import CryptoKit",
        "import ScreenCaptureKit",
        "import VideoToolbox",
        "",
        "final class TailLinkEngine: @unchecked Sendable {",
        "    private let txRing: [TLTxFrameSlot] = (0..<32).map { _ in TLTxFrameSlot() }",
        "    private var pacingRateMbps: Double = 36.0",
        "    private var minRttMs: Double = 9999.0",
        "",
        "    func encodeFrame(_ pb: CVPixelBuffer, pts: CMTime, dirtyRatio: Double) {",
        "        let wantStatic = dirtyRatio < 0.015",
        "        let q: Double = wantStatic ? 0.92 : 0.72",
        "        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: q as CFNumber)",
        "        // Cauchy GF(2^8) Reed-Solomon parity protects against burst and random erasures",
        "        TailLinkRS.shared.encode(dataPtrs: dPtrs, dataLens: dLens, parityPtrs: pPtrs, shardLen: mtu)",
        "    }",
        "}",
    ]

    init(frame: NSRect, scene: BenchSceneKind) {
        self.scene = scene
        super.init(frame: frame)
        wantsLayer = true
    }

    func start(on screen: NSScreen) {
        stop()
        // Generate a new scene on each display refresh, not a free-running 60 Hz timer.
        let link = screen.displayLink(target: self, selector: #selector(advance))
        let hz = Float(min(120, max(1, screen.maximumFramesPerSecond)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func advance() {
        tick &+= 1
        needsDisplay = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func stop() {
        link?.invalidate()
        link = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let w = bounds.width
        let h = bounds.height

        switch scene {
        case .code:
            ctx.setFillColor(NSColor(calibratedRed: 0.10, green: 0.11, blue: 0.14, alpha: 1).cgColor)
            ctx.fill(bounds)
            let lineH: CGFloat = 24
            let scrollPx = CGFloat((tick * 4) % Int(lineH * CGFloat(Self.sampleCodeLines.count)))
            let rows = Int(h / lineH) + 3
            let first = tick / 6
            if firstCodeRow != first || codeRows.count != rows {
                firstCodeRow = first
                codeRows = (0..<rows).map { r in
                    let index = (first + r) % Self.sampleCodeLines.count
                    let text = String(format: "%04d  ", first + r) + Self.sampleCodeLines[index]
                    let line = NSAttributedString(string: text, attributes: [
                        .font: Self.codeFont,
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): Self.codeColors[index % 3].cgColor
                    ])
                    return CTLineCreateWithAttributedString(line)
                }
            }
            ctx.textMatrix = .identity
            let baseline = h + scrollPx.truncatingRemainder(dividingBy: lineH) - floor(Self.codeFont.descender)
            for (r, line) in codeRows.enumerated() {
                ctx.textPosition = CGPoint(x: 24, y: baseline - CGFloat(r) * lineH)
                CTLineDraw(line, ctx)
            }
        case .drag:
            ctx.setFillColor(NSColor(calibratedRed: 0.14, green: 0.16, blue: 0.22, alpha: 1).cgColor)
            ctx.fill(bounds)
            let angle = Double(tick) * 0.045
            let cx = w * 0.5 + CGFloat(cos(angle)) * (w * 0.28)
            let cy = h * 0.5 + CGFloat(sin(angle * 1.3)) * (h * 0.26)
            let card = CGRect(x: cx - 220, y: cy - 140, width: 440, height: 280)
            ctx.setFillColor(NSColor(calibratedRed: 0.96, green: 0.97, blue: 0.99, alpha: 1).cgColor)
            ctx.fill(card)
            ctx.setStrokeColor(NSColor.systemBlue.cgColor)
            ctx.setLineWidth(3)
            ctx.stroke(card)
            let title = "TailDesk Drag Window Benchmark — Frame \(tick)"
            (title as NSString).draw(
                at: NSPoint(x: card.minX + 20, y: card.maxY - 40),
                withAttributes: [.font: NSFont.systemFont(ofSize: 18, weight: .semibold), .foregroundColor: NSColor.black]
            )
            for bar in 0..<6 {
                let bw = CGFloat(120 + ((bar * 53 + tick * 3) % 240))
                ctx.setFillColor(NSColor(calibratedHue: CGFloat(bar) / 6.0, saturation: 0.65, brightness: 0.85, alpha: 1).cgColor)
                ctx.fill(CGRect(x: card.minX + 20, y: card.minY + 24 + CGFloat(bar) * 32, width: bw, height: 20))
            }
        case .video:
            // High-entropy moving color tiles + scrolling bars to approximate real video bitrate
            let cols = 16, rows = 10
            let cw = w / CGFloat(cols), ch = h / CGFloat(rows)
            for r in 0..<rows {
                for c in 0..<cols {
                    let hue = CGFloat(((c * 17 + r * 29 + tick * 5) % 360)) / 360.0
                    let bri = 0.35 + 0.55 * CGFloat(((c * 31 ^ r * 13 ^ tick * 7) & 0x3F)) / 63.0
                    ctx.setFillColor(NSColor(calibratedHue: hue, saturation: 0.78, brightness: bri, alpha: 1).cgColor)
                    ctx.fill(CGRect(x: CGFloat(c) * cw, y: CGFloat(r) * ch, width: cw + 1, height: ch + 1))
                }
            }
            let xBar = CGFloat((tick * 11) % Int(max(1, w)))
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fill(CGRect(x: xBar, y: 0, width: 12, height: h))
        case .typing:
            ctx.setFillColor(NSColor(calibratedRed: 0.11, green: 0.11, blue: 0.13, alpha: 1).cgColor)
            ctx.fill(bounds)
            let font = NSFont.monospacedSystemFont(ofSize: 18, weight: .regular)
            let full = "func tailDeskTypingTest() { /* deterministic mostly-static editor workload */ }"
            let chars = (tick / 12) % (full.count + 1)
            let shown = String(full.prefix(chars)) + (((tick / 30) % 2 == 0) ? "▎" : " ")
            (shown as NSString).draw(at: NSPoint(x: 40, y: h - 100), withAttributes: [.font: font, .foregroundColor: NSColor.white])
        }

        // Frame counter badge (top-left, crisp contrast)
        let badge = String(format: "SCENE:%@  F:%06d", scene.rawValue.uppercased(), tick)
        (badge as NSString).draw(
            at: NSPoint(x: 16, y: 12),
            withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .bold), .foregroundColor: NSColor.yellow]
        )
    }
}

@MainActor
final class BenchSceneWindowController {
    private var window: NSWindow?
    private var sceneView: BenchSceneView?

    var windowNumber: Int { window?.windowNumber ?? 0 }

    func open(scene: BenchSceneKind) -> CGWindowID {
        close()
        let rect = NSRect(x: 60, y: 60, width: 1440, height: 900)
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "TailDesk Bench Scene (\(scene.rawValue))"
        // Keep part of the source visible behind the offset bench viewer;
        // AppKit can throttle drawing when other apps completely cover it.
        win.level = .floating
        win.isReleasedWhenClosed = false
        let view = BenchSceneView(frame: NSRect(origin: .zero, size: rect.size), scene: scene)
        win.contentView = view
        win.orderFrontRegardless()
        if let screen = win.screen ?? NSScreen.main { view.start(on: screen) }
        self.window = win
        self.sceneView = view
        return CGWindowID(win.windowNumber)
    }

    func close() {
        sceneView?.stop()
        sceneView = nil
        window?.close()
        window = nil
    }
}
