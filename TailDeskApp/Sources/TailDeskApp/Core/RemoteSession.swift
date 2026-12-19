import AppKit
import CoreVideo
import Foundation
import Observation

/// Represents one independent remote desktop client connection with its own TailLink
/// engine (`TailDeskTransport` / TailLink), hardware HEVC decoder, Metal frame relay, audio player,
/// auto-reconnect state, and per-window display/quality controls.
@Observable
@MainActor
final class RemoteSession: Identifiable {
    let id: String
    var machine: MachineRecord
    let frameRelay = FrameRelay()

    var sessionState: String = "connecting"
    var sessionMessage: String = L10n.t("Connecting…", "正在建立连接…")
    var disconnectReason: String? = nil
    var activeHostAddress: String
    var isConnected: Bool = false
    var isClosed: Bool = false
    var isReconnecting: Bool = false
    var reconnectAttempt: Int = 0

    var remoteDisplays: [DisplayInfo] = []
    var activeRemoteDisplayID: UInt32 = 0
    var inputControlEnabled: Bool = true
    var hostEnforcedViewOnly: Bool = false
    var localCursorEnabled: Bool = true
    var remoteCursorShape: RemoteCursorShape = .arrow
    var captureShortcuts: Bool = false
    var relativeMouseMode: Bool = false
    var clipboardSyncEnabled: Bool = true
    var audioEnabled: Bool = true
    var micPassthroughEnabled: Bool = false
    var remotePrivacyActive: Bool = false
    var matchClientResolution: Bool = false
    var videoScaleMode: VideoScaleMode = .fit
    var zoomScale: Double = 1.0
    var showHUD: Bool = true
    var showStatsOverlay: Bool = false
    var isRecording: Bool = false
    var transientToast: String?

    // Remote File Browser state
    var remoteBrowsePath: String = "~"
    var remoteBrowseEntries: [RemoteFileEntry] = []
    var remoteBrowseLoading: Bool = false
    var remoteBrowseError: String? = nil

    // Telemetry state
    var qualityConfig: QualityConfig
    var codecStatus: CodecStatus = CodecStatus()
    var stats: SessionStats = SessionStats()
    var renderFps: Double = 0
    var decodeMs: Double = 0
    var latestLatency: LatencyBreakdownSample = LatencyBreakdownSample()
    var rttHistory: [Double] = []

    var onLog: ((String) -> Void)?
    var onFileEvent: ((String, String) -> Void)?
    var onPinRequired: ((MachineRecord, String?) -> Void)?
    var onClosed: ((String) -> Void)?
    var onPersistDevicePrefs: ((MachineRecord) -> Void)?
    var onOpenDisplayInNewWindow: ((MachineRecord, UInt32) -> Void)?

    private let bridge = TailDeskTransport()
    private let decoder = HEVCDecoder()
    private let audioPlayer = AudioPlayerEngine()
    private let micCapture = MicrophoneCaptureEngine()
    private let recorder = RemoteSessionRecorder()
    private let clipboardSync = ClipboardSync()
    private var toastTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private let decodeMeter = VideoMeter()
    private var desiredRemoteDisplayID: UInt32 = 0
    private var userInitiatedDisconnect = false
    private let downloadDir: String
    private let deviceID: String
    private var pendingSourcePaths: [String: String] = [:]
    private var tempZipPaths: Set<String> = []
    private var candidateHosts: [String] = []
    private var candidateHostIndex: Int = 0
    private var lastMatchedSize: CGSize = .zero

    init(
        id: String,
        machine: MachineRecord,
        deviceID: String,
        downloadDir: String,
        initialQuality: QualityConfig,
        localCursorEnabled: Bool,
        clipboardSyncEnabled: Bool,
        audioEnabled: Bool,
        initialDisplayID: UInt32? = nil
    ) {
        self.id = id
        self.machine = machine
        self.activeHostAddress = machine.host
        self.deviceID = deviceID
        self.downloadDir = downloadDir
        self.qualityConfig = machine.preferredQuality ?? initialQuality
        self.localCursorEnabled = localCursorEnabled
        self.clipboardSyncEnabled = clipboardSyncEnabled
        self.audioEnabled = machine.preferredAudio ?? audioEnabled
        self.captureShortcuts = machine.preferredCaptureShortcuts ?? false
        self.matchClientResolution = machine.matchClientResolution
        self.desiredRemoteDisplayID = initialDisplayID ?? machine.preferredDisplayID ?? 0

        var hosts = [machine.host]
        for alt in machine.alternateHosts where !alt.isEmpty && !hosts.contains(alt) {
            hosts.append(alt)
        }
        self.candidateHosts = hosts

        clipboardSync.enabled = self.clipboardSyncEnabled
        audioPlayer.setMuted(!self.audioEnabled)
        bridge.setDeviceID(deviceID)
        bridge.setDownloadDir(path: downloadDir)
        bridge.setQuality(self.qualityConfig)
        wireCallbacks()
    }

