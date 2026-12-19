import AppKit
import CoreVideo
import Foundation
import Observation

@Observable
@MainActor
final class AppState {
    var selectedSection: SidebarSection = .devices
    var localInfo: LocalHostInfo = HostEnvironment.localInfo()
    var deviceID: String = ""
    var lanHosts: [LANDiscoveredHost] = []
    var discoveredDevices: [DiscoveredHostEntry] = []
    var machines: [MachineRecord] = []
    var tailscalePeers: [TailscalePeer] = []
    var probeResults: [String: ProbeResult] = [:]

    // Host mode
    var isHosting: Bool = false
    var hostPort: UInt16 = 7788 { didSet { savePreferences() } }
    var hostPin: String = "" { didSet { savePreferences() } }
    var autoStartHost: Bool = true { didSet { savePreferences() } }
    var preventSleepWhileHosting: Bool = true {
        didSet {
            savePreferences()
            updatePowerAssertions()
        }
    }
    var autoLockOnDisconnect: Bool = false { didSet { savePreferences() } }
    var language: AppLanguage = .system {
        didSet {
            AppLanguageObserver.shared.apply(language)
            savePreferences()
        }
    }
    var muteHostSpeaker: Bool = false {
        didSet {
            savePreferences()
            if isHostRoleActive && sessionState == "connected" {
                speakerMute.applyMute(muteHostSpeaker)
            }
        }
    }
    var hostPrivacyActive: Bool = false
    var launchAtLogin: Bool = LaunchAtLoginManager.isEnabled
    var hostDisplays: [DisplayInfo] = []
    var hostActiveDisplayID: UInt32 = CGMainDisplayID()
    var hasScreenPermission: Bool = ScreenCaptureEngine.hasScreenCapturePermission()
    var hasAccessibilityPermission: Bool = InputInjector.hasAccessibilityPermission(prompt: false)

    // Client / Multi-session viewer state
    var sessions: [String: RemoteSession] = [:]
    var sessionOpenRequest: SessionOpenRequest?
    var sessionState: String = "idle"
    var sessionMessage: String = L10n.t("Ready", "就绪")
    var isViewingRemote: Bool = false
    var connectingHostKey: String?

    struct SessionOpenRequest: Identifiable, Equatable {
        let id = UUID()
        let sessionID: String
    }
    var isReconnecting: Bool = false
    var reconnectAttempt: Int = 0
    var activeRemoteName: String = ""
    var activeRemoteHost: String = ""
    var remoteDisplays: [DisplayInfo] = []
    var activeRemoteDisplayID: UInt32 = 0
    var inputControlEnabled: Bool = true
    var localCursorEnabled: Bool = true { didSet { savePreferences() } }
    var remoteCursorShape: RemoteCursorShape = .arrow
    var captureShortcuts: Bool = false
    var clipboardSyncEnabled: Bool = true { didSet { savePreferences() } }
    var audioEnabled: Bool = true {
        didSet {
            savePreferences()
            audioPlayer.setMuted(!audioEnabled)
        }
    }
    var remotePrivacyActive: Bool = false
    var videoScaleMode: VideoScaleMode = .fit
    var showHUD: Bool = true
    var transientToast: String?

    // Machine editing & Pairing A
    var editingMachine: MachineRecord?
    var editingDeviceID: String = ""
    var pairingMachine: MachineRecord?
    var incomingPairingRequest: PendingPairingRequest?
    var activePairingCode: ActivePairingCode?
    var trustedPeers: [TrustedPeerRecord] = []

    // Quality & encoding
    var qualityConfig: QualityConfig = QualityPreset.auto.defaultConfig()
    var codecStatus: CodecStatus = CodecStatus()
    var lastBitrateUpdate: BitrateUpdate?
    var stats: SessionStats = SessionStats()
    var renderFps: Double = 0
    var encodeMs: Double = 0
    var decodeMs: Double = 0

