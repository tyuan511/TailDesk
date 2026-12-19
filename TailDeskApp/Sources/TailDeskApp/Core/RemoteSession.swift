import AppKit
import CoreVideo
import Foundation
import Observation

/// Represents one independent remote desktop client connection with its own WebRTC
/// engine (`TailDeskBridge`), hardware HEVC decoder, Metal frame relay, audio player,
/// auto-reconnect state, and per-window display/quality controls.
@Observable
@MainActor
final class RemoteSession: Identifiable {
    let id: String
    let machine: MachineRecord
    let frameRelay = FrameRelay()
    let benchMetrics = BenchMetricsCollector()

    var sessionState: String = "connecting"
    var sessionMessage: String = L10n.t("Connecting…", "正在建立连接…")
    var isConnected: Bool = false
    var isClosed: Bool = false
    var isReconnecting: Bool = false
    var reconnectAttempt: Int = 0

    var remoteDisplays: [DisplayInfo] = []
    var activeRemoteDisplayID: UInt32 = 0
    var inputControlEnabled: Bool = true
    var localCursorEnabled: Bool = true
    var remoteCursorShape: RemoteCursorShape = .arrow
    var captureShortcuts: Bool = false
    var clipboardSyncEnabled: Bool = true
    var audioEnabled: Bool = true
    var remotePrivacyActive: Bool = false
    var videoScaleMode: VideoScaleMode = .fit
    var showHUD: Bool = true
    var transientToast: String?

    var qualityConfig: QualityConfig
    var codecStatus: CodecStatus = CodecStatus()
    var stats: SessionStats = SessionStats()
    var renderFps: Double = 0
    var decodeMs: Double = 0

    var onLog: ((String) -> Void)?
    var onFileEvent: ((String, String) -> Void)?
    var onPinRequired: ((MachineRecord, String?) -> Void)?
    var onClosed: ((String) -> Void)?

    private let bridge = TailDeskTransport()
    private let decoder = HEVCDecoder()
    private let audioPlayer = AudioPlayerEngine()
    private let clipboardSync = ClipboardSync()
    private var toastTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var decodeFrameCount = 0
    private var fpsWindowStart = CFAbsoluteTimeGetCurrent()
    private var decodeMsWindow: Double = 0
    private var desiredRemoteDisplayID: UInt32 = 0
    private var userInitiatedDisconnect = false
    private let downloadDir: String
    private let deviceID: String
    private var pendingSourcePaths: [String: String] = [:]
    private var tempZipPaths: Set<String> = []