    private func wireCallbacks() {
        clipboardSync.onSendControlJSON = { [weak self] json in
            self?.bridge.sendControlJSON(json)
        }
        clipboardSync.onSyncNotice = { [weak self] msg in
            self?.onLog?(msg)
            self?.showToast(msg)
        }

        bridge.onState = { [weak self] state, msg in
            Task { @MainActor in
                guard let self, !self.isClosed else { return }
                self.sessionState = state
                self.sessionMessage = msg
                self.onLog?("[\(self.machine.name)] [\(state)] \(msg)")
                if state == "connected" {
                    self.isConnected = true
                    self.reconnectTask?.cancel()
                    self.isReconnecting = false
                    self.reconnectAttempt = 0
                    self.audioPlayer.start()
                    if self.clipboardSyncEnabled {
                        self.clipboardSync.start()
                    }
                    self.sendCursorModeToHost()
                    self.startKeepalive()
                    if let payload = self.encodeQualityConfigJSON(self.qualityConfig) {
                        self.bridge.sendControlJSON(payload)
                    }
                    if self.desiredRemoteDisplayID != 0 {
                        self.selectRemoteDisplay(self.desiredRemoteDisplayID)
                    }
                    if self.matchClientResolution {
                        self.syncClientResolutionToHost()
                    }
                } else if state == "disconnected" {
                    self.isConnected = false
                    self.clipboardSync.stop()
                    self.stopKeepalive()
                    self.audioPlayer.stop()
                    self.micCapture.stop()
                    self.micPassthroughEnabled = false
                    self.remotePrivacyActive = false
                    self.remoteCursorShape = .arrow
                    self.decoder.invalidate()
                    if !self.userInitiatedDisconnect && !self.isClosed {
                        self.disconnectReason = msg.isEmpty ? L10n.t("Network connection interrupted", "网络连接已中断") : msg
                        self.scheduleReconnect()
                    }
                }
            }
        }

        bridge.onVideoFrame = { [weak self] data, isKF, ptsUs in
            self?.decoder.decode(annexB: data, ptsUs: ptsUs, isKeyframe: isKF)
        }
        bridge.onVideoFrameWithMeta = { [weak self] data, isKF, ptsUs, ltrToken, timing in
            self?.decoder.decode(annexB: data, ptsUs: ptsUs, isKeyframe: isKF, ltrToken: ltrToken, timing: timing)
        }
        bridge.onFrameLost = { [weak self] in
            self?.decoder.enterRecoveryWait()
        }
        decoder.onReferenceDecoded = { [weak self] token in self?.bridge.sendLTRAck(token: token) }
        decoder.onDecodeError = { [weak self] in
            self?.decoder.enterRecoveryWait()
            self?.bridge.requestKeyframe()
        }

        bridge.onAudioFrame = { [weak self] pcm in
            guard let self, self.audioEnabled, !self.isClosed else { return }
            self.audioPlayer.playPCM16(pcm)
        }

        bridge.onControlJSON = { [weak self] json in
            Task { @MainActor in
                self?.handleControlJSON(json)
            }
        }

        bridge.onFileEventJSON = { [weak self] json in
            Task { @MainActor in
                guard let self else { return }
                self.onFileEvent?(self.id, json)
            }
        }

        bridge.onStats = { [weak self] s in
            Task { @MainActor in
                guard let self else { return }
                self.stats = s
                if s.rttMs > 0 {
                    self.rttHistory.append(s.rttMs)
                    if self.rttHistory.count > 48 {
                        self.rttHistory.removeFirst(self.rttHistory.count - 48)
                    }
                }
            }
        }

        frameRelay.onPresentedTiming = { [weak self] st in
            let enc = st.encodeDoneNs > st.displayNs ? Double(st.encodeDoneNs - st.displayNs) / 1e6 : 0
            let dec = st.decodeDoneNs > st.rxLastNs ? Double(st.decodeDoneNs - st.rxLastNs) / 1e6 : 0
            let ren = st.presentedNs > st.decodeDoneNs ? Double(st.presentedNs - st.decodeDoneNs) / 1e6 : 0
            let e2e = st.presentedNs > st.displayNs ? Double(st.presentedNs - st.displayNs) / 1e6 : 0
            let sample = LatencyBreakdownSample(
                captureToEncodeMs: min(80, enc),
                encodeToTxMs: 0.3,
                networkMs: 0,
                decodeMs: min(80, dec),
                renderMs: min(80, ren),
                totalE2EMs: min(250, e2e),
                timestamp: Date().timeIntervalSince1970
            )
            Task { @MainActor in
                self?.latestLatency = sample
            }
        }

        micCapture.onEncodedPacket = { [weak self] pkt in
            self?.bridge.sendAudio(pkt)
        }

        decoder.onDecodedFrame = { [weak self] pb, _, decMs, timing in
            self?.frameRelay.render(pb, timing: timing)
            guard let sample = self?.decodeMeter.record(decMs) else { return }
            Task { @MainActor in
                self?.decodeMs = sample.ms
                self?.renderFps = sample.fps
            }
        }

        decoder.onResolution = { [weak self] w, h in
            Task { @MainActor in
                self?.codecStatus.width = UInt32(w)
                self?.codecStatus.height = UInt32(h)
            }
        }
    }