    // Files
    var transfers: [FileTransferItem] = []
    var downloadDir: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/Downloads/TailDesk"
    }()

    // Logs / toast
    var logs: [String] = []
    var errorBanner: String?

    let frameRelay = FrameRelay()

    private let bridge: TailDeskTransport
    private let identity: DeviceIdentityManager
    private let capture = ScreenCaptureEngine()
    private let encoder = HEVCEncoder()
    private let decoder = HEVCDecoder()
    private let injector = InputInjector()
    private let cursorMonitor = CursorMonitor()
    private let clipboardSync = ClipboardSync()
    private let powerAssertions = PowerAssertionManager()
    private let lanDiscovery = LANDiscovery()
    private let audioPlayer = AudioPlayerEngine()
    private let speakerMute = SystemAudioMuteController()
    private let privacyShield = PrivacyShield()
    private let inputDecoder = JSONDecoder()
    private var pendingSourcePaths: [String: String] = [:]
    private var tempZipPaths: Set<String> = []
    private var captureTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var discoveryLoopTask: Task<Void, Never>?
    private let encodeMeter = VideoMeter()
    private let decodeMeter = VideoMeter()
    private var isHostRoleActive = false
    private var hostHideCursor = true
    private var activeMachine: MachineRecord?
    private var userInitiatedDisconnect = false
    private var isRestoringPreferences = false
    private var desiredRemoteDisplayID: UInt32 = 0
    private var dynamicScale: Double = 1.0
    private var lastDynamicScaleNs: UInt64 = 0
    private var dynamicScaleTask: Task<Void, Never>?
    private let devHostPort: UInt16?
    private let devHostIgnoreInput: Bool
    private let benchScene: BenchSceneKind?
    private let benchSceneWindow = BenchSceneWindowController()
    private var benchWindowID: CGWindowID?
    private let benchConnectTarget: (host: String, port: UInt16)?
    private let benchDurationSec: Double
    private let benchOutPath: String?

    init() {
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "--dev-host"), idx + 1 < args.count, let p = UInt16(args[idx + 1]) {
            self.devHostPort = p
            self.devHostIgnoreInput = !args.contains("--allow-input")
            let ephemID = DeviceIdentityManager(ephemeral: true)
            self.identity = ephemID
            self.bridge = TailDeskTransport(identity: ephemID, trustStore: TrustedPeerStore(storageKey: nil))
        } else {
            self.devHostPort = nil
            self.devHostIgnoreInput = false
            self.identity = DeviceIdentityManager.shared
            self.bridge = TailDeskTransport(identity: .shared, trustStore: .shared)
        }
        if let idx = args.firstIndex(of: "--scene"), idx + 1 < args.count {
            self.benchScene = BenchSceneKind(rawValue: args[idx + 1].lowercased())
        } else {
            self.benchScene = nil
        }
        if let idx = args.firstIndex(of: "--bench-connect"), idx + 1 < args.count {
            let parts = args[idx + 1].split(separator: ":")
            if parts.count == 2, let p = UInt16(parts[1]) {
                self.benchConnectTarget = (String(parts[0]), p)
            } else if let p = UInt16(args[idx + 1]) {
                self.benchConnectTarget = ("127.0.0.1", p)
            } else {
                self.benchConnectTarget = nil
            }
        } else {
            self.benchConnectTarget = nil
        }
        if let idx = args.firstIndex(of: "--bench-duration"), idx + 1 < args.count, let d = Double(args[idx + 1]) {
            self.benchDurationSec = max(3.0, d)
        } else {
            self.benchDurationSec = 15.0
        }
        if let idx = args.firstIndex(of: "--bench-out"), idx + 1 < args.count {
            self.benchOutPath = args[idx + 1]
        } else {
            self.benchOutPath = nil
        }

        let caps = encoder.probedCapabilities
        codecStatus.supports444 = caps.supports444
        codecStatus.supports10Bit = caps.supports10Bit
        codecStatus.hardwareAccelerated = caps.supportsHEVC
        MetalSharedResources.prewarm()
        HEVCDecoder.prewarmDriver()

        let prefs = PreferencesStore.load()
        isRestoringPreferences = true
        if let devPort = devHostPort {
            deviceID = identity.deviceID
            hostPort = devPort
            hostPin = ""
            autoStartHost = true
            bridge.setAllowLoopbackAutoPair(true)
        } else {
            deviceID = identity.deviceID
            hostPort = prefs.hostPort
            hostPin = ""
            autoStartHost = prefs.autoStartHost
        }
        trustedPeers = TrustedPeerStore.shared.allPeers()
        preventSleepWhileHosting = prefs.preventSleepWhileHosting
        localCursorEnabled = prefs.localCursorEnabled
        clipboardSyncEnabled = prefs.clipboardSyncEnabled
        audioEnabled = prefs.audioEnabled
        muteHostSpeaker = prefs.muteHostSpeaker
        autoLockOnDisconnect = prefs.autoLockOnDisconnect
        language = prefs.language
        AppLanguageObserver.shared.apply(prefs.language)
        qualityConfig = prefs.qualityConfig
        if benchScene != nil || benchConnectTarget != nil,
           let value = ProcessInfo.processInfo.environment["TAILDESK_BENCH_FPS"],
           let fps = UInt32(value), (30...120).contains(fps) {
            qualityConfig.targetFps = fps
        }
        clipboardSync.enabled = clipboardSyncEnabled
        audioPlayer.setMuted(!audioEnabled)
        isRestoringPreferences = false

        machines = HostEnvironment.loadMachines()
        bridge.setDeviceID(deviceID)
        bridge.setDownloadDir(path: downloadDir)
        bridge.setQuality(qualityConfig)
        wireCallbacks()

        if devHostPort == nil {
            lanDiscovery.onHostsChanged = { [weak self] hosts in
                guard let self else { return }
                self.lanHosts = hosts
                self.rebuildDiscoveredList()
                Task { await self.probeAllMachines() }
            }
            lanDiscovery.startBrowsing(ownDeviceID: deviceID)
        }

        Task {
            if let scene = self.benchScene {
                self.benchWindowID = self.benchSceneWindow.open(scene: scene)
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            await refreshLocalDisplays()
            if self.benchConnectTarget == nil && self.autoStartHost && !self.isHosting {
                self.startHosting()
            }
            if let target = self.benchConnectTarget {
                self.runAutomatedBenchClient(host: target.host, port: target.port)
            } else if self.devHostPort == nil {
                await refreshTailscaleAndProbes()
                self.startAutoDiscoveryLoop()
            }
        }
    }

    private func savePreferences() {
        guard !isRestoringPreferences, devHostPort == nil, benchConnectTarget == nil else { return }
        PreferencesStore.save(AppPreferences(
            deviceID: deviceID,
            trustedDevices: [],
            hostPort: hostPort,
            hostPin: hostPin,
            autoStartHost: autoStartHost,
            preventSleepWhileHosting: preventSleepWhileHosting,
            localCursorEnabled: localCursorEnabled,
            clipboardSyncEnabled: clipboardSyncEnabled,
            wifiPacing: qualityConfig.wifiPacing,
            audioEnabled: audioEnabled,
            muteHostSpeaker: muteHostSpeaker,
            autoLockOnDisconnect: autoLockOnDisconnect,
            language: language,
            qualityConfig: qualityConfig
        ))
    }

    private func updatePowerAssertions() {
        let preventSys = preventSleepWhileHosting && isHosting
        let preventDisp = preventSleepWhileHosting && isHosting && sessionState == "connected"
        powerAssertions.update(preventSystem: preventSys, preventDisplay: preventDisp)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        switch LaunchAtLoginManager.setEnabled(enabled) {
        case .success:
            launchAtLogin = enabled
            appendLog(enabled ? L10n.t("Launch at login enabled", "已开启开机自启") : L10n.t("Launch at login disabled", "已关闭开机自启"))
        case .failure(let err):
            launchAtLogin = LaunchAtLoginManager.isEnabled
            errorBanner = L10n.t("Failed to set launch at login: \(err.localizedDescription)", "设置开机自启失败: \(err.localizedDescription)")
        }
    }

    private func wireCallbacks() {
        cursorMonitor.onShapeChange = { [weak self] shape in
            guard let self, self.isHostRoleActive, self.sessionState == "connected" else { return }
            if let json = self.encodeControlJSON(["type": "cursor_shape", "shape": shape.rawValue]) {
                self.bridge.sendControlJSON(json)
            }
        }

        clipboardSync.onSendControlJSON = { [weak self] json in
            self?.bridge.sendControlJSON(json)
        }

        clipboardSync.onSyncNotice = { [weak self] msg in
            self?.appendLog(msg)
            self?.showToast(msg)
        }

        privacyShield.onDismissedLocally = { [weak self] in
            guard let self else { return }
            self.hostPrivacyActive = false
            self.appendLog(L10n.t("Privacy screen dismissed locally", "已在本地退出防窥黑屏模式"))
            if let json = self.encodeControlJSON(["type": "privacy_state", "enabled": false]) {
                self.bridge.sendControlJSON(json)
            }
        }

        bridge.onAudioFrame = { [weak self] pcm in
            guard let self, self.isViewingRemote, self.audioEnabled else { return }
            self.audioPlayer.playPCM16(pcm)
        }

        bridge.onState = { [weak self] state, msg in
            Task { @MainActor in
                guard let self else { return }
                let wasConnected = (self.sessionState == "connected")
                self.sessionState = state
                self.sessionMessage = msg
                self.appendLog("[\(state)] \(msg)")
                if state == "connected" {
                    if self.isHostRoleActive {
                        self.startHostCaptureIfNeeded()
                    }
                    self.reconnectTask?.cancel()
                    self.isReconnecting = false
                    self.reconnectAttempt = 0
                    self.updatePowerAssertions()
                    if self.clipboardSyncEnabled {
                        self.clipboardSync.start()
                    }
                    if self.isHostRoleActive {
                        if self.hostHideCursor {
                            self.cursorMonitor.start()
                        }
                        if self.muteHostSpeaker {
                            self.speakerMute.applyMute(true)
                        }
                    } else if self.isViewingRemote {
                        self.audioPlayer.start()
                        self.sendCursorModeToHost()
                        self.startKeepalive()
                        let cfg = self.qualityConfig
                        if let payload = self.encodeQualityConfigJSON(cfg) {
                            self.bridge.sendControlJSON(payload)
                        }
                        if self.desiredRemoteDisplayID != 0 {
                            self.selectRemoteDisplay(self.desiredRemoteDisplayID)
                        }
                    }
                } else if state == "disconnected" || (state == "listening" && wasConnected) {
                    self.clipboardSync.stop()
                    self.cursorMonitor.stop()
                    self.stopKeepalive()
                    self.audioPlayer.stop()
                    self.speakerMute.restore()
                    self.updatePowerAssertions()
                    if self.isHostRoleActive {
                        self.sessionState = self.isHosting ? "listening" : "idle"
                        self.privacyShield.hide()
                        self.hostPrivacyActive = false
                        self.injector.releaseAll()
                        self.captureTask?.cancel()
                        self.resetDynamicScale()
                        if !self.isHosting {
                            self.encoder.invalidate()
                        } else {
                            self.encoder.requestKeyframe()
                        }
                        await self.capture.stop()
                        if self.autoLockOnDisconnect {
                            PrivacyShield.lockHostScreen()
                            self.appendLog(L10n.t("Remote disconnected; locked local screen", "远端已断开，已自动锁定本机屏幕"))
                        }
                    } else if self.isViewingRemote {
                        self.remotePrivacyActive = false
                        self.remoteCursorShape = .arrow
                        self.decoder.invalidate()
                        if !self.userInitiatedDisconnect {
                            self.scheduleReconnect()
                        }
                    }
                }
            }
        }

        bridge.onKeyframeReq = { [weak self] in
            self?.encoder.requestKeyframe()
        }

        bridge.onLTRAck = { [weak self] tok in
            self?.encoder.acknowledgeLTR(token: tok)
        }

        bridge.onRefreshReq = { [weak self] in
            self?.encoder.requestLTRRefresh()
        }

        bridge.onFrameLost = { [weak self] in
            self?.decoder.enterRecoveryWait()
        }

        bridge.onBitrateUpdate = { [weak self] update in
            let congested = update.reason == "congestion_drain" || update.reason == "rtt_queue"
            self?.encoder.updateBitrate(mbps: update.targetBitrateMbps, congested: congested)
            Task { @MainActor in
                guard let self else { return }
                self.lastBitrateUpdate = update
                self.evaluateDynamicResolution(targetMbps: update.targetBitrateMbps)
            }
        }

        decoder.onReferenceDecoded = { [weak self] token in self?.bridge.sendLTRAck(token: token) }
        decoder.onDecodeError = { [weak self] in
            self?.decoder.enterRecoveryWait()
            self?.bridge.requestKeyframe()
        }
        bridge.onVideoFrame = { [weak self] data, isKF, ptsUs in
            self?.decoder.decode(annexB: data, ptsUs: ptsUs, isKeyframe: isKF)
        }
        bridge.onVideoFrameWithMeta = { [weak self] data, isKF, ptsUs, ltrToken, timing in
            self?.decoder.decode(annexB: data, ptsUs: ptsUs, isKeyframe: isKF, ltrToken: ltrToken, timing: timing)
        }

        bridge.onControlJSON = { [weak self] json in
            Task { @MainActor in
                self?.handleControlJSON(json)
            }
        }

        bridge.onInputJSON = { [weak self] json in
            guard let self, self.isHostRoleActive, !self.devHostIgnoreInput else { return }
            guard let data = json.data(using: .utf8),
                  let ev = try? self.inputDecoder.decode(RemoteInputEvent.self, from: data) else { return }
            self.injector.inject(ev)
        }

        bridge.onFileEventJSON = { [weak self] json in
            Task { @MainActor in
                self?.handleFileEventJSON(json)
            }
        }

        bridge.onStats = { [weak self] s in
            Task { @MainActor in
                self?.stats = s
            }
        }

        bridge.onPairingRequest = { [weak self] req in
            Task { @MainActor in
                self?.incomingPairingRequest = req
                NSApp.activate(ignoringOtherApps: true)
            }
        }

        bridge.onTrustedPeersChanged = { [weak self] in
            Task { @MainActor in
                self?.refreshTrustedPeers()
            }
        }

        capture.onPixelBuffer = { [weak self] pb, pts, dirtyRatio, displayTimeNs, arrivalNs in
            self?.encoder.encode(pixelBuffer: pb, pts: pts, dirtyRatio: dirtyRatio, displayTimeNs: displayTimeNs, arrivalNs: arrivalNs)
        }

        capture.onAudioBuffer = { [weak self] sb in
            guard let self else { return }
            let packets = AudioPCMCodec.encodeSampleBuffer(sb)
            for pkt in packets {
                self.bridge.sendAudio(pkt)
            }
        }

        capture.onError = { [weak self] err in
            Task { @MainActor in
                self?.appendLog(L10n.t("Capture error: \(err)", "采集错误: \(err)"))
                self?.errorBanner = L10n.t("Screen capture error: \(err)", "屏幕采集异常: \(err)")
            }
        }

        encoder.onEncodedFrame = { [weak self] data, isKF, isDroppable, ltrToken, ptsUs, encMs, timing in
            self?.bridge.sendHEVCFrame(data, ptsUs: ptsUs, isKeyframe: isKF, isDroppable: isDroppable, ltrToken: ltrToken, timing: timing)
            guard let sample = self?.encodeMeter.record(encMs) else { return }
            Task { @MainActor in self?.encodeMs = sample.ms }
        }

        encoder.onCodecInfo = { [weak self] info in
            Task { @MainActor in
                guard let self else { return }
                self.codecStatus = info
                if let json = self.encodeControlJSON([
                    "type": "codec_info",
                    "codec": info.codec,
                    "chroma": info.chroma,
                    "bit_depth": info.bitDepth,
                    "width": info.width,
                    "height": info.height,
                ]) {
                    self.bridge.sendControlJSON(json)
                }
            }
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

    // MARK: - Permissions & Displays

    func refreshPermissions() {
        hasScreenPermission = ScreenCaptureEngine.hasScreenCapturePermission()
        hasAccessibilityPermission = InputInjector.hasAccessibilityPermission(prompt: false)
    }

    func requestScreenPermission() {
        hasScreenPermission = ScreenCaptureEngine.requestScreenCapturePermission()
    }

    func requestAccessibilityPermission() {
        hasAccessibilityPermission = InputInjector.hasAccessibilityPermission(prompt: true)
    }

    func refreshLocalDisplays() async {
        let list = await ScreenCaptureEngine.enumerateDisplays()
        hostDisplays = list
        if !list.contains(where: { $0.id == hostActiveDisplayID }), let first = list.first {
            hostActiveDisplayID = first.id
        }
        injector.activeDisplayID = hostActiveDisplayID
        bridge.setDisplays(list)
    }

    // MARK: - Machines & Tailscale

    private func startAutoDiscoveryLoop() {
        discoveryLoopTask?.cancel()
        discoveryLoopTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(8))
                guard let self, !Task.isCancelled else { return }
                if !self.isViewingRemote {
                    await self.refreshTailscaleAndProbes()
                }
            }
        }
    }

    private static func isMacOSPeer(_ peer: TailscalePeer) -> Bool {
        let os = peer.os.lowercased()
        return os.contains("mac") || os.contains("darwin")
    }

    func refreshTailscaleAndProbes() async {
        let peers = await Task.detached { HostEnvironment.listTailscalePeers() }.value
        // Only keep online macOS peers — never clutter with Linux/Android/Windows/offline nodes.
        tailscalePeers = peers.filter { !$0.isSelf && $0.online && Self.isMacOSPeer($0) }
        localInfo = HostEnvironment.localInfo()
        await probeAllMachines()
    }

    func probeAllMachines() async {
        let myID = deviceID
        var targets: [(key: String, host: String, port: UInt16)] = []
        var seen = Set<String>()

        func addTarget(_ host: String, _ port: UInt16, key: String) {
            let sig = "\(host):\(port)"
            guard seen.insert(sig).inserted else { return }
            targets.append((key: key, host: host, port: port))
        }

        for m in machines {
            addTarget(m.host, m.port, key: m.id)
        }
        for lan in lanHosts {
            addTarget(lan.host, lan.port, key: lan.id)
        }
        for peer in tailscalePeers {
            addTarget(peer.ip, 7788, key: "ts:\(peer.ip):7788")
        }

        var updated: [String: ProbeResult] = probeResults
        await withTaskGroup(of: (String, String, ProbeResult).self) { group in
            for t in targets {
                group.addTask {
                    let res = HostEnvironment.probeHost(host: t.host, port: t.port, clientID: myID)
                    return (t.key, "\(t.host):\(t.port)", res)
                }
            }
            for await (key, sig, res) in group {
                updated[key] = res
                updated[sig] = res
            }
        }
        probeResults = updated
        rebuildDiscoveredList()
    }

    private func rebuildDiscoveredList() {
        var bySig: [String: DiscoveredHostEntry] = [:]

        func merge(
            id: String,
            name: String,
            host: String,
            port: UInt16,
            deviceID: String,
            source: String,
            pinRequired: Bool,
            isSaved: Bool,
            savedRecord: MachineRecord?
        ) {
            if !deviceID.isEmpty && deviceID == self.deviceID {
                return
            }
            let sig = "\(host):\(port)"
            let probe = probeResults[id] ?? probeResults[sig]
            let isOnline = probe?.ok == true
            let health = probe?.health

            // Only show hosts that are confirmed running TailDesk (or explicitly saved by the user).
            if !isOnline && !isSaved && source != "lan" {
                return
            }

            let resolvedName = (health?.name.isEmpty == false ? health?.name : nil) ?? name
            let resolvedDevID = (health?.deviceID.isEmpty == false ? health?.deviceID : nil) ?? deviceID
            if !resolvedDevID.isEmpty && resolvedDevID == self.deviceID {
                return
            }
            let resolvedPin = health?.pinRequired ?? pinRequired

            let rec = savedRecord ?? MachineRecord(
                id: id,
                name: resolvedName,
                host: host,
                port: port,
                pin: "",
                notes: source,
                lastConnectedAt: nil
            )
            let entry = DiscoveredHostEntry(
                id: sig,
                name: resolvedName,
                host: host,
                port: port,
                deviceID: resolvedDevID,
                source: source,
                rttMs: probe?.rttMs,
                pinRequired: resolvedPin,
                isOnline: isOnline,
                isSaved: isSaved,
                isTrusted: false,
                machine: rec
            )

            // Deduplicate preferring saved > Tailscale/LAN online with lower RTT.
            if let existing = bySig[sig] {
                if isSaved && !existing.isSaved {
                    bySig[sig] = entry
                } else if entry.isOnline && !existing.isOnline {
                    bySig[sig] = entry
                }
            } else {
                bySig[sig] = entry
            }
        }

        for m in machines {
            merge(
                id: m.id,
                name: m.name,
                host: m.host,
                port: m.port,
                deviceID: "",
                source: "saved",
                pinRequired: false,
                isSaved: true,
                savedRecord: m
            )
        }
        for lan in lanHosts {
            merge(
                id: lan.id,
                name: lan.name,
                host: lan.host,
                port: lan.port,
                deviceID: lan.deviceID,
                source: "lan",
                pinRequired: lan.pinRequired,
                isSaved: false,
                savedRecord: nil
            )
        }
        for peer in tailscalePeers {
            let key = "ts:\(peer.ip):7788"
            if probeResults[key]?.ok == true {
                merge(
                    id: key,
                    name: peer.hostName,
                    host: peer.ip,
                    port: 7788,
                    deviceID: probeResults[key]?.health?.deviceID ?? "",
                    source: "tailscale",
                    pinRequired: probeResults[key]?.health?.pinRequired ?? false,
                    isSaved: false,
                    savedRecord: nil
                )
            }
        }

        // Also collapse same deviceID seen over both LAN IP and Tailscale IP (preferring lower RTT).
        var byDevice: [String: DiscoveredHostEntry] = [:]
        var anonymous: [DiscoveredHostEntry] = []
        for entry in bySig.values {
            if entry.deviceID.isEmpty {
                anonymous.append(entry)
                continue
            }
            if let existing = byDevice[entry.deviceID] {
                if entry.isOnline && !existing.isOnline {
                    byDevice[entry.deviceID] = entry
                } else if entry.isOnline == existing.isOnline,
                          (entry.rttMs ?? 9999) < (existing.rttMs ?? 9999) {
                    byDevice[entry.deviceID] = entry
                }
            } else {
                byDevice[entry.deviceID] = entry
            }
        }

        discoveredDevices = (Array(byDevice.values) + anonymous).sorted { lhs, rhs in
            if lhs.isOnline != rhs.isOnline { return lhs.isOnline }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    func addMachine(name: String, host: String, port: UInt16, pin: String, notes: String) {
        let rec = MachineRecord(
            id: UUID().uuidString,
            name: name.isEmpty ? host : name,
            host: host.trimmingCharacters(in: .whitespacesAndNewlines),
            port: port,
            pin: pin,
            notes: notes,
            lastConnectedAt: nil
        )
        machines.append(rec)
        HostEnvironment.saveMachines(machines)
        Task { await probeAllMachines() }
    }

    func addFromTailscale(_ peer: TailscalePeer) {
        if machines.contains(where: { $0.host == peer.ip }) { return }
        addMachine(name: peer.hostName, host: peer.ip, port: 7788, pin: "", notes: peer.os)
    }

    func updateMachine(_ updated: MachineRecord) {
        if let idx = machines.firstIndex(where: { $0.id == updated.id || ($0.host == updated.host && $0.port == updated.port) }) {
            machines[idx] = updated
        } else {
            var copy = updated
            if copy.id.hasPrefix("ts:") || copy.id.contains(":") {
                copy.id = UUID().uuidString
            }
            machines.append(copy)
        }
        HostEnvironment.saveMachines(machines)
        rebuildDiscoveredList()
        Task { await probeAllMachines() }
    }

    func removeMachine(_ rec: MachineRecord) {
        machines.removeAll { $0.id == rec.id }
        probeResults.removeValue(forKey: rec.id)
        HostEnvironment.saveMachines(machines)
    }

    // MARK: - Host Mode

    func toggleHosting() {
        if isHosting {
            stopHosting()
        } else {
            startHosting()
        }
    }

    func startHosting() {
        refreshPermissions()
        isHostRoleActive = true
        bridge.setDisplays(hostDisplays)
        switch bridge.startHost(port: hostPort, pin: hostPin) {
        case .success(let actualPort):
            hostPort = actualPort
            isHosting = true
            errorBanner = nil
            updatePowerAssertions()
            lanDiscovery.startAdvertising(
                name: devHostPort != nil ? "\(localInfo.hostname) (\(L10n.t("Loopback", "回环测试")))" : localInfo.hostname,
                port: actualPort,
                deviceID: deviceID,
                pinRequired: !hostPin.isEmpty
            )
            appendLog(L10n.t("Host service listening on :\(actualPort)", "被控服务已启动，监听 :\(actualPort)"))
            prewarmHostPipeline()
        case .failure(let err):
            isHosting = false
            isHostRoleActive = false
            updatePowerAssertions()
            errorBanner = L10n.t("Failed to start host service: \(err)", "启动被控服务失败: \(err)")
        }
    }

    func stopHosting() {
        captureTask?.cancel()
        resetDynamicScale()
        cursorMonitor.stop()
        clipboardSync.stop()
        lanDiscovery.stopAdvertising()
        privacyShield.hide()
        hostPrivacyActive = false
        speakerMute.restore()
        injector.releaseAll()
        Task { await capture.stop() }
        encoder.invalidate()
        bridge.stopHost()
        isHosting = false
        isHostRoleActive = false
        updatePowerAssertions()
    }

    func toggleHostPrivacyShield() {
        hostPrivacyActive.toggle()
        privacyShield.setActive(hostPrivacyActive)
        if let json = encodeControlJSON(["type": "privacy_state", "enabled": hostPrivacyActive]) {
            bridge.sendControlJSON(json)
        }
    }

    func disconnectHostPeer() {
        guard isHostRoleActive else { return }
        bridge.sendControlJSON("{\"type\":\"bye\"}")
        captureTask?.cancel()
        resetDynamicScale()
        cursorMonitor.stop()
        clipboardSync.stop()
        privacyShield.hide()
        hostPrivacyActive = false
        speakerMute.restore()
        injector.releaseAll()
        Task { await capture.stop() }
        encoder.invalidate()
        bridge.disconnect()
        sessionState = isHosting ? "listening" : "idle"
        sessionMessage = L10n.t("Disconnected", "已断开远端连接")
        appendLog(L10n.t("Disconnected remote control session", "已主动断开远端控制连接"))
    }

    private func resetDynamicScale() {
        dynamicScaleTask?.cancel()
        dynamicScaleTask = nil
        dynamicScale = 1.0
        lastDynamicScaleNs = 0
        AudioAACELDEncoder.shared.reset()
    }

    private func evaluateDynamicResolution(targetMbps: Double) {
        guard isHostRoleActive, sessionState == "connected", qualityConfig.preset == .auto else { return }
        let desiredScale: Double
        if targetMbps < 7.0 {
            desiredScale = 0.55
        } else if targetMbps < 13.5 {
            desiredScale = 0.75
        } else if targetMbps >= 16.5 {
            desiredScale = 1.0
        } else {
            return
        }
        guard abs(desiredScale - dynamicScale) > 0.01 else { return }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let isDowngrade = desiredScale < dynamicScale
        let cooldownNs: UInt64 = isDowngrade ? 2_500_000_000 : 4_500_000_000
        if lastDynamicScaleNs != 0 && nowNs &- lastDynamicScaleNs < cooldownNs {
            return
        }
        dynamicScale = desiredScale
        lastDynamicScaleNs = nowNs

        var scaledCfg = qualityConfig
        scaledCfg.scale = min(qualityConfig.scale, desiredScale)
        let use10 = scaledCfg.prefer10bit && codecStatus.supports10Bit
        let hideCursor = hostHideCursor
        dynamicScaleTask?.cancel()
        dynamicScaleTask = Task { [weak self] in
            guard let self else { return }
            if let dims = await self.capture.updateConfig(config: scaledCfg, use10Bit: use10, showsCursor: !hideCursor) {
                guard !Task.isCancelled, self.isHostRoleActive, self.sessionState == "connected" else { return }
                self.encoder.configure(width: dims.width, height: dims.height, config: scaledCfg, captureFPS: dims.fps)
                let pct = Int((desiredScale * 100).rounded())
                self.appendLog(L10n.t(
                    "Auto resolution ladder -> \(pct)% (\(dims.width)×\(dims.height) @ \(String(format: "%.1f", targetMbps)) Mbps)",
                    "自适应分辨率档位 -> \(pct)% (\(dims.width)×\(dims.height) @ \(String(format: "%.1f", targetMbps)) Mbps)"
                ))
            }
        }
    }

    private func prewarmHostPipeline() {
        let displayID = hostActiveDisplayID
        let cfg = qualityConfig
        let targetWID = benchWindowID
        Task { [weak self] in
            guard let self else { return }
            if let dims = await self.capture.prewarm(displayID: displayID, config: cfg, targetWindowID: targetWID) {
                let enc = self.encoder
                await Task.detached(priority: .userInitiated) {
                    enc.prewarm(width: dims.width, height: dims.height, config: cfg, captureFPS: dims.fps)
                }.value
            }
        }
    }

    private func startHostCaptureIfNeeded() {
        captureTask?.cancel()
        resetDynamicScale()
        let displayID = hostActiveDisplayID
        let cfg = qualityConfig
        let hideCursor = hostHideCursor
        let tConnect = tailDeskUptimeNs()
        captureTask = Task {
            do {
                if hostDisplays.isEmpty {
                    await refreshLocalDisplays()
                }
                let use10 = cfg.prefer10bit && codecStatus.supports10Bit
                encoder.requestKeyframe()
                let dims = try await capture.start(
                    displayID: displayID,
                    config: cfg,
                    use10Bit: use10,
                    showsCursor: !hideCursor,
                    capturesAudio: benchWindowID == nil,
                    targetWindowID: benchWindowID
                )
                guard !Task.isCancelled, isHostRoleActive, sessionState == "connected" else {
                    await capture.stop()
                    return
                }
                injector.activeDisplayID = displayID
                let recreated = encoder.configure(width: dims.width, height: dims.height, config: cfg, captureFPS: dims.fps)
                if recreated {
                    encoder.requestKeyframe()
                }
                if ProcessInfo.processInfo.environment["TAILDESK_STAGE_TIMING"] == "1" {
                    let ms = Double(tailDeskUptimeNs() - tConnect) / 1e6
                    FileHandle.standardError.write(Data(String(format: "[startup] host_capture_ready=%.1fms (recreated=%@)\n", ms, recreated ? "yes" : "no").utf8))
                }
                let modeLabel = cfg.hidpi ? "HiDPI" : "1x"
                appendLog(L10n.t("Capturing display \(displayID) (\(dims.width)×\(dims.height) \(modeLabel), \(use10 ? "10-bit P010" : "8-bit NV12"), stereo audio)", "开始采集显示器 \(displayID) (\(dims.width)×\(dims.height) \(modeLabel), \(use10 ? "10-bit P010" : "8-bit NV12"), 立体声音频)"))
                sendDisplaysToClient()
            } catch {
                let msg = L10n.t("Failed to start capture: \(error.localizedDescription)", "屏幕采集启动失败: \(error.localizedDescription)")
                errorBanner = msg
                appendLog(msg)
            }
        }
    }

    func switchHostDisplay(to displayID: UInt32) {
        hostActiveDisplayID = displayID
        injector.activeDisplayID = displayID
        if isHosting && sessionState == "connected" {
            startHostCaptureIfNeeded()
        }
    }

    private func sendDisplaysToClient() {
        struct Payload: Encodable {
            let type = "displays"
            let displays: [DisplayInfo]
            let active_id: UInt32
        }
        if let data = try? JSONEncoder().encode(Payload(displays: hostDisplays, active_id: hostActiveDisplayID)),
           let str = String(data: data, encoding: .utf8) {
            bridge.sendControlJSON(str)
        }
    }

    private func runAutomatedBenchClient(host: String, port: UInt16) {
        let machine = MachineRecord(
            id: "bench-\(host)-\(port)",
            name: "Bench \(host):\(port)",
            host: host,
            port: port,
            pin: "",
            notes: "local-bench",
            lastConnectedAt: nil
        )
        let sid = "bench-\(port)"
        let startup = BenchMetricsCollector()
        let connectStart = tailDeskUptimeNs()
        openRemoteSession(for: machine, sessionID: sid)
        guard let session = sessions[sid] else { exit(1) }
        // A CLI launch can restore with no SwiftUI main window. Do not depend
        // on its openWindow observer to attach a Metal surface to the benchmark.
        let preview = NSWindow(contentRect: NSRect(x: 260, y: 140, width: 1280, height: 820),
                               styleMask: [.titled], backing: .buffered, defer: false)
        preview.isReleasedWhenClosed = false
        // A fully occluded Metal window can submit drawables with no
        // presentation timestamp. Keep only the short-lived test surface visible.
        preview.level = .floating
        preview.title = "TailDesk Bench Viewer"
        let canvas = MetalRemoteCanvasView(frame: preview.contentView?.bounds ?? .zero)
        canvas.inputEnabled = false
        preview.contentView = canvas
        preview.orderFrontRegardless()
        session.frameRelay.measure(with: startup)
        session.frameRelay.attach(canvas)
        let duration = benchDurationSec
        let outPath = benchOutPath
        Task { @MainActor [weak self] in
            // Warmup 2s before resetting metrics so initial handshake/IDR settles
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let freshCollector = BenchMetricsCollector()
            session.frameRelay.measure(with: freshCollector)
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            session.frameRelay.measure(with: nil)
            // Freeze the measurement interval before closing the window.
            var summary = freshCollector.summaryDict()
            let early = startup.firstFrameMetrics(since: connectStart)
            let first = early.isEmpty ? freshCollector.firstFrameMetrics(since: connectStart) : early
            for (name, value) in first { summary[name] = value }
            summary["viewer_visible"] = preview.occlusionState.contains(.visible)
            preview.close()
            summary["requested_fps"] = session.qualityConfig.targetFps
            if let display = session.remoteDisplays.first(where: { $0.id == session.activeRemoteDisplayID }) {
                summary["host_refresh_hz"] = display.refreshRate
            }
            if let data = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                if let outPath {
                    try? str.write(toFile: outPath, atomically: true, encoding: .utf8)
                } else {
                    print(str)
                    fflush(stdout)
                }
            }
            self?.sessions[sid]?.disconnect()
            self?.sessions.removeValue(forKey: sid)
            try? await Task.sleep(nanoseconds: 200_000_000)
            exit(0)
        }
    }

    // MARK: - Pairing A & Trusted Devices

    func refreshTrustedPeers() {
        trustedPeers = TrustedPeerStore.shared.allPeers()
        activePairingCode = bridge.currentPairingCode()
    }

    func revokeTrustedPeer(_ peer: TrustedPeerRecord) {
        TrustedPeerStore.shared.revoke(deviceID: peer.deviceID)
        refreshTrustedPeers()
        showToast(L10n.t("Removed trusted device \(peer.name)", "已移除受信任设备 \(peer.name)"))
    }

    func generateHostPairingCode() {
        activePairingCode = bridge.generatePairingCode()
    }

    func clearHostPairingCode() {
        bridge.clearPairingCode()
        activePairingCode = nil
    }

    func respondToIncomingPairing(allow: Bool) {
        guard let req = incomingPairingRequest else { return }
        incomingPairingRequest = nil
        bridge.approvePairing(requestID: req.id, allow: allow)
        refreshTrustedPeers()
        appendLog(allow
            ? L10n.t("Approved pairing for \(req.clientName) (\(req.clientDeviceID))", "已批准 \(req.clientName) (\(req.clientDeviceID)) 的配对请求")
            : L10n.t("Denied pairing for \(req.clientName)", "已拒绝 \(req.clientName) 的配对请求"))
    }

    func startClientPairing(host: String, port: UInt16, mode: String) async -> Result<(requestID: String, sasCode: String, hostName: String, hostEdPub: String, clientNonce: String, hostNonce: String, transcript: Data), TailDeskError> {
        let br = bridge
        return await Task.detached {
            br.startPairing(host: host, port: port, mode: mode)
        }.value
    }

    func completeClientPairing(
        host: String,
        port: UInt16,
        requestID: String,
        hostName: String,
        hostEdPub: String,
        clientNonce: String,
        hostNonce: String,
        transcript: Data,
        pairingCode: String?
    ) async -> Result<String, TailDeskError> {
        let br = bridge
        let res = await Task.detached {
            br.completePairing(
                host: host, port: port, requestID: requestID, hostName: hostName,
                hostEdPub: hostEdPub, clientNonce: clientNonce, hostNonce: hostNonce,
                transcript: transcript, pairingCode: pairingCode
            )
        }.value
        if case .success("approved") = res {
            refreshTrustedPeers()
        }
        return res
    }

    // MARK: - Client Mode

    func requestConnect(to entry: DiscoveredHostEntry) {
        if sessions[entry.id] != nil {
            sessionOpenRequest = SessionOpenRequest(sessionID: entry.id)
            return
        }
        connectingHostKey = entry.id
        openRemoteSession(for: entry.machine, sessionID: entry.id)
    }

    func requestConnect(to machine: MachineRecord) {
        let sid = "\(machine.host):\(machine.port)"
        if sessions[sid] != nil {
            sessionOpenRequest = SessionOpenRequest(sessionID: sid)
            return
        }
        connectingHostKey = sid
        openRemoteSession(for: machine, sessionID: sid)
    }

    func openRemoteSession(for machine: MachineRecord, sessionID: String? = nil) {
        let sid = sessionID ?? "\(machine.host):\(machine.port)"
        if sessions[sid] != nil {
            connectingHostKey = nil
            sessionOpenRequest = SessionOpenRequest(sessionID: sid)
            return
        }
        errorBanner = nil
        if let idx = machines.firstIndex(where: { $0.id == machine.id }) {
            machines[idx].lastConnectedAt = UInt64(Date().timeIntervalSince1970)
            HostEnvironment.saveMachines(machines)
        }

        let session = RemoteSession(
            id: sid,
            machine: machine,
            deviceID: deviceID,
            downloadDir: downloadDir,
            initialQuality: qualityConfig,
            localCursorEnabled: localCursorEnabled,
            clipboardSyncEnabled: clipboardSyncEnabled,
            audioEnabled: audioEnabled
        )
        session.onLog = { [weak self] line in
            self?.appendLog(line)
        }
        session.onFileEvent = { [weak self] _, json in
            self?.handleFileEventJSON(json)
        }
        session.onClosed = { [weak self] closedID in
            guard let self else { return }
            self.sessions.removeValue(forKey: closedID)
            self.isViewingRemote = !self.sessions.isEmpty
        }

        sessions[sid] = session
        isViewingRemote = true

        Task { @MainActor [weak self] in
            let res = await session.connect()
            guard let self else { return }
            self.connectingHostKey = nil
            switch res {
            case .success:
                if self.benchConnectTarget == nil {
                    self.sessionOpenRequest = SessionOpenRequest(sessionID: sid)
                }
            case .failure(let err):
                self.sessions.removeValue(forKey: sid)
                self.isViewingRemote = !self.sessions.isEmpty
                if err.message == "PAIRING_REQUIRED" {
                    self.pairingMachine = machine
                } else {
                    self.errorBanner = L10n.t("Failed to connect to \(machine.name): \(err)", "连接 \(machine.name) 失败: \(err)")
                }
            }
        }
    }

    func closeSession(id: String) {
        guard let s = sessions.removeValue(forKey: id) else { return }
        s.disconnect()
        isViewingRemote = !sessions.isEmpty
    }

    func disconnectAllSessions() {
        let all = Array(sessions.values)
        sessions.removeAll()
        for s in all {
            s.disconnect()
        }
        isViewingRemote = false
    }

    func connect(to machine: MachineRecord, isReconnect: Bool = false) {
        reconnectTask?.cancel()
        userInitiatedDisconnect = false
        activeMachine = machine
        errorBanner = nil
        isHostRoleActive = false
        activeRemoteName = machine.name
        activeRemoteHost = machine.host
        if !isReconnect {
            remoteDisplays = []
            desiredRemoteDisplayID = 0
            reconnectAttempt = 0
            isReconnecting = false
        }
        renderFps = 0
        decodeMeter.reset()

        if !isReconnect, let idx = machines.firstIndex(where: { $0.id == machine.id }) {
            machines[idx].lastConnectedAt = UInt64(Date().timeIntervalSince1970)
            HostEnvironment.saveMachines(machines)
        }

        let host = machine.host
        let port = machine.port
        let pin = machine.pin
        Task {
            let res = await Task.detached { [bridge] in
                bridge.connectClient(host: host, port: port, pin: pin)
            }.value
            guard !self.userInitiatedDisconnect else { return }
            switch res {
            case .success:
                connectingHostKey = nil
                isViewingRemote = true
                bridge.setQuality(qualityConfig)
                appendLog(isReconnect ? L10n.t("Reconnecting TailLink session to \(machine.name)…", "正在重建与 \(machine.name) 的 TailLink 会话…") : L10n.t("Starting TailLink session to \(machine.name) (\(host):\(port))", "已向 \(machine.name) (\(host):\(port)) 发起 TailLink 会话"))
            case .failure(let err):
                connectingHostKey = nil
                if err.message == "PAIRING_REQUIRED" && !isReconnect {
                    isViewingRemote = false
                    pairingMachine = machine
                    return
                }
                if isReconnect && isViewingRemote {
                    appendLog(L10n.t("Reconnect failed for \(machine.name): \(err)", "重连 \(machine.name) 失败: \(err)"))
                    scheduleReconnect()
                } else {
                    isViewingRemote = false
                    errorBanner = L10n.t("Failed to connect to \(machine.name): \(err)", "连接 \(machine.name) 失败: \(err)")
                }
            }
        }
    }

    func disconnectSession() {
        userInitiatedDisconnect = true
        connectingHostKey = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        isReconnecting = false
        reconnectAttempt = 0
        stopKeepalive()
        if isViewingRemote && inputControlEnabled {
            bridge.sendInput(.releaseAll)
        }
        if isViewingRemote {
            bridge.sendControlJSON("{\"type\":\"bye\"}")
        }
        isViewingRemote = false
        activeMachine = nil
        desiredRemoteDisplayID = 0
        clipboardSync.stop()
        audioPlayer.stop()
        remotePrivacyActive = false
        remoteCursorShape = .arrow
        codecStatus.width = 0
        codecStatus.height = 0
        decoder.invalidate()
        bridge.disconnect()
        remoteDisplays = []
        sessionState = isHosting ? "listening" : "idle"
        sessionMessage = L10n.t("Disconnected", "已断开")
    }

    private func scheduleReconnect() {
        guard isViewingRemote, !userInitiatedDisconnect, let machine = activeMachine else { return }
        reconnectTask?.cancel()
        reconnectAttempt += 1
        isReconnecting = true
        let delay = min(15.0, pow(2.0, Double(min(reconnectAttempt - 1, 4))))
        sessionMessage = String(format: L10n.t("Connection lost. Reconnecting in %.0fs (attempt %d)…", "网络中断，%.0fs 后自动重连（第 %d 次）…"), delay, reconnectAttempt)
        appendLog(sessionMessage)

        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.isViewingRemote, !self.userInitiatedDisconnect else { return }
            self.connect(to: machine, isReconnect: true)
        }
    }

    private func startKeepalive() {
        stopKeepalive()
        keepaliveTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled, self.isViewingRemote, self.sessionState == "connected" else { continue }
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

    func toggleAudio() {
        audioEnabled.toggle()
        showToast(audioEnabled ? L10n.t("Remote stereo audio enabled", "已开启远端立体声") : L10n.t("Remote audio muted", "已静音远端声音"))
    }

    func toggleRemotePrivacyScreen() {
        let next = !remotePrivacyActive
        remotePrivacyActive = next
        if let json = encodeControlJSON(["type": "privacy_screen", "enabled": next]) {
            bridge.sendControlJSON(json)
        }
        showToast(next ? L10n.t("Remote privacy screen enabled", "已开启远端防窥黑屏") : L10n.t("Remote privacy screen disabled", "已关闭远端防窥黑屏"))
    }

    func applyQualityPreset(_ preset: QualityPreset) {
        let cfg = preset.defaultConfig()
        applyQualityConfig(cfg)
    }

    func applyQualityConfig(_ cfg: QualityConfig) {
        qualityConfig = cfg
        dynamicScaleTask?.cancel()
        dynamicScale = 1.0
        lastDynamicScaleNs = 0
        savePreferences()
        bridge.setQuality(cfg)
        if isHostRoleActive && sessionState == "connected" {
            Task {
                let use10 = cfg.prefer10bit && codecStatus.supports10Bit
                if let dims = await capture.updateConfig(config: cfg, use10Bit: use10, showsCursor: !hostHideCursor) {
                    encoder.configure(width: dims.width, height: dims.height, config: cfg, captureFPS: dims.fps)
                }
            }
        } else if isViewingRemote, let str = encodeQualityConfigJSON(cfg) {
            bridge.sendControlJSON(str)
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

    func toggleHiDPI() {
        var cfg = qualityConfig
        cfg.hidpi.toggle()
        applyQualityConfig(cfg)
        showToast(cfg.hidpi ? L10n.t("Switched to HiDPI native pixels", "已切换为 HiDPI 原生像素") : L10n.t("Switched to 1x logical pixels", "已切换为 1x 逻辑像素"))
    }

    func setTargetFps(_ fps: UInt32) {
        var cfg = qualityConfig
        cfg.targetFps = max(30, min(120, fps))
        applyQualityConfig(cfg)
        showToast(L10n.t("Target frame rate set to \(cfg.targetFps) FPS", "目标帧率已设为 \(cfg.targetFps) FPS"))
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
        case "hidpi_100":
            cfg.hidpi = true; cfg.scale = 1.0
        case "hidpi_75":
            cfg.hidpi = true; cfg.scale = 0.75
        case "1x_100":
            cfg.hidpi = false; cfg.scale = 1.0
        default:
            cfg.hidpi = false; cfg.scale = 0.75
        }
        applyQualityConfig(cfg)
        showToast(L10n.t("Resolution set to \(resolutionTitle(for: id))", "分辨率已设为 \(resolutionTitle(for: id))"))
    }

    func resolutionTitle(for id: String) -> String {
        let disp = isViewingRemote
            ? (remoteDisplays.first(where: { $0.id == activeRemoteDisplayID }) ?? remoteDisplays.first)
            : (hostDisplays.first(where: { $0.id == hostActiveDisplayID }) ?? hostDisplays.first)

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
        if isViewingRemote && sessionState == "connected" {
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

    func toggleCaptureShortcuts() {
        captureShortcuts.toggle()
        showToast(captureShortcuts ? L10n.t("Shortcut capture enabled", "已开启系统快捷键透传") : L10n.t("Shortcut capture disabled", "已关闭系统快捷键透传"))
    }

    func sendShortcut(keyCode: UInt16, flags: NSEvent.ModifierFlags, label: String? = nil) {
        guard isViewingRemote, inputControlEnabled else { return }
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

    func sendInput(_ event: RemoteInputEvent) {
        guard isViewingRemote, inputControlEnabled else { return }
        bridge.sendInput(event)
    }

    private func sendCursorModeToHost() {
        if let json = encodeControlJSON(["type": "cursor_mode", "hide_remote": localCursorEnabled]) {
            bridge.sendControlJSON(json)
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
                appendLog(L10n.t("Archiving folder: \(folderName)", "正在打包文件夹: \(folderName)"))
                Task { @MainActor [weak self] in
                    let zipURL = await Task.detached { () -> URL? in
                        let tmpDir = FileManager.default.temporaryDirectory
                        let out = tmpDir.appendingPathComponent("\(folderName)-\(UUID().uuidString.prefix(6)).zip")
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
                    guard let self else { return }
                    if let zipURL {
                        self.tempZipPaths.insert(zipURL.path)
                        self.pendingSourcePaths[zipURL.lastPathComponent] = zipURL.path
                        self.bridge.sendFile(path: zipURL.path)
                        self.appendLog(L10n.t("Sending archived folder: \(zipURL.lastPathComponent)", "开始发送打包文件夹: \(zipURL.lastPathComponent)"))
                    } else {
                        self.errorBanner = L10n.t("Failed to archive folder \"\(folderName)\"", "打包文件夹「\(folderName)」失败")
                    }
                }
            } else {
                let path = url.path
                pendingSourcePaths[url.lastPathComponent] = path
                bridge.sendFile(path: path)
                appendLog(L10n.t("Sending file: \(url.lastPathComponent)", "开始发送文件: \(url.lastPathComponent)"))
                if urls.count == 1 {
                    showToast(L10n.t("Sending \(url.lastPathComponent)…", "正在发送 \(url.lastPathComponent)…"))
                }
            }
        }
    }

    func cancelFileTransfer(_ transferID: UInt64) {
        bridge.cancelFile(transferID: transferID)
        appendLog(L10n.t("Requested cancel for transfer #\(transferID)", "已请求取消文件传输 #\(transferID)"))
    }

    func retryFileTransfer(_ item: FileTransferItem) {
        guard let src = item.sourcePath, FileManager.default.fileExists(atPath: src) else {
            errorBanner = L10n.t("Original file not found. Please drag and drop again.", "找不到原文件，请重新拖拽发送")
            return
        }
        sendFiles([URL(fileURLWithPath: src)])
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

    func requestKeyframe() {
        bridge.requestKeyframe()
    }

    // MARK: - Control & File Events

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
        case "select_display":
            if isHostRoleActive, let idNum = obj["display_id"] as? NSNumber {
                switchHostDisplay(to: idNum.uint32Value)
                sendDisplaysToClient()
            }
        case "quality_config":
            if isHostRoleActive,
               let cfgObj = obj["config"],
               let cfgData = try? JSONSerialization.data(withJSONObject: cfgObj),
               let cfg = try? JSONDecoder().decode(QualityConfig.self, from: cfgData) {
                applyQualityConfig(cfg)
            }
        case "codec_info":
            if let c = obj["codec"] as? String { codecStatus.codec = c }
            if let ch = obj["chroma"] as? String { codecStatus.chroma = ch }
            if let bd = obj["bit_depth"] as? NSNumber {
                codecStatus.bitDepth = bd.uint32Value
                if !isHostRoleActive {
                    decoder.setExpected10Bit(bd.uint32Value >= 10)
                }
            }
            if let w = obj["width"] as? NSNumber { codecStatus.width = w.uint32Value }
            if let h = obj["height"] as? NSNumber { codecStatus.height = h.uint32Value }
        case "cursor_shape":
            if !isHostRoleActive,
               let raw = obj["shape"] as? String,
               let shape = RemoteCursorShape(rawValue: raw) {
                remoteCursorShape = shape
            }
        case "cursor_mode":
            if isHostRoleActive, let hide = obj["hide_remote"] as? Bool {
                hostHideCursor = hide
                let cfg = qualityConfig
                let use10 = cfg.prefer10bit && codecStatus.supports10Bit
                Task {
                    await capture.setShowsCursor(!hide, config: cfg, use10Bit: use10)
                }
                if hide && sessionState == "connected" {
                    cursorMonitor.start()
                } else {
                    cursorMonitor.stop()
                }
            }
        case "privacy_screen":
            if isHostRoleActive, let en = obj["enabled"] as? Bool {
                hostPrivacyActive = en
                privacyShield.setActive(en)
                if let json = encodeControlJSON(["type": "privacy_state", "enabled": en]) {
                    bridge.sendControlJSON(json)
                }
            }
        case "privacy_state":
            if !isHostRoleActive, let en = obj["enabled"] as? Bool {
                remotePrivacyActive = en
            }
        case "clipboard_text", "clipboard_begin", "clipboard_chunk", "clipboard_end":
            clipboardSync.handleControlMessage(type: type, obj: obj)
        default:
            break
        }
    }

    private func handleFileEventJSON(_ json: String) {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String,
              let tidNum = obj["transfer_id"] as? NSNumber else { return }
        let tid = tidNum.uint64Value
        let dir = (obj["direction"] as? String) ?? "receive"
        let name = (obj["file_name"] as? String) ?? "file"

        if type == "progress" {
            let sent = (obj["transferred_bytes"] as? NSNumber)?.uint64Value ?? 0
            let total = (obj["total_bytes"] as? NSNumber)?.uint64Value ?? 0
            let speed = (obj["speed_mbps"] as? NSNumber)?.doubleValue ?? 0
            let existingSource = transfers.first(where: { $0.id == tid })?.sourcePath ?? pendingSourcePaths[name]
            let item = FileTransferItem(
                id: tid, direction: dir, fileName: name,
                transferredBytes: sent, totalBytes: total, speedMbps: speed,
                completed: false, verified: false, savedPath: nil, error: nil,
                sourcePath: existingSource
            )
            if let idx = transfers.firstIndex(where: { $0.id == tid }) {
                transfers[idx] = item
            } else {
                transfers.insert(item, at: 0)
            }
        } else if type == "completed" {
            let total = (obj["total_bytes"] as? NSNumber)?.uint64Value ?? 0
            let verified = (obj["verified"] as? Bool) ?? false
            let saved = obj["saved_path"] as? String
            let err = obj["error"] as? String
            let existingSource = transfers.first(where: { $0.id == tid })?.sourcePath ?? pendingSourcePaths[name]
            let item = FileTransferItem(
                id: tid, direction: dir, fileName: name,
                transferredBytes: total, totalBytes: total, speedMbps: 0,
                completed: true, verified: verified, savedPath: saved, error: err,
                sourcePath: existingSource
            )
            if let idx = transfers.firstIndex(where: { $0.id == tid }) {
                transfers[idx] = item
            } else {
                transfers.insert(item, at: 0)
            }
            if err == nil, let src = existingSource, tempZipPaths.remove(src) != nil {
                try? FileManager.default.removeItem(atPath: src)
            }
            if let err {
                appendLog(L10n.t("File transfer failed \(name): \(err)", "文件传输失败 \(name): \(err)"))
            } else {
                appendLog(L10n.t("File transfer complete \(name) (SHA-256: \(verified ? "verified" : "unverified"))", "文件传输完成 \(name) (SHA-256: \(verified ? "已校验" : "未校验"))"))
            }
        }
    }

    private func encodeControlJSON(_ dict: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func appendLog(_ line: String) {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        let formatted = "[\(df.string(from: Date()))] \(line)"
        logs.insert(formatted, at: 0)
        if logs.count > 120 {
            logs.removeLast(logs.count - 120)
        }
        if devHostPort != nil || ProcessInfo.processInfo.environment["TAILDESK_LOG"] == "1" {
            let logLine = formatted + "\n"
            if let data = logLine.data(using: .utf8) {
                try? FileHandle.standardError.write(contentsOf: data)
            }
        }
    }
}
