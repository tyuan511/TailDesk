import AppKit
import AVFoundation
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
    var captureShortcuts: Bool = true
    var relativeMouseMode: Bool = false
    var clipboardSyncEnabled: Bool = true
    var audioEnabled: Bool = true
    var micPassthroughEnabled: Bool = false
    var remotePrivacyActive: Bool = false
    var remoteInputLocked: Bool = false
    var remoteScreenLocked: Bool = false
    var remoteIsLoginWindow: Bool = false
    var remoteUnlockAllowed: Bool = false
    var remoteSystemServiceInstalled: Bool = false
    var isUnlockingRemote: Bool = false
    var remoteUnlockError: String? = nil
    var remoteLockPromptDismissed: Bool = false
    var remoteCaptureErrorCode: String? = nil
    var remoteCaptureErrorMessage: String? = nil
    var hasDecodedFirstFrame: Bool = false
    var remoteHostUpdating: Bool = false
    var remoteUpdatingVersion: String = ""
    var autoUnlockOnConnect: Bool = false
    var hasSavedUnlockPassword: Bool = false
    var laserAnnotateMode: Bool = false
    var matchClientResolution: Bool = false
    var activeVirtualPreset: VirtualDisplayPreset = .matchLocal
    var videoScaleMode: VideoScaleMode = .fit
    var sharpnessLevel: SharpnessLevel = .auto
    var modifierRemap: ModifierRemapMode = .none
    var mouseSensitivity: Double = 1.0 {
        didSet { gamepadBridge.sensitivity = mouseSensitivity }
    }
    var preferTabbedWindows: Bool = false
    var customMacros: [CustomShortcutMacro] = CustomShortcutMacro.defaults
    var gamepadEnabled: Bool = false
    var gamepadProfile: GamepadMappingProfile = .gamingWASD
    var connectedGamepads: [String] = []
    var zoomScale: Double = 1.0
    var showHUD: Bool = true
    var showStatsOverlay: Bool = false {
        didSet {
            statsOverlayThrottle.setActive(showStatsOverlay)
        }
    }
    var showCollabDrawer: Bool = false
    var unreadChatCount: Int = 0
    var chatMessages: [ChatMessageItem] = []
    var clipboardHistory: [ClipboardHistoryItem] = []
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
    var onFileResumeReady: ((String, UInt64, UInt64) -> Void)?
    var onDisconnectedByPeer: ((String) -> Void)?
    var onPinRequired: ((MachineRecord, String?) -> Void)?
    var onClosed: ((String) -> Void)?
    var onPersistDevicePrefs: ((MachineRecord) -> Void)?
    var onThumbnailUpdated: (() -> Void)?

    private let bridge: TailDeskTransport
    var sessionTraffic: BenchTraffic? { bridge.sessionTraffic }
    private let decoder = HEVCDecoder()
    private let audioPlayer = AudioPlayerEngine()
    private let micCapture = MicrophoneCaptureEngine()
    private let recorder = RemoteSessionRecorder()
    private let gamepadBridge = GamepadBridge()
    private let clipboardSync = ClipboardSync()
    private final class StatsOverlayThrottle: @unchecked Sendable {
        private let lock = NSLock()
        private var active = false
        private var lastNs: UInt64 = 0

        func setActive(_ v: Bool) {
            lock.withLock { active = v }
        }

        func shouldPublish(nowNs: UInt64) -> Bool {
            lock.withLock {
                guard active, nowNs &- lastNs >= 200_000_000 else { return false }
                lastNs = nowNs
                return true
            }
        }
    }

    private final class PeerByeState: @unchecked Sendable {
        private let lock = NSLock()
        private var received = false

        func reset() { lock.withLock { received = false } }
        func mark() { lock.withLock { received = true } }
        func markIfUnset() -> Bool {
            lock.withLock {
                if received { return false }
                received = true
                return true
            }
        }
        func isSet() -> Bool { lock.withLock { received } }
    }

    private let peerByeState = PeerByeState()
    private let hostUpdatingState = PeerByeState()
    private var toastTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var startupKeyframeTask: Task<Void, Never>?
    private let firstFrameDecodedState = PeerByeState()
    private var browseTimeoutTask: Task<Void, Never>?
    private let statsOverlayThrottle = StatsOverlayThrottle()
    private var connectedAtEpoch: UInt64 = 0
    private var lastThumbnailCaptureAt: TimeInterval = 0
    private let decodeMeter = VideoMeter()
    private var desiredRemoteDisplayID: UInt32 = 0
    private var userInitiatedDisconnect = false
    private let downloadDir: String
    private let deviceID: String

    private var candidateHosts: [String] = []
    private var candidateHostIndex: Int = 0
    private var lastMatchedSize: CGSize = .zero
    private var autoUnlockAttemptedThisConnection: Bool = false

    init(
        id: String,
        trustStore: TrustedPeerStore = .shared,
        machine: MachineRecord,
        deviceID: String,
        downloadDir: String,
        initialQuality: QualityConfig,
        localCursorEnabled: Bool,
        clipboardSyncEnabled: Bool,
        audioEnabled: Bool,
        sharpnessLevel: SharpnessLevel = .auto,
        modifierRemap: ModifierRemapMode = .none,
        preferTabbedWindows: Bool = false,
        customMacros: [CustomShortcutMacro] = CustomShortcutMacro.defaults,
        initialDisplayID: UInt32? = nil
    ) {
        self.id = id
        self.bridge = TailDeskTransport(trustStore: trustStore)
        self.machine = machine
        self.activeHostAddress = machine.host
        self.deviceID = deviceID
        self.downloadDir = downloadDir
        self.qualityConfig = machine.preferredQuality ?? initialQuality
        self.localCursorEnabled = localCursorEnabled
        self.clipboardSyncEnabled = clipboardSyncEnabled
        self.audioEnabled = machine.preferredAudio ?? audioEnabled
        self.captureShortcuts = machine.preferredCaptureShortcuts ?? true
        self.matchClientResolution = machine.matchClientResolution
        self.activeVirtualPreset = machine.preferredVirtualPreset ?? .matchLocal
        self.autoUnlockOnConnect = machine.autoUnlockOnConnect
        self.hasSavedUnlockPassword = UnlockCredentialStore.hasCredential(forKey: UnlockCredentialStore.accountKey(for: machine))
        self.sharpnessLevel = sharpnessLevel
        self.modifierRemap = modifierRemap
        self.preferTabbedWindows = preferTabbedWindows
        self.customMacros = customMacros
        self.desiredRemoteDisplayID = initialDisplayID ?? machine.preferredDisplayID ?? 0
        self.connectedGamepads = gamepadBridge.connectedControllerNames

        var hosts = [machine.host]
        for alt in machine.alternateHosts where !alt.isEmpty && !hosts.contains(alt) {
            hosts.append(alt)
        }
        self.candidateHosts = hosts

        clipboardSync.enabled = self.clipboardSyncEnabled
        audioPlayer.setMuted(!self.audioEnabled)
        bridge.setDeviceID(deviceID)
        bridge.setDownloadDir(path: downloadDir)
        frameRelay.setWiFiPacing(qualityConfig.wifiPacing)
        decoder.setExpectedFormat(
            is10Bit: self.qualityConfig.prefer10bit,
            is444: self.qualityConfig.prefer444
        )
        bridge.setQuality(self.qualityConfig)
        wireCallbacks()
    }

    private func wireCallbacks() {
        clipboardSync.onSendControlJSON = { [weak self] json in
            self?.bridge.sendControlJSON(json)
        }
        clipboardSync.onSyncNotice = { [weak self] msg in
            guard let self else { return }
            self.onLog?(msg)
            self.showToast(msg)
            let isRemote = msg.contains("Received") || msg.contains("已接收")
            let isImage = msg.contains("image") || msg.contains("图片")
            let currentText = isImage ? nil : NSPasteboard.general.string(forType: .string)
            let preview = currentText.map { String($0.prefix(120)).replacingOccurrences(of: "\n", with: " ") } ?? msg
            self.clipboardHistory.insert(
                ClipboardHistoryItem(
                    kind: isImage ? "image" : "text",
                    preview: preview,
                    fullText: currentText,
                    direction: isRemote ? "remote" : "local",
                    timestamp: Date()
                ),
                at: 0
            )
            if self.clipboardHistory.count > 12 {
                self.clipboardHistory.removeLast(self.clipboardHistory.count - 12)
            }
        }

        gamepadBridge.onInputEvent = { [weak self] ev in
            self?.sendInput(ev)
        }
        gamepadBridge.onControllersChanged = { [weak self] names in
            self?.connectedGamepads = names
        }

        bridge.onPeerBye = { [weak self] in
            self?.peerByeState.mark()
        }

        bridge.onState = { [weak self] state, msg in
            Task { @MainActor in
                guard let self, !self.isClosed else { return }
                self.sessionState = state
                self.sessionMessage = msg
                self.onLog?("[\(self.machine.name)] [\(state)] \(msg)")
                if state == "connected" {
                    let wasHostUpdating = self.hostUpdatingState.isSet() || self.remoteHostUpdating
                    self.hostUpdatingState.reset()
                    self.remoteHostUpdating = false
                    self.remoteUpdatingVersion = ""
                    self.isConnected = true
                    self.connectedAtEpoch = UInt64(Date().timeIntervalSince1970)
                    self.reconnectTask?.cancel()
                    self.isReconnecting = false
                    self.reconnectAttempt = 0
                    if wasHostUpdating {
                        self.showToast(L10n.t("Remote Mac updated and reconnected", "远端更新完成，已自动重连"))
                    }
                    self.autoUnlockAttemptedThisConnection = false
                    self.remoteUnlockError = nil
                    self.remoteLockPromptDismissed = false
                    self.hasSavedUnlockPassword = UnlockCredentialStore.hasCredential(forKey: self.unlockCredentialKey)
                    self.audioPlayer.start()
                    if self.clipboardSyncEnabled {
                        self.clipboardSync.start()
                    }
                    self.sendCursorModeToHost()
                    self.startKeepalive()
                    self.armStartupKeyframeWatchdog()
                    if let payload = self.encodeQualityConfigJSON(self.qualityConfig) {
                        self.bridge.sendControlJSON(payload)
                    }
                    if self.matchClientResolution {
                        self.sendVirtualDisplayPresetToHost(self.activeVirtualPreset)
                    } else if self.desiredRemoteDisplayID != 0 {
                        self.selectRemoteDisplay(self.desiredRemoteDisplayID)
                    }
                } else if state == "disconnected" {
                    self.isConnected = false
                    self.clipboardSync.stop()
                    self.stopKeepalive()
                    self.startupKeyframeTask?.cancel()
                    self.startupKeyframeTask = nil
                    self.firstFrameDecodedState.reset()
                    self.hasDecodedFirstFrame = false
                    self.browseTimeoutTask?.cancel()
                    self.browseTimeoutTask = nil
                    self.remoteBrowseLoading = false
                    self.audioPlayer.stop()
                    self.micCapture.stop()
                    self.micPassthroughEnabled = false
                    self.gamepadBridge.stop()
                    self.gamepadEnabled = false
                    if self.isRecording {
                        self.stopRecording()
                    }
                    self.remotePrivacyActive = false
                    self.remoteInputLocked = false
                    self.remoteScreenLocked = false
                    self.remoteIsLoginWindow = false
                    self.isUnlockingRemote = false
                    self.remoteUnlockError = nil
                    self.remoteLockPromptDismissed = false
                    self.remoteCaptureErrorCode = nil
                    self.remoteCaptureErrorMessage = nil
                    self.autoUnlockAttemptedThisConnection = false
                    self.laserAnnotateMode = false
                    self.remoteCursorShape = .arrow
                    self.decoder.invalidate()
                    if self.peerByeState.isSet() && !self.hostUpdatingState.isSet() {
                        self.disconnectReason = L10n.t("Host ended the session", "对方已断开连接")
                        self.onDisconnectedByPeer?(self.machine.name)
                        self.disconnect()
                    } else if !self.userInitiatedDisconnect && !self.isClosed {
                        if self.hostUpdatingState.isSet() {
                            self.peerByeState.reset()
                            self.remoteHostUpdating = true
                            self.disconnectReason = nil
                            self.scheduleReconnect()
                        } else {
                            self.disconnectReason = msg.isEmpty ? L10n.t("Network connection interrupted", "网络连接已中断") : msg
                            self.scheduleReconnect()
                        }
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
                    let floorRtt = self.rttHistory.suffix(8).min() ?? s.rttMs
                    let jitterMs = max(0.0, s.rttMs - floorRtt)
                    self.frameRelay.updateNetworkConditions(rttMs: s.rttMs, jitterMs: jitterMs)
                }
            }
        }

        let throttle = statsOverlayThrottle
        frameRelay.setOnPresentedTiming { [weak self] st in
            guard throttle.shouldPublish(nowNs: tailDeskUptimeNs()) else { return }
            let hasHostClock = st.displayNs > 0 && st.encodeDoneNs >= st.displayNs
            let enc = hasHostClock ? Double(st.encodeDoneNs - st.displayNs) / 1e6 : 0
            let txDrain = (st.rxFirstNs > 0 && st.rxLastNs >= st.rxFirstNs) ? Double(st.rxLastNs - st.rxFirstNs) / 1e6 : 0
            let dec = (st.rxLastNs > 0 && st.decodeDoneNs >= st.rxLastNs) ? Double(st.decodeDoneNs - st.rxLastNs) / 1e6 : 0
            let ren = (st.decodeDoneNs > 0 && st.presentedNs >= st.decodeDoneNs) ? Double(st.presentedNs - st.decodeDoneNs) / 1e6 : 0
            let directE2E = (hasHostClock && st.presentedNs >= st.displayNs) ? Double(st.presentedNs - st.displayNs) / 1e6 : 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                let oneWayNet = hasHostClock ? 0.0 : max(0.0, self.stats.rttMs * 0.5)
                let estTotal = directE2E > 0 ? directE2E : (oneWayNet + txDrain + dec + ren)
                self.latestLatency = LatencyBreakdownSample(
                    captureToEncodeMs: min(80, enc),
                    encodeToTxMs: min(40, txDrain > 0 ? txDrain : 0.3),
                    networkMs: min(200, oneWayNet),
                    decodeMs: min(80, dec),
                    renderMs: min(80, ren),
                    totalE2EMs: min(300, estTotal),
                    timestamp: Date().timeIntervalSince1970
                )
            }
        }

        micCapture.onEncodedPacket = { [weak self] pkt in
            self?.bridge.sendAudio(pkt)
        }

        decoder.onDecodedFrame = { [weak self] pb, ptsUs, decMs, timing in
            self?.frameRelay.render(pb, ptsUs: ptsUs, timing: timing)
            let isFirstFrame = self?.firstFrameDecodedState.markIfUnset() ?? false
            if isFirstFrame {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.hasDecodedFirstFrame = true
                    self.remoteCaptureErrorCode = nil
                    self.remoteCaptureErrorMessage = nil
                }
            }
            guard let sample = self?.decodeMeter.record(decMs) else { return }
            Task { @MainActor in
                guard let self else { return }
                self.decodeMs = sample.ms
                self.renderFps = sample.fps
                let now = ProcessInfo.processInfo.systemUptime
                if now - self.lastThumbnailCaptureAt >= 12.0 {
                    self.lastThumbnailCaptureAt = now
                    let key = self.id
                    DeviceThumbnailStore.shared.saveSnapshot(pixelBuffer: pb, for: key) { [weak self] in
                        Task { @MainActor in self?.onThumbnailUpdated?() }
                    }
                }
            }
        }

        decoder.onResolution = { [weak self] w, h in
            Task { @MainActor in
                guard let self else { return }
                let uw = UInt32(w)
                let uh = UInt32(h)
                if self.codecStatus.width != uw || self.codecStatus.height != uh {
                    self.codecStatus.width = uw
                    self.codecStatus.height = uh
                }
            }
        }
    }

    func connect(isReconnect: Bool = false, forceTakeover: Bool = false) async -> Result<Void, TailDeskError> {
        if isReconnect {
            guard !userInitiatedDisconnect, !isClosed else {
                return .failure(TailDeskError(message: L10n.t("Session closed", "会话已关闭")))
            }
            if candidateHosts.count > 1 && (!hostUpdatingState.isSet() || reconnectAttempt > 3) {
                // Multi-path failover: cycle between LAN and Tailscale alternate addresses on reconnect!
                candidateHostIndex = (candidateHostIndex + 1) % candidateHosts.count
                activeHostAddress = candidateHosts[candidateHostIndex]
                sessionMessage = L10n.t("Failing over to \(activeHostAddress):\(machine.port)…", "正在切换备用路径 \(activeHostAddress):\(machine.port)…")
            }
        } else {
            userInitiatedDisconnect = false
            peerByeState.reset()
            hostUpdatingState.reset()
            remoteHostUpdating = false
            remoteUpdatingVersion = ""
            isClosed = false
            remoteDisplays = []
            reconnectAttempt = 0
            isReconnecting = false
            disconnectReason = nil
            candidateHostIndex = 0
            activeHostAddress = candidateHosts.first ?? machine.host
            sessionState = "connecting"
            sessionMessage = L10n.t("Connecting to \(activeHostAddress):\(machine.port)…", "正在连接 \(activeHostAddress):\(machine.port)…")
        }
        renderFps = 0
        firstFrameDecodedState.reset()
        hasDecodedFirstFrame = false
        startupKeyframeTask?.cancel()
        startupKeyframeTask = nil
        decodeMeter.reset()

        let port = machine.port
        let pin = machine.pin
        let hostsToTry: [String] = isReconnect
            ? [activeHostAddress]
            : (candidateHosts.isEmpty ? [activeHostAddress] : candidateHosts)

        var lastError = TailDeskError(message: L10n.t("Unable to connect", "无法连接"))
        for (idx, host) in hostsToTry.enumerated() {
            if !isReconnect {
                candidateHostIndex = idx
                activeHostAddress = host
                if idx > 0 {
                    sessionMessage = L10n.t("Trying alternate path \(host):\(port)…", "正在尝试备用路径 \(host):\(port)…")
                }
            }

            let tHttp0 = tailDeskUptimeNs()
            let initQ = qualityConfig
            let initHideCursor = localCursorEnabled
            let res = await Task.detached { [bridge] in
                bridge.connectClient(
                    host: host,
                    port: port,
                    pin: pin,
                    forceTakeover: forceTakeover,
                    initialQuality: initQ,
                    hideRemoteCursor: initHideCursor
                )
            }.value
            if ProcessInfo.processInfo.environment["TAILDESK_STAGE_TIMING"] == "1" {
                let ms = Double(tailDeskUptimeNs() - tHttp0) / 1e6
                FileHandle.standardError.write(Data(String(format: "[startup] client_connect_http=%.1fms\n", ms).utf8))
            }

            guard !userInitiatedDisconnect, !isClosed else {
                if case .success = res {
                    bridge.disconnect()
                }
                return .failure(TailDeskError(message: L10n.t("Connection cancelled", "连接已取消")))
            }

            switch res {
            case .success(let outcome):
                hostEnforcedViewOnly = outcome.viewOnly
                if !outcome.displays.isEmpty && remoteDisplays.isEmpty {
                    remoteDisplays = outcome.displays
                    if activeRemoteDisplayID == 0 || !outcome.displays.contains(where: { $0.id == activeRemoteDisplayID }) {
                        activeRemoteDisplayID = outcome.displays.first(where: { $0.isPrimary })?.id ?? outcome.displays.first?.id ?? 0
                    }
                }
                bridge.setQuality(qualityConfig)
                onLog?(isReconnect
                    ? L10n.t("Reconnecting TailLink session to \(machine.name) via \(host)…", "正在通过 \(host) 重建与 \(machine.name) 的 TailLink 会话…")
                    : L10n.t("Starting TailLink session to \(machine.name) (\(host):\(port))", "已向 \(machine.name) (\(host):\(port)) 发起 TailLink 会话"))
                return .success(())
            case .failure(let err):
                lastError = err
                if err.message == "PAIRING_REQUIRED" || err.message.hasPrefix("SESSION_BUSY:") {
                    return .failure(err)
                }
                if !isReconnect && idx + 1 < hostsToTry.count {
                    onLog?(L10n.t("Primary path \(host) failed; trying alternate path \(hostsToTry[idx + 1])…", "主路径 \(host) 不可达，自动切换备用路径 \(hostsToTry[idx + 1])…"))
                    continue
                }
                if isReconnect && !userInitiatedDisconnect && !isClosed {
                    onLog?(L10n.t("Reconnect failed for \(machine.name) (\(host)): \(err)", "重连 \(machine.name) (\(host)) 失败: \(err)"))
                    scheduleReconnect()
                }
                return .failure(err)
            }
        }
        return .failure(lastError)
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
        browseTimeoutTask?.cancel()
        browseTimeoutTask = nil
        remoteBrowseLoading = false
        stopKeepalive()
        if let pb = frameRelay.latestPixelBuffer() {
            let key = id
            DeviceThumbnailStore.shared.saveSnapshot(pixelBuffer: pb, for: key) { [weak self] in
                Task { @MainActor in self?.onThumbnailUpdated?() }
            }
        }
        if connectedAtEpoch > 0 {
            let now = UInt64(Date().timeIntervalSince1970)
            let dur = now >= connectedAtEpoch ? (now - connectedAtEpoch) : 0
            ConnectionAuditStore.shared.append(ConnectionAuditRecord(
                peerName: machine.name,
                direction: "outgoing",
                pathType: connectionPathLabel,
                startedAt: connectedAtEpoch,
                durationSeconds: dur
            ))
            connectedAtEpoch = 0
        }
        clipboardSync.stop()
        audioPlayer.stop()
        micCapture.stop()
        micPassthroughEnabled = false
        gamepadBridge.stop()
        gamepadEnabled = false
        if isRecording {
            stopRecording()
        }
        if inputControlEnabled && !hostEnforcedViewOnly && !peerByeState.isSet() {
            bridge.sendInput(.releaseAll)
        }
        if !peerByeState.isSet() {
            bridge.sendControlJSON("{\"type\":\"bye\"}")
        }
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
        let updating = hostUpdatingState.isSet()
        let delay: Double
        if updating {
            let schedule: [Double] = [1.5, 2.0, 2.0, 2.0, 3.0, 3.0, 4.0, 5.0]
            delay = schedule[min(reconnectAttempt - 1, schedule.count - 1)]
            let verSuffix = remoteUpdatingVersion.isEmpty ? "" : " v\(remoteUpdatingVersion)"
            sessionMessage = String(
                format: L10n.t(
                    "Remote Mac is updating%@. Waiting to reconnect in %.0fs (attempt %d)…",
                    "远端正在更新%@并重启，%.0f 秒后自动重连（第 %d 次）…"
                ),
                verSuffix, delay.rounded(), reconnectAttempt
            )
        } else {
            delay = min(15.0, pow(2.0, Double(min(reconnectAttempt - 1, 4))))
            sessionMessage = String(format: L10n.t("Connection lost. Reconnecting in %.0fs (attempt %d)…", "网络中断，%.0fs 后自动重连（第 %d 次）…"), delay, reconnectAttempt)
        }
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

    /// Ensures the first screen on connect never stalls black if the initial IDR was
    /// dropped during NAT latching, MTU probing, or host encoder reconfiguration.
    private func armStartupKeyframeWatchdog() {
        startupKeyframeTask?.cancel()
        if !hasDecodedFirstFrame {
            firstFrameDecodedState.reset()
        }
        startupKeyframeTask = Task { @MainActor [weak self] in
            for delayMs in [450, 750, 1000] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard let self, !Task.isCancelled, self.isConnected, !self.isClosed else { return }
                if self.firstFrameDecodedState.isSet() { return }
                self.bridge.requestKeyframe()
            }
        }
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
        frameRelay.setWiFiPacing(cfg.wifiPacing)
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
        updated.preferredVirtualPreset = matchClientResolution ? activeVirtualPreset : nil
        updated.autoUnlockOnConnect = autoUnlockOnConnect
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
            cfg.maxBitrateMbps = 60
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

    func toggle444Color() {
        var cfg = qualityConfig
        cfg.prefer444.toggle()
        applyQualityConfig(cfg)
        showToast(cfg.prefer444
                  ? L10n.t("4:4:4 chroma enabled (higher text sharpness, ~2ms extra latency)", "已开启 YUV 4:4:4（文字更锐利，约增加 2ms 延迟）")
                  : L10n.t("Switched to 4:2:0 chroma", "已切换为 YUV 4:2:0"))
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

    var connectionPathLabel: String {
        if activeHostAddress.hasPrefix("100.") || activeHostAddress.contains(".ts.net") {
            return "Tailscale"
        }
        if activeHostAddress.contains(":") {
            return "LAN IPv6"
        }
        return "LAN"
    }

    func applyQualityPreset(_ preset: QualityPreset) {
        let cfg = preset.defaultConfig()
        applyQualityConfig(cfg)
        showToast(L10n.t("Preset: \(preset.title)", "画质预设：\(preset.title)"))
    }

    func toggleRemoteInputLock() {
        guard !hostEnforcedViewOnly else {
            showToast(L10n.t("Blocked in View-Only mode", "被控端当前为只读模式"))
            return
        }
        let next = !remoteInputLocked
        remoteInputLocked = next
        if let json = encodeControlJSON(["type": "host_input_lock", "enabled": next]) {
            bridge.sendControlJSON(json)
        }
        showToast(next
            ? L10n.t("Host physical keyboard & mouse locked (double-Esc unlocks)", "已锁定被控端物理键鼠（对方双击 Esc 可紧急解锁）")
            : L10n.t("Host physical keyboard & mouse unlocked", "已解锁被控端物理键鼠"))
    }

    func toggleLaserAnnotate() {
        guard !hostEnforcedViewOnly else {
            showToast(L10n.t("Blocked in View-Only mode", "被控端当前为只读模式"))
            return
        }
        laserAnnotateMode.toggle()
        if !laserAnnotateMode {
            sendLaserAnnotate(action: "clear", x: 0, y: 0)
        }
        showToast(laserAnnotateMode
            ? L10n.t("Laser pointer & annotation ON (drag to draw)", "激光笔与屏幕批注已开启（按住拖拽画线）")
            : L10n.t("Laser pointer OFF", "已关闭激光笔批注"))
    }

    func sendLaserAnnotate(action: String, x: Double, y: Double) {
        guard isConnected, !hostEnforcedViewOnly else { return }
        if let json = encodeControlJSON(["type": "annotate", "action": action, "x": x, "y": y]) {
            bridge.sendControlJSON(json)
        }
    }

    func toggleGamepadPassthrough() {
        guard !hostEnforcedViewOnly else {
            showToast(L10n.t("Blocked in View-Only mode", "被控端当前为只读模式"))
            return
        }
        gamepadEnabled.toggle()
        gamepadBridge.profile = gamepadProfile
        gamepadBridge.sensitivity = mouseSensitivity
        gamepadBridge.enabled = gamepadEnabled
        let count = gamepadBridge.connectedControllerNames.count
        if gamepadEnabled {
            showToast(count > 0
                ? L10n.t("Gamepad active: \(gamepadBridge.connectedControllerNames[0])", "手柄透传已开启：\(gamepadBridge.connectedControllerNames[0])")
                : L10n.t("Gamepad listening — connect Xbox / PS / Switch controller", "手柄透传已就绪，请连接蓝牙/有线手柄"))
        } else {
            showToast(L10n.t("Gamepad passthrough off", "已关闭手柄透传"))
        }
    }

    func setGamepadProfile(_ p: GamepadMappingProfile) {
        gamepadProfile = p
        gamepadBridge.profile = p
        showToast(p.title)
    }

    func setViewerIdle(_ idle: Bool) {
        guard isConnected else { return }
        if let json = encodeControlJSON(["type": "viewer_idle", "idle": idle]) {
            bridge.sendControlJSON(json)
        }
    }

    func applyVirtualDisplayPreset(_ preset: VirtualDisplayPreset, window: NSWindow? = nil) {
        guard !hostEnforcedViewOnly else {
            showToast(L10n.t("Blocked in View-Only mode", "被控端当前为只读模式"))
            return
        }
        activeVirtualPreset = preset
        matchClientResolution = true
        let targetHiDPI: Bool
        if let dims = preset.dimensions {
            targetHiDPI = dims.hiDPI
        } else {
            let screen = window?.screen ?? NSScreen.main ?? NSScreen.screens.first
            targetHiDPI = (screen?.backingScaleFactor ?? 2.0) >= 1.5
        }
        if qualityConfig.hidpi != targetHiDPI || qualityConfig.scale < 0.99 {
            var cfg = qualityConfig
            cfg.hidpi = targetHiDPI
            cfg.scale = 1.0
            applyQualityConfig(cfg)
        } else {
            persistPerDevicePreferences()
        }
        sendVirtualDisplayPresetToHost(preset, window: window)
        if preset == .matchLocal {
            showToast(L10n.t("Matched virtual display to local screen", "虚拟屏已自适应匹配本机屏幕"))
        } else {
            showToast(L10n.t("Virtual display: \(preset.title)", "已切换虚拟屏：\(preset.title)"))
        }
    }

    private func sendVirtualDisplayPresetToHost(_ preset: VirtualDisplayPreset, window: NSWindow? = nil) {
        guard isConnected else { return }
        if let dims = preset.dimensions {
            if let json = encodeControlJSON([
                "type": "match_resolution",
                "enabled": true,
                "width": dims.width,
                "height": dims.height,
                "hidpi": dims.hiDPI,
                "refresh_rate": Double(qualityConfig.targetFps),
            ]) {
                bridge.sendControlJSON(json)
            }
        } else {
            syncClientResolutionToHost(window: window)
        }
    }

    func sendCustomMacro(_ macro: CustomShortcutMacro) {
        let flags = NSEvent.ModifierFlags(rawValue: macro.modifiersRaw)
        sendShortcut(keyCode: macro.keyCode, flags: flags, label: "\(macro.title) (\(macro.displayCombo))")
    }

    func sendChatMessage(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isConnected else { return }
        let sender = HostEnvironment.localInfo().hostname
        chatMessages.append(ChatMessageItem(sender: sender, text: trimmed, isLocal: true, timestamp: Date()))
        if let json = encodeControlJSON(["type": "chat_msg", "sender": sender, "text": trimmed]) {
            bridge.sendControlJSON(json)
        }
    }

    func toggleAudio() {
        audioEnabled.toggle()
        audioPlayer.setMuted(!audioEnabled)
        persistPerDevicePreferences()
        showToast(audioEnabled ? L10n.t("Remote stereo audio enabled", "已开启远端立体声") : L10n.t("Remote audio muted", "已静音远端声音"))
    }

    func applyGlobalPreferenceUpdate(audioEnabled: Bool? = nil, clipboardSyncEnabled: Bool? = nil, localCursorEnabled: Bool? = nil) {
        if let a = audioEnabled, self.audioEnabled != a {
            self.audioEnabled = a
            audioPlayer.setMuted(!a)
        }
        if let c = clipboardSyncEnabled, self.clipboardSyncEnabled != c {
            self.clipboardSyncEnabled = c
            clipboardSync.enabled = c
            if c && isConnected {
                clipboardSync.start()
            } else {
                clipboardSync.stop()
            }
        }
        if let cur = localCursorEnabled, self.localCursorEnabled != cur {
            self.localCursorEnabled = cur
            if isConnected {
                sendCursorModeToHost()
            }
        }
    }

    func toggleMicPassthrough() {
        if micPassthroughEnabled {
            micCapture.stop()
            micPassthroughEnabled = false
            showToast(L10n.t("Microphone passthrough off", "已关闭麦克风透传"))
            return
        }
        guard !hostEnforcedViewOnly else {
            showToast(L10n.t("Blocked in View-Only mode", "被控端当前为只读模式"))
            return
        }
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        switch auth {
        case .authorized:
            if micCapture.start() {
                micPassthroughEnabled = true
                showToast(L10n.t("Microphone passthrough live", "已开启双向麦克风透传"))
            } else {
                showToast(L10n.t("Unable to access microphone", "无法访问本机麦克风，请检查权限"))
            }
        case .notDetermined:
            Task { @MainActor [weak self] in
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                guard let self, !self.isClosed, self.isConnected, !self.hostEnforcedViewOnly else { return }
                if granted && self.micCapture.start() {
                    self.micPassthroughEnabled = true
                    self.showToast(L10n.t("Microphone passthrough live", "已开启双向麦克风透传"))
                } else {
                    self.showToast(L10n.t("Microphone permission denied", "未授予麦克风权限，请在系统设置中开启"))
                }
            }
        case .denied, .restricted:
            showToast(L10n.t("Microphone permission denied in System Settings", "麦克风权限被拒绝，请在系统设置 > 隐私与安全性中开启"))
        @unknown default:
            showToast(L10n.t("Unable to access microphone", "无法访问本机麦克风"))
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
        guard !hostEnforcedViewOnly else {
            showToast(L10n.t("Blocked in View-Only mode", "被控端当前为只读模式"))
            return
        }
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
                if let (url, pngData) = saved {
                    let pboard = NSPasteboard.general
                    pboard.clearContents()
                    pboard.setData(pngData, forType: .png)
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
            recorder.onFailure = { [weak self] msg in
                Task { @MainActor in
                    guard let self, self.isRecording else { return }
                    self.isRecording = false
                    self.frameRelay.setOnFrameTap(nil)
                    self.showToast(L10n.t("Recording stopped: \(msg)", "录制已停止：\(msg)"))
                }
            }
            if let url = recorder.start(machineName: machine.name, width: w, height: h) {
                isRecording = true
                frameRelay.setOnFrameTap { [recorder] pb in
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
        frameRelay.setOnFrameTap(nil)
        recorder.stop { [weak self] url in
            Task { @MainActor in
                if let url {
                    self?.showToast(L10n.t("Saved recording: \(url.lastPathComponent)", "录屏已保存至影片/TailDesk：\(url.lastPathComponent)"))
                }
            }
        }
    }

    var unlockCredentialKey: String {
        UnlockCredentialStore.accountKey(for: machine)
    }

    func unlockWithSavedCredential() {
        guard let cred = UnlockCredentialStore.loadCredential(forKey: unlockCredentialKey) else {
            hasSavedUnlockPassword = false
            remoteUnlockError = L10n.t("No saved password found in Keychain for this Mac", "钥匙串中未找到该设备的系统密码")
            return
        }
        sendUnlockScreen(username: cred.username, password: cred.password, isAuto: false)
    }

    func unlockWithManualPassword(username: String, password: String, saveToKeychain: Bool, enableAutoUnlock: Bool) {
        guard !password.isEmpty else {
            remoteUnlockError = L10n.t("Please enter the Mac login password", "请输入 Mac 登录密码")
            return
        }
        if saveToKeychain {
            let saved = UnlockCredentialStore.saveCredential(username: username, password: password, forKey: unlockCredentialKey)
            hasSavedUnlockPassword = saved
            if enableAutoUnlock && saved {
                autoUnlockOnConnect = true
                persistPerDevicePreferences()
            }
        }
        sendUnlockScreen(username: username, password: password, isAuto: false)
    }

    func dismissRemoteLockPrompt() {
        remoteLockPromptDismissed = true
    }

    private func sendUnlockScreen(username: String, password: String, isAuto: Bool) {
        guard isConnected, !hostEnforcedViewOnly, !isClosed else { return }
        guard !isUnlockingRemote else { return }
        isUnlockingRemote = true
        remoteUnlockError = nil
        if let json = encodeControlJSON([
            "type": "unlock_screen",
            "username": username,
            "password": password,
        ]) {
            bridge.sendControlJSON(json)
            if isAuto {
                showToast(L10n.t("Auto-unlocking remote Mac…", "正在自动解锁远端 Mac…"))
            }
        } else {
            isUnlockingRemote = false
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
        guard !hostEnforcedViewOnly else {
            showToast(L10n.t("Blocked in View-Only mode", "被控端当前为只读模式"))
            return
        }
        if let json = encodeControlJSON(["type": "volume_adjust", "delta": Double(delta)]) {
            bridge.sendControlJSON(json)
        }
    }

    // MARK: - Remote File Browser Client

    func browseRemoteDirectory(_ path: String) {
        guard isConnected else {
            remoteBrowseLoading = false
            remoteBrowseError = L10n.t("Session is disconnected", "当前会话未连接")
            return
        }
        guard !hostEnforcedViewOnly else {
            remoteBrowseLoading = false
            remoteBrowseError = L10n.t("Blocked in View-Only mode", "被控端当前为只读模式，禁止浏览远程文件")
            return
        }
        remoteBrowseLoading = true
        remoteBrowseError = nil
        browseTimeoutTask?.cancel()
        browseTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, !Task.isCancelled, self.remoteBrowseLoading else { return }
            self.remoteBrowseLoading = false
            self.remoteBrowseError = L10n.t("Timed out loading remote directory", "读取远程目录超时")
        }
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
        guard isConnected, !hostEnforcedViewOnly else {
            remoteBrowseError = L10n.t("Blocked in View-Only mode", "被控端当前为只读模式")
            return
        }
        if let json = encodeControlJSON(["type": "fs_pull", "path": path]) {
            bridge.sendControlJSON(json)
            showToast(L10n.t("Requesting \(name) from remote Mac…", "正在从远端拉取「\(name)」…"))
        }
    }

    func createRemoteFolder(at path: String) {
        guard isConnected, !hostEnforcedViewOnly else {
            remoteBrowseError = L10n.t("Blocked in View-Only mode", "被控端当前为只读模式")
            return
        }
        if let json = encodeControlJSON(["type": "fs_mkdir", "path": path]) {
            bridge.sendControlJSON(json)
        }
    }

    func deleteRemoteFile(path: String) {
        guard isConnected, !hostEnforcedViewOnly else {
            remoteBrowseError = L10n.t("Blocked in View-Only mode", "被控端当前为只读模式")
            return
        }
        if let json = encodeControlJSON(["type": "fs_delete", "path": path]) {
            bridge.sendControlJSON(json)
        }
    }

    func retryFile(path: String, peer: String) -> Bool {
        isConnected && !hostEnforcedViewOnly && bridge.sendFile(path: path, retryPeer: peer)
    }

    func toggleRelativeMouseMode() {
        guard !hostEnforcedViewOnly else {
            showToast(L10n.t("Blocked in View-Only mode", "被控端当前为只读模式"))
            return
        }
        relativeMouseMode.toggle()
        if relativeMouseMode {
            showToast(L10n.t("Relative mouse locked (⌃⌥Esc to release)", "已开启相对鼠标锁定（⌃⌥Esc 释放光标）"))
        } else {
            showToast(L10n.t("Relative mouse released", "已退出相对鼠标模式"))
        }
    }

    func reconnectNow() {
        guard !isClosed, !userInitiatedDisconnect else { return }
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, !self.isClosed, !self.userInitiatedDisconnect else { return }
            _ = await self.connect(isReconnect: true)
        }
    }

    func toggleRemotePrivacyScreen() {
        guard !hostEnforcedViewOnly else {
            showToast(L10n.t("Blocked in View-Only mode", "被控端当前为只读模式"))
            return
        }
        let next = !remotePrivacyActive
        remotePrivacyActive = next
        if let json = encodeControlJSON(["type": "privacy_screen", "enabled": next]) {
            bridge.sendControlJSON(json)
        }
        showToast(next ? L10n.t("Remote privacy screen enabled", "已开启远端防窥黑屏") : L10n.t("Remote privacy screen disabled", "已关闭远端防窥黑屏"))
    }

    func sendShortcut(keyCode: UInt16, flags: NSEvent.ModifierFlags, label: String? = nil) {
        guard inputControlEnabled, !hostEnforcedViewOnly, !isClosed else { return }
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
        guard isConnected, !hostEnforcedViewOnly else {
            showToast(L10n.t("File transfer requires an active control session", "请在可控制的会话中发送文件"))
            return
        }
        let count = urls.filter { bridge.sendFile(path: $0.path) }.count
        if count > 0 {
            showToast(L10n.t("Sending \(count) item(s)…", "正在发送 \(count) 个项目…"))
        }
    }

    func cancelFileTransfer(_ transferID: UInt64, receiving: Bool) {
        bridge.cancelFile(transferID: transferID, receiving: receiving)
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
            if let bd = obj["bit_depth"] as? NSNumber { codecStatus.bitDepth = bd.uint32Value }
            decoder.setExpectedFormat(
                is10Bit: codecStatus.bitDepth >= 10,
                is444: codecStatus.chroma == "4:4:4"
            )
            if let w = obj["width"] as? NSNumber { codecStatus.width = w.uint32Value }
            if let h = obj["height"] as? NSNumber { codecStatus.height = h.uint32Value }
        case "host_capture_error":
            let code = (obj["code"] as? String) ?? "capture_failed"
            let msg = (obj["message"] as? String) ?? ""
            if code == "resolved" {
                remoteCaptureErrorCode = nil
                remoteCaptureErrorMessage = nil
            } else {
                remoteCaptureErrorCode = code
                remoteCaptureErrorMessage = msg
            }
        case "cursor_shape":
            if let raw = obj["shape"] as? String,
               let shape = RemoteCursorShape(rawValue: raw) {
                remoteCursorShape = shape
            }
        case "lock_state":
            let locked = (obj["locked"] as? Bool) ?? false
            let loginWin = (obj["login_window"] as? Bool) ?? false
            let allowed = (obj["unlock_allowed"] as? Bool) ?? false
            let sysSvc = (obj["system_service"] as? Bool) ?? false
            let wasLocked = remoteScreenLocked
            remoteScreenLocked = locked
            remoteIsLoginWindow = loginWin
            remoteUnlockAllowed = allowed
            remoteSystemServiceInstalled = sysSvc
            if !locked {
                isUnlockingRemote = false
                remoteUnlockError = nil
                remoteLockPromptDismissed = false
                if wasLocked {
                    bridge.requestKeyframe()
                }
            } else {
                if !wasLocked {
                    remoteLockPromptDismissed = false
                }
                hasSavedUnlockPassword = UnlockCredentialStore.hasCredential(forKey: unlockCredentialKey)
                if allowed && autoUnlockOnConnect && !autoUnlockAttemptedThisConnection && !hostEnforcedViewOnly,
                   let cred = UnlockCredentialStore.loadCredential(forKey: unlockCredentialKey) {
                    autoUnlockAttemptedThisConnection = true
                    sendUnlockScreen(username: cred.username, password: cred.password, isAuto: true)
                }
            }
        case "unlock_result":
            isUnlockingRemote = false
            let ok = (obj["ok"] as? Bool) ?? false
            if ok {
                remoteScreenLocked = false
                remoteUnlockError = nil
                remoteLockPromptDismissed = false
                bridge.requestKeyframe()
                if obj["already_unlocked"] as? Bool != true {
                    showToast(L10n.t("Remote Mac unlocked", "已解锁远端 Mac"))
                }
            } else {
                let msg = (obj["reason"] as? String) ?? L10n.t("Unlock failed", "自动解锁失败")
                remoteUnlockError = msg
                showToast(msg)
            }
        case "virtual_display_state":
            if let active = obj["active"] as? Bool {
                matchClientResolution = active
                persistPerDevicePreferences()
                if obj["headless_only"] as? Bool == true {
                    showToast(L10n.t("Host has no physical monitor; keeping virtual display active", "被控端未接物理显示器，已保持虚拟屏开启"))
                }
            }
        case "privacy_state":
            if let en = obj["enabled"] as? Bool {
                remotePrivacyActive = en
                if obj["denied"] as? Bool == true { showToast(L10n.t("Host needs Accessibility permission", "被控端需要辅助功能权限")) }
            }
        case "host_input_lock_state":
            if let locked = obj["enabled"] as? Bool {
                remoteInputLocked = locked
                if obj["denied"] as? Bool == true {
                    showToast(L10n.t("Host needs Accessibility permission", "被控端需要辅助功能权限"))
                    return
                }
                showToast(locked
                    ? L10n.t("Host physical input locked", "被控端物理键鼠已锁定")
                    : L10n.t("Host physical input unlocked", "被控端物理键鼠已解锁"))
            }
        case "chat_msg":
            if let text = obj["text"] as? String, !text.isEmpty {
                let sender = (obj["sender"] as? String) ?? machine.name
                chatMessages.append(ChatMessageItem(sender: sender, text: text, isLocal: false, timestamp: Date()))
                if !showCollabDrawer {
                    unreadChatCount += 1
                    showToast("💬 \(sender): \(text)")
                }
            }
        case "host_policy":
            if let vo = obj["view_only"] as? Bool {
                hostEnforcedViewOnly = vo
                if vo {
                    if micPassthroughEnabled {
                        micCapture.stop()
                        micPassthroughEnabled = false
                    }
                    if gamepadEnabled {
                        gamepadBridge.stop()
                        gamepadEnabled = false
                    }
                    relativeMouseMode = false
                    laserAnnotateMode = false
                }
                showToast(vo
                    ? L10n.t("Host switched session to View-Only", "被控端已切换为仅限观看（只读）模式")
                    : L10n.t("Host enabled input control", "被控端已允许键鼠控制"))
            }
        case "volume_state":
            if let vol = (obj["volume"] as? NSNumber)?.doubleValue {
                showToast(L10n.t("Remote volume: \(Int((vol * 100).rounded()))%", "远端音量：\(Int((vol * 100).rounded()))%"))
            }
        case "fs_list_resp":
            browseTimeoutTask?.cancel()
            browseTimeoutTask = nil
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
                remoteBrowseError = err
                showToast(err)
            } else {
                browseRemoteDirectory(remoteBrowsePath.isEmpty ? "~" : remoteBrowsePath)
            }
        case "clipboard_text", "clipboard_begin", "clipboard_chunk", "clipboard_end":
            clipboardSync.handleControlMessage(type: type, obj: obj)
        case "host_updating":
            let ver = (obj["version"] as? String) ?? ""
            hostUpdatingState.mark()
            remoteHostUpdating = true
            remoteUpdatingVersion = ver
            remoteCaptureErrorCode = nil
            remoteCaptureErrorMessage = nil
            sessionMessage = ver.isEmpty
                ? L10n.t("Remote Mac is updating and restarting. Reconnecting automatically…", "远端 Mac 正在更新并重启，即将自动重连…")
                : L10n.t("Remote Mac is updating to v\(ver). Reconnecting automatically…", "远端 Mac 正在更新至 v\(ver) 并重启，即将自动重连…")
            showToast(sessionMessage)
        case "bye":
            guard !hostUpdatingState.isSet() else { break }
            peerByeState.mark()
            onDisconnectedByPeer?(machine.name)
            disconnect()
        case "file_resume_ready":
            if let tid = (obj["transfer_id"] as? NSNumber)?.uint64Value,
               let offset = (obj["offset"] as? NSNumber)?.uint64Value,
               offset > 0 {
                onFileResumeReady?(id, tid, offset)
            }
        default:
            break
        }
    }

    func notifyClientUpdating() {
        guard isConnected, !isClosed else { return }
        if let json = encodeControlJSON(["type": "client_updating"]) {
            bridge.sendControlJSON(json)
        }
    }

    func requestHostRetryCapture() {
        remoteCaptureErrorCode = nil
        remoteCaptureErrorMessage = nil
        firstFrameDecodedState.reset()
        hasDecodedFirstFrame = false
        sessionMessage = L10n.t("Requesting remote screen capture…", "正在重试请求远端画面…")
        if let json = encodeControlJSON(["type": "retry_capture"]) {
            bridge.sendControlJSON(json)
        }
        bridge.requestKeyframe()
    }

    func copyScreenPermissionResetCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(AppState.screenPermissionResetCommand, forType: .string)
        showToast(L10n.t("Copied Screen Recording reset command", "已复制录屏权限重置命令"))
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