    func connect(isReconnect: Bool = false, forceTakeover: Bool = false) async -> Result<Void, TailDeskError> {
        userInitiatedDisconnect = false
        isClosed = false
        if !isReconnect {
            remoteDisplays = []
            reconnectAttempt = 0
            isReconnecting = false
            disconnectReason = nil
            candidateHostIndex = 0
            sessionState = "connecting"
            sessionMessage = L10n.t("Connecting to \(activeHostAddress):\(machine.port)…", "正在连接 \(activeHostAddress):\(machine.port)…")
        } else if candidateHosts.count > 1 {
            // Multi-path failover: cycle between LAN and Tailscale alternate addresses on reconnect!
            candidateHostIndex = (candidateHostIndex + 1) % candidateHosts.count
            activeHostAddress = candidateHosts[candidateHostIndex]
            sessionMessage = L10n.t("Failing over to \(activeHostAddress):\(machine.port)…", "正在切换备用路径 \(activeHostAddress):\(machine.port)…")
        }
        renderFps = 0
        decodeMeter.reset()

        let host = activeHostAddress
        let port = machine.port
        let pin = machine.pin
        let tHttp0 = tailDeskUptimeNs()
        let res = await Task.detached { [bridge] in
            bridge.connectClient(host: host, port: port, pin: pin, forceTakeover: forceTakeover)
        }.value
        if ProcessInfo.processInfo.environment["TAILDESK_STAGE_TIMING"] == "1" {
            let ms = Double(tailDeskUptimeNs() - tHttp0) / 1e6
            FileHandle.standardError.write(Data(String(format: "[startup] client_connect_http=%.1fms\n", ms).utf8))
        }

        guard !userInitiatedDisconnect, !isClosed else {
            return .success(())
        }
        switch res {
        case .success(let viewOnly):
            hostEnforcedViewOnly = viewOnly
            bridge.setQuality(qualityConfig)
            onLog?(isReconnect ? L10n.t("Reconnecting TailLink session to \(machine.name) via \(host)…", "正在通过 \(host) 重建与 \(machine.name) 的 TailLink 会话…") : L10n.t("Starting TailLink session to \(machine.name) (\(host):\(port))", "已向 \(machine.name) (\(host):\(port)) 发起 TailLink 会话"))
            return .success(())
        case .failure(let err):
            // If initial connect fails and we have an alternate host (e.g. LAN unreachable -> try Tailscale), fail over immediately!
            if !isReconnect && candidateHostIndex + 1 < candidateHosts.count && err.message != "PAIRING_REQUIRED" && !err.message.hasPrefix("SESSION_BUSY:") {
                candidateHostIndex += 1
                activeHostAddress = candidateHosts[candidateHostIndex]
                onLog?(L10n.t("Primary path \(host) failed; trying alternate path \(activeHostAddress)…", "主路径 \(host) 不可达，自动切换备用路径 \(activeHostAddress)…"))
                return await connect(isReconnect: false, forceTakeover: forceTakeover)
            }
            if isReconnect && !userInitiatedDisconnect {
                onLog?(L10n.t("Reconnect failed for \(machine.name) (\(host)): \(err)", "重连 \(machine.name) (\(host)) 失败: \(err)"))
                scheduleReconnect()
            }
            return .failure(err)
        }
    }