    init(
        id: String,
        machine: MachineRecord,
        deviceID: String,
        downloadDir: String,
        initialQuality: QualityConfig,
        localCursorEnabled: Bool,
        clipboardSyncEnabled: Bool,
        audioEnabled: Bool,
        transportMode: TransportMode = .tailLink,
        tailLinkEncrypt: Bool = true
    ) {
        self.id = id
        self.machine = machine
        self.deviceID = deviceID
        self.downloadDir = downloadDir
        self.qualityConfig = initialQuality
        self.localCursorEnabled = localCursorEnabled
        self.clipboardSyncEnabled = clipboardSyncEnabled
        self.audioEnabled = audioEnabled

        clipboardSync.enabled = clipboardSyncEnabled
        audioPlayer.setMuted(!audioEnabled)
        bridge.setPreferredMode(transportMode)
        bridge.setEncryptionEnabled(tailLinkEncrypt)
        bridge.setDeviceID(deviceID)
        bridge.setDownloadDir(path: downloadDir)
        bridge.setQuality(initialQuality)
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
                } else if state == "disconnected" {
                    self.isConnected = false
                    self.clipboardSync.stop()
                    self.stopKeepalive()
                    self.audioPlayer.stop()
                    self.remotePrivacyActive = false
                    self.remoteCursorShape = .arrow
                    self.decoder.invalidate()
                    if !self.userInitiatedDisconnect && !self.isClosed {
                        self.scheduleReconnect()
                    }
                }
            }
        }

        bridge.onVideoFrame = { [weak self] data, isKF, ptsUs in
            self?.decoder.decode(annexB: data, ptsUs: ptsUs, isKeyframe: isKF)
        }
        bridge.onVideoFrameWithMeta = { [weak self] data, isKF, ptsUs, ltrToken, timing in
            if isKF { self?.benchMetrics.recordRecoveryIDR() }
            if ltrToken != 0 { self?.bridge.sendLTRAck(token: ltrToken) }
            self?.decoder.decode(annexB: data, ptsUs: ptsUs, isKeyframe: isKF, ltrToken: ltrToken, timing: timing)
        }
        bridge.onFrameLost = { [weak self] in
            self?.decoder.enterRecoveryWait()
        }
        decoder.onDecodeError = { [weak self] in
            self?.decoder.enterRecoveryWait()
            self?.bridge.requestRefresh()
        }
        frameRelay.onFramePresented = { [weak self] st in
            self?.benchMetrics.recordPresented(st)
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
                self?.stats = s
            }
        }

        decoder.onDecodedFrame = { [weak self] pb, _, decMs, timing in
            self?.frameRelay.render(pb, timing: timing)
            Task { @MainActor in
                guard let self else { return }
                self.decodeMsWindow = self.decodeMsWindow == 0 ? decMs : (self.decodeMsWindow * 0.8 + decMs * 0.2)
                self.decodeMs = (self.decodeMsWindow * 10).rounded() / 10
                self.decodeFrameCount += 1
                let now = CFAbsoluteTimeGetCurrent()
                let dt = now - self.fpsWindowStart
                if dt >= 0.5 {
                    self.renderFps = ((Double(self.decodeFrameCount) / dt) * 10).rounded() / 10
                    self.decodeFrameCount = 0
                    self.fpsWindowStart = now
                }
            }
        }

        decoder.onResolution = { [weak self] w, h in
            Task { @MainActor in
                self?.codecStatus.width = UInt32(w)
                self?.codecStatus.height = UInt32(h)
            }
        }
    }

    func connect(isReconnect: Bool = false) async -> Result<Void, TailDeskError> {
        userInitiatedDisconnect = false
        isClosed = false
        if !isReconnect {
            remoteDisplays = []
            desiredRemoteDisplayID = 0
            reconnectAttempt = 0
            isReconnecting = false
            sessionState = "connecting"
            sessionMessage = L10n.t("Connecting to \(machine.host):\(machine.port)…", "正在连接 \(machine.host):\(machine.port)…")
        }
        renderFps = 0
        decodeFrameCount = 0
        fpsWindowStart = CFAbsoluteTimeGetCurrent()

        let host = machine.host
        let port = machine.port
        let pin = machine.pin
        let res = await Task.detached { [bridge] in
            bridge.connectClient(host: host, port: port, pin: pin)
        }.value

        guard !userInitiatedDisconnect, !isClosed else {
            return .success(())
        }
        switch res {
        case .success:
            bridge.setQuality(qualityConfig)
            onLog?(isReconnect ? L10n.t("Reconnecting WebRTC session to \(machine.name)…", "正在重建与 \(machine.name) 的 WebRTC 会话…") : L10n.t("Starting WebRTC session to \(machine.name) (\(host):\(port))", "已向 \(machine.name) (\(host):\(port)) 发起 WebRTC 会话"))
            return .success(())
        case .failure(let err):
            if isReconnect && !userInitiatedDisconnect {
                onLog?(L10n.t("Reconnect failed for \(machine.name): \(err)", "重连 \(machine.name) 失败: \(err)"))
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
        if inputControlEnabled {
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
        guard inputControlEnabled, !isClosed else { return }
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

    func setTargetFps(_ fps: UInt32) {
        var cfg = qualityConfig
        cfg.targetFps = max(30, min(120, fps))
        applyQualityConfig(cfg)
        showToast(L10n.t("Target frame rate set to \(cfg.targetFps) FPS", "目标帧率已设为 \(cfg.targetFps) FPS"))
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
        showToast(audioEnabled ? L10n.t("Remote stereo audio enabled", "已开启远端立体声") : L10n.t("Remote audio muted", "已静音远端声音"))
    }

    func toggleCaptureShortcuts() {
        captureShortcuts.toggle()
        showToast(captureShortcuts ? L10n.t("Shortcut capture enabled", "已开启系统快捷键透传") : L10n.t("Shortcut capture disabled", "已关闭系统快捷键透传"))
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

    func pickAndSendFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = L10n.t("Send via WebRTC", "通过 WebRTC 发送")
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