    func disconnect() {
        guard !isClosed else { return }
        userInitiatedDisconnect = true
        isClosed = true
        isConnected = false
        isReconnecting = false
        reconnectAttempt = 0
        reconnectTask?.cancel()
        reconnectTask = nil
        stopKeepalive()
        clipboardSync.stop()
        audioPlayer.stop()
        micCapture.stop()
        micPassthroughEnabled = false
        if isRecording {
            stopRecording()
        }
        if inputControlEnabled && !hostEnforcedViewOnly {
            bridge.sendInput(.releaseAll)
        }
        bridge.sendControlJSON("{\"type\":\"bye\"}")
        decoder.invalidate()
        bridge.disconnect()
        remoteDisplays = []
        codecStatus.width = 0
        codecStatus.height = 0
        sessionState = "idle"
        sessionMessage = L10n.t("Disconnected", "已断开")
        onClosed?(id)
    }

    private func scheduleReconnect() {
        guard !userInitiatedDisconnect, !isClosed else { return }
        reconnectTask?.cancel()
        reconnectAttempt += 1
        isReconnecting = true
        let delay = min(15.0, pow(2.0, Double(min(reconnectAttempt - 1, 4))))
        sessionMessage = String(format: L10n.t("Connection lost. Reconnecting in %.0fs (attempt %d)…", "网络中断，%.0fs 后自动重连（第 %d 次）…"), delay, reconnectAttempt)
        onLog?("[\(machine.name)] \(sessionMessage)")

        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, !self.userInitiatedDisconnect, !self.isClosed else { return }
            _ = await self.connect(isReconnect: true)
        }
    }

    private func startKeepalive() {
        stopKeepalive()
        keepaliveTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled, !self.isClosed, self.sessionState == "connected" else { continue }
                let ts = UInt64(Date().timeIntervalSince1970 * 1000)
                if let json = self.encodeControlJSON(["type": "ping", "ts_ms": ts]) {
                    self.bridge.sendControlJSON(json)
                }
            }
        }
    }

    private func stopKeepalive() {
        keepaliveTask?.cancel()
        keepaliveTask = nil
    }

    // MARK: - Controls

    func sendInput(_ event: RemoteInputEvent) {
        guard inputControlEnabled, !hostEnforcedViewOnly, !isClosed else { return }
        bridge.sendInput(event)
    }

    func requestKeyframe() {
        bridge.requestKeyframe()
    }

    func selectRemoteDisplay(_ displayID: UInt32) {
        activeRemoteDisplayID = displayID
        desiredRemoteDisplayID = displayID
        if let json = encodeControlJSON(["type": "select_display", "display_id": displayID]) {
            bridge.sendControlJSON(json)
        }
        persistPerDevicePreferences()
    }

    func selectRemoteDisplay(atIndex index: Int) {
        guard remoteDisplays.indices.contains(index) else { return }
        let target = remoteDisplays[index]
        selectRemoteDisplay(target.id)
        showToast(L10n.t("Switched to display \(index + 1): \(target.name)", "已切换至显示器 \(index + 1)：\(target.name)"))
    }

    func applyQualityConfig(_ cfg: QualityConfig) {
        qualityConfig = cfg
        bridge.setQuality(cfg)
        if let str = encodeQualityConfigJSON(cfg) {
            bridge.sendControlJSON(str)
        }
        persistPerDevicePreferences()
    }

    private func persistPerDevicePreferences() {
        var updated = machine
        updated.preferredQuality = qualityConfig
        updated.preferredAudio = audioEnabled
        updated.preferredCaptureShortcuts = captureShortcuts
        updated.preferredDisplayID = activeRemoteDisplayID != 0 ? activeRemoteDisplayID : nil
        updated.matchClientResolution = matchClientResolution
        machine = updated
        onPersistDevicePrefs?(updated)
    }

    var currentBitrateChoice: Int {
        if qualityConfig.preset == .auto { return 0 }
        let choices = [10, 20, 35, 50, 80]
        return choices.min(by: { abs(Double($0) - qualityConfig.maxBitrateMbps) < abs(Double($1) - qualityConfig.maxBitrateMbps) }) ?? 35
    }

    func setBitrateChoice(_ mbps: Int) {
        var cfg = qualityConfig
        if mbps <= 0 {
            cfg.preset = .auto
            cfg.maxBitrateMbps = 40
            cfg.minBitrateMbps = 4
            cfg.staticSharp = true
            applyQualityConfig(cfg)
            showToast(L10n.t("Bitrate set to Auto Adaptive", "码率已切换为自动自适应"))
        } else {
            cfg.preset = mbps >= 50 ? .sharp : .balanced
            cfg.maxBitrateMbps = Double(mbps)
            cfg.minBitrateMbps = max(4.0, Double(mbps) * 0.75)
            cfg.staticSharp = true
            applyQualityConfig(cfg)
            showToast(L10n.t("Target bitrate set to \(mbps) Mbps", "目标码率已设为 \(mbps) Mbps"))
        }
    }

    var currentResolutionChoice: String {
        if qualityConfig.hidpi {
            return qualityConfig.scale >= 0.9 ? "hidpi_100" : "hidpi_75"
        } else {
            return qualityConfig.scale >= 0.9 ? "1x_100" : "1x_75"
        }
    }

    func setResolutionChoice(_ id: String) {
        var cfg = qualityConfig
        switch id {
        case "hidpi_100": cfg.hidpi = true; cfg.scale = 1.0
        case "hidpi_75": cfg.hidpi = true; cfg.scale = 0.75
        case "1x_100": cfg.hidpi = false; cfg.scale = 1.0
        default: cfg.hidpi = false; cfg.scale = 0.75
        }
        applyQualityConfig(cfg)
        showToast(L10n.t("Resolution set to \(resolutionTitle(for: id))", "分辨率已设为 \(resolutionTitle(for: id))"))
    }

    func resolutionTitle(for id: String) -> String {
        let disp = remoteDisplays.first(where: { $0.id == activeRemoteDisplayID }) ?? remoteDisplays.first
        let (hidpi, scale, tag): (Bool, Double, String) = switch id {
        case "hidpi_100": (true, 1.0, L10n.t("Native HiDPI", "原生 HiDPI"))
        case "hidpi_75": (true, 0.75, L10n.t("HiDPI 75%", "高清 75%"))
        case "1x_100": (false, 1.0, L10n.t("Standard 1x", "标准 1x"))
        default: (false, 0.75, L10n.t("Compact 75%", "省流 75%"))
        }
        guard let d = disp else { return tag }
        let logicalW = Double(d.width) / max(1.0, d.backingScale)
        let logicalH = Double(d.height) / max(1.0, d.backingScale)
        let factor = hidpi ? max(1.0, d.backingScale) : 1.0
        let w = max(640, Int((logicalW * factor * scale).rounded()) & ~1)
        let h = max(360, Int((logicalH * factor * scale).rounded()) & ~1)
        return "\(w)×\(h) (\(tag))"
    }

    var frameRateLimitNotice: String? {
        guard let display = remoteDisplays.first(where: { $0.id == activeRemoteDisplayID }),
              display.refreshRate.isFinite, (1...1000).contains(display.refreshRate) else { return nil }
        let hz = Int(display.refreshRate.rounded())
        guard qualityConfig.targetFps > hz else { return nil }
        return L10n.t("Host display: \(hz) Hz · up to \(hz) FPS", "被控屏幕 \(hz) Hz · 最高 \(hz) FPS")
    }

    func setTargetFps(_ fps: UInt32) {
        var cfg = qualityConfig
        cfg.targetFps = max(30, min(120, fps))
        applyQualityConfig(cfg)
        showToast(frameRateLimitNotice ?? L10n.t("Target frame rate set to \(cfg.targetFps) FPS", "目标帧率已设为 \(cfg.targetFps) FPS"))
    }

    func toggle10BitColor() {
        var cfg = qualityConfig
        cfg.prefer10bit.toggle()
        applyQualityConfig(cfg)
        showToast(cfg.prefer10bit ? L10n.t("10-bit color enabled", "已开启 10-bit 色彩") : L10n.t("Switched to 8-bit color", "已切换为 8-bit 色彩"))
    }

    func toggleInputControl() {
        if inputControlEnabled {
            bridge.sendInput(.releaseAll)
        }
        inputControlEnabled.toggle()
    }

    func toggleLocalCursor() {
        localCursorEnabled.toggle()
        if !localCursorEnabled {
            remoteCursorShape = .arrow
        }
        if sessionState == "connected" {
            sendCursorModeToHost()
        }
        showToast(localCursorEnabled ? L10n.t("Local zero-latency cursor enabled", "已开启本地零延迟光标") : L10n.t("Switched to remote cursor", "已切换为远端画面光标"))
    }

    func toggleClipboardSync() {
        clipboardSyncEnabled.toggle()
        clipboardSync.enabled = clipboardSyncEnabled
        if clipboardSyncEnabled && sessionState == "connected" {
            clipboardSync.start()
        } else if !clipboardSyncEnabled {
            clipboardSync.stop()
        }
        showToast(clipboardSyncEnabled ? L10n.t("Clipboard sync enabled", "双向剪贴板已开启") : L10n.t("Clipboard sync paused", "双向剪贴板已暂停"))
    }

    func toggleAudio() {
        audioEnabled.toggle()
        audioPlayer.setMuted(!audioEnabled)
        persistPerDevicePreferences()
        showToast(audioEnabled ? L10n.t("Remote stereo audio enabled", "已开启远端立体声") : L10n.t("Remote audio muted", "已静音远端声音"))
    }

    func toggleMicPassthrough() {
        if micPassthroughEnabled {
            micCapture.stop()
            micPassthroughEnabled = false
            showToast(L10n.t("Microphone passthrough off", "已关闭麦克风透传"))
        } else {
            if micCapture.start() {
                micPassthroughEnabled = true
                showToast(L10n.t("Microphone passthrough live", "已开启双向麦克风透传"))
            } else {
                showToast(L10n.t("Unable to access microphone", "无法访问本机麦克风，请检查权限"))
            }
        }
    }

    func toggleCaptureShortcuts() {
        captureShortcuts.toggle()
        persistPerDevicePreferences()
        if captureShortcuts {
            showToast(L10n.t("Shortcut capture enabled (⌃⌥Esc to exit)", "已开启系统快捷键透传（⌃⌥Esc 随时退出）"))
        } else {
            showToast(L10n.t("Shortcut capture disabled", "已关闭系统快捷键透传"))
        }
    }

    func toggleMatchClientResolution(for window: NSWindow? = nil) {
        matchClientResolution.toggle()
        persistPerDevicePreferences()
        if matchClientResolution {
            syncClientResolutionToHost(window: window)
            showToast(L10n.t("Matching remote virtual display to local screen", "已开启自适应虚拟屏分辨率匹配"))
        } else {
            if let json = encodeControlJSON(["type": "match_resolution", "enabled": false]) {
                bridge.sendControlJSON(json)
            }
            showToast(L10n.t("Restored host physical display", "已还原被控端物理显示器"))
        }
    }

    func syncClientResolutionToHost(window: NSWindow? = nil) {
        guard matchClientResolution, isConnected else { return }
        let screen = window?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let size = screen?.frame.size ?? CGSize(width: 1512, height: 982)
        let w = UInt32(max(800, min(3840, Int(size.width.rounded()))) & ~1)
        let h = UInt32(max(600, min(2400, Int(size.height.rounded()))) & ~1)
        let hiDPI = (screen?.backingScaleFactor ?? 2.0) >= 1.5
        let hz = Double(screen?.maximumFramesPerSecond ?? 60)
        if let json = encodeControlJSON([
            "type": "match_resolution",
            "enabled": true,
            "width": w,
            "height": h,
            "hidpi": hiDPI,
            "refresh_rate": hz,
        ]) {
            bridge.sendControlJSON(json)
        }
    }

    // MARK: - Screenshot, Recording, Remote Power & Volume

    func takeLocalScreenshot() {
        guard let pb = frameRelay.latestPixelBuffer() else {
            showToast(L10n.t("No video frame available yet", "暂无画面可截图"))
            return
        }
        let name = machine.name
        Task.detached(priority: .userInitiated) { [weak self] in
            let saved = RemoteScreenshotCapture.saveScreenshot(pixelBuffer: pb, machineName: name)
            await MainActor.run {
                if let url = saved {
                    self?.showToast(L10n.t("Saved screenshot: \(url.lastPathComponent)", "截图已存至桌面并复制：\(url.lastPathComponent)"))
                } else {
                    self?.showToast(L10n.t("Failed to save screenshot", "保存截图失败"))
                }
            }
        }
    }

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            let w = Int(codecStatus.width)
            let h = Int(codecStatus.height)
            guard w > 0, h > 0 else {
                showToast(L10n.t("Wait for video stream before recording", "请等待画面加载后再开始录制"))
                return
            }
            if let url = recorder.start(machineName: machine.name, width: w, height: h) {
                isRecording = true
                frameRelay.onFrameTap = { [recorder] pb in
                    recorder.append(pixelBuffer: pb)
                }
                showToast(L10n.t("Recording to \(url.lastPathComponent)", "正在录制会话至 \(url.lastPathComponent)"))
            } else {
                showToast(L10n.t("Failed to start recording", "启动录制失败"))
            }
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        frameRelay.onFrameTap = nil
        recorder.stop { [weak self] url in
            Task { @MainActor in
                if let url {
                    self?.showToast(L10n.t("Saved recording: \(url.lastPathComponent)", "录屏已保存至影片/TailDesk：\(url.lastPathComponent)"))
                }
            }
        }
    }

    func sendRemotePowerAction(_ action: String, label: String) {
        guard !hostEnforcedViewOnly else {
            showToast(L10n.t("Blocked in View-Only mode", "被控端当前为只读模式"))
            return
        }
        if let json = encodeControlJSON(["type": "power_action", "action": action]) {
            bridge.sendControlJSON(json)
            showToast(L10n.t("Sent \(label)", "已发送远端指令：\(label)"))
        }
    }

    func adjustRemoteVolume(delta: Float) {
        if let json = encodeControlJSON(["type": "volume_adjust", "delta": Double(delta)]) {
            bridge.sendControlJSON(json)
        }
    }

    // MARK: - Remote File Browser Client

    func browseRemoteDirectory(_ path: String) {
        remoteBrowseLoading = true
        remoteBrowseError = nil
        if let json = encodeControlJSON(["type": "fs_list", "path": path]) {
            bridge.sendControlJSON(json)
        }
    }

    func browseRemoteParent() {
        let cur = remoteBrowsePath.isEmpty ? "~" : remoteBrowsePath
        if cur == "/" || cur == "~" { return }
        let parent = (cur as NSString).deletingLastPathComponent
        browseRemoteDirectory(parent.isEmpty ? "/" : parent)
    }

    func pullRemoteFile(path: String, name: String) {
        if let json = encodeControlJSON(["type": "fs_pull", "path": path]) {
            bridge.sendControlJSON(json)
            showToast(L10n.t("Requesting \(name) from remote Mac…", "正在从远端拉取「\(name)」…"))
        }
    }

    func createRemoteFolder(at path: String) {
        if let json = encodeControlJSON(["type": "fs_mkdir", "path": path]) {
            bridge.sendControlJSON(json)
        }
    }

    func deleteRemoteFile(path: String) {
        if let json = encodeControlJSON(["type": "fs_delete", "path": path]) {
            bridge.sendControlJSON(json)
        }
    }

    func sendFileWithResume(path: String, offset: UInt64) {
        pendingSourcePaths[URL(fileURLWithPath: path).lastPathComponent] = path
        bridge.sendFile(path: path, resumeOffset: offset)
    }

    func toggleRelativeMouseMode() {
        relativeMouseMode.toggle()
        if relativeMouseMode {
            showToast(L10n.t("Relative mouse locked (⌃⌥Esc to release)", "已开启相对鼠标锁定（⌃⌥Esc 释放光标）"))
        } else {
            showToast(L10n.t("Relative mouse released", "已退出相对鼠标模式"))
        }
    }

    func reconnectNow() {
        guard !isClosed else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.connect(isReconnect: true)
        }
    }

    func toggleRemotePrivacyScreen() {
        let next = !remotePrivacyActive
        remotePrivacyActive = next
        if let json = encodeControlJSON(["type": "privacy_screen", "enabled": next]) {
            bridge.sendControlJSON(json)
        }
        showToast(next ? L10n.t("Remote privacy screen enabled", "已开启远端防窥黑屏") : L10n.t("Remote privacy screen disabled", "已关闭远端防窥黑屏"))
    }

    func sendShortcut(keyCode: UInt16, flags: NSEvent.ModifierFlags, label: String? = nil) {
        guard inputControlEnabled, !isClosed else { return }
        let cgFlags = InputModifierSanitizer.cgFlags(from: flags)
        bridge.sendInput(.keyDown(keyCode: keyCode, flags: cgFlags))
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(45))
            self?.bridge.sendInput(.keyUp(keyCode: keyCode, flags: cgFlags))
            try? await Task.sleep(for: .milliseconds(15))
            self?.bridge.sendInput(.flagsChanged(keyCode: 0, flags: 0))
        }
        if let label {
            showToast(L10n.t("Sent \(label)", "已发送 \(label)"))
        }
    }

    func sendFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if urls.count > 1 {
            showToast(L10n.t("Sending \(urls.count) item(s)…", "正在发送 \(urls.count) 个项目…"))
        }
        for url in urls {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let folderName = url.lastPathComponent
                showToast(L10n.t("Archiving folder \"\(folderName)\"…", "正在打包文件夹「\(folderName)」…"))
                Task { @MainActor [weak self] in
                    let zipURL = await Task.detached { () -> URL? in
                        let out = FileManager.default.temporaryDirectory.appendingPathComponent("\(folderName)-\(UUID().uuidString.prefix(6)).zip")
                        let proc = Process()
                        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                        proc.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", url.path, out.path]
                        do {
                            try proc.run()
                            proc.waitUntilExit()
                            return proc.terminationStatus == 0 ? out : nil
                        } catch {
                            return nil
                        }
                    }.value
                    guard let self, let zipURL else { return }
                    self.tempZipPaths.insert(zipURL.path)
                    self.pendingSourcePaths[zipURL.lastPathComponent] = zipURL.path
                    self.bridge.sendFile(path: zipURL.path)
                }
            } else {
                pendingSourcePaths[url.lastPathComponent] = url.path
                bridge.sendFile(path: url.path)
                if urls.count == 1 {
                    showToast(L10n.t("Sending \(url.lastPathComponent)…", "正在发送 \(url.lastPathComponent)…"))
                }
            }
        }
    }

    func cancelFileTransfer(_ transferID: UInt64) {
        bridge.cancelFile(transferID: transferID)
    }

    func sourcePathForPendingFile(named fileName: String) -> String? {
        pendingSourcePaths[fileName]
    }

    func cleanupTempZipIfNeeded(path: String?) {
        guard let path, tempZipPaths.remove(path) != nil else { return }
        try? FileManager.default.removeItem(atPath: path)
    }

    func updateDownloadDir(_ path: String) {
        bridge.setDownloadDir(path: path)
    }

    func pickAndSendFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = L10n.t("Send via TailLink", "通过 TailLink 发送")
        if panel.runModal() == .OK {
            sendFiles(panel.urls)
        }
    }

    func showToast(_ message: String) {
        toastTask?.cancel()
        transientToast = message
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            if !Task.isCancelled {
                self?.transientToast = nil
            }
        }
    }

    private func sendCursorModeToHost() {
        if let json = encodeControlJSON(["type": "cursor_mode", "hide_remote": localCursorEnabled]) {
            bridge.sendControlJSON(json)
        }
    }

    private func handleControlJSON(_ json: String) {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }

        switch type {
        case "displays":
            if let listData = try? JSONSerialization.data(withJSONObject: obj["displays"] ?? []),
               let list = try? JSONDecoder().decode([DisplayInfo].self, from: listData) {
                remoteDisplays = list
                if let active = obj["active_id"] as? NSNumber {
                    activeRemoteDisplayID = active.uint32Value
                } else if let first = list.first {
                    activeRemoteDisplayID = first.id
                }
            }
        case "codec_info":
            if let c = obj["codec"] as? String { codecStatus.codec = c }
            if let ch = obj["chroma"] as? String { codecStatus.chroma = ch }
            if let bd = obj["bit_depth"] as? NSNumber {
                codecStatus.bitDepth = bd.uint32Value
                decoder.setExpected10Bit(bd.uint32Value >= 10)
            }
            if let w = obj["width"] as? NSNumber { codecStatus.width = w.uint32Value }
            if let h = obj["height"] as? NSNumber { codecStatus.height = h.uint32Value }
        case "cursor_shape":
            if let raw = obj["shape"] as? String,
               let shape = RemoteCursorShape(rawValue: raw) {
                remoteCursorShape = shape
            }
        case "privacy_state":
            if let en = obj["enabled"] as? Bool {
                remotePrivacyActive = en
            }
        case "host_policy":
            if let vo = obj["view_only"] as? Bool {
                hostEnforcedViewOnly = vo
                showToast(vo
                    ? L10n.t("Host switched session to View-Only", "被控端已切换为仅限观看（只读）模式")
                    : L10n.t("Host enabled input control", "被控端已允许键鼠控制"))
            }
        case "volume_state":
            if let vol = (obj["volume"] as? NSNumber)?.doubleValue {
                showToast(L10n.t("Remote volume: \(Int((vol * 100).rounded()))%", "远端音量：\(Int((vol * 100).rounded()))%"))
            }
        case "fs_list_resp":
            remoteBrowseLoading = false
            if let resolved = obj["path"] as? String {
                remoteBrowsePath = resolved
            }
            remoteBrowseError = obj["error"] as? String
            if let rawEntries = obj["entries"],
               let data = try? JSONSerialization.data(withJSONObject: rawEntries),
               let decoded = try? JSONDecoder().decode([RemoteFileEntry].self, from: data) {
                remoteBrowseEntries = decoded
            } else if remoteBrowseError != nil {
                remoteBrowseEntries = []
            }
        case "fs_op_resp":
            if let err = obj["error"] as? String, !err.isEmpty {
                showToast(err)
            } else {
                browseRemoteDirectory(remoteBrowsePath.isEmpty ? "~" : remoteBrowsePath)
            }
        case "clipboard_text", "clipboard_begin", "clipboard_chunk", "clipboard_end":
            clipboardSync.handleControlMessage(type: type, obj: obj)
        default:
            break
        }
    }

    private func encodeQualityConfigJSON(_ cfg: QualityConfig) -> String? {
        struct Payload: Encodable {
            let type = "quality_config"
            let config: QualityConfig
        }
        guard let data = try? JSONEncoder().encode(Payload(config: cfg)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func encodeControlJSON(_ dict: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
