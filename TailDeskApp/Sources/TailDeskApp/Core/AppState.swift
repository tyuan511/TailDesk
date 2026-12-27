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
    var hostUDPPort: UInt16 = 7789 { didSet { savePreferences() } }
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
    var hostInputLocked: Bool = false
    var hostAccessPolicy: HostAccessPolicy = .autoAllow {
        didSet {
            savePreferences()
            bridge.setHostGovernance(accessPolicy: hostAccessPolicy, confirmTakeover: confirmSessionTakeover)
        }
    }
    var headlessVirtualDisplay: Bool = true { didSet { savePreferences() } }
    var allowRemoteUnlock: Bool = false {
        didSet {
            savePreferences()
            if isHostRoleActive && sessionState == "connected" {
                sendHostLockStateToClient()
            }
        }
    }
    var systemServiceStatus: SystemServiceStatus = SystemServiceManager.currentStatus()
    var systemServiceBusy: Bool = false
    var systemServiceNotice: String?
    var showHostControlBar: Bool = true {
        didSet {
            savePreferences()
            syncHostControlBar()
        }
    }
    var confirmSessionTakeover: Bool = true {
        didSet {
            savePreferences()
            bridge.setHostGovernance(accessPolicy: hostAccessPolicy, confirmTakeover: confirmSessionTakeover)
        }
    }
    var sharpnessLevel: SharpnessLevel = .auto {
        didSet {
            savePreferences()
            for s in sessions.values { s.sharpnessLevel = sharpnessLevel }
        }
    }
    var preferTabbedWindows: Bool = false {
        didSet {
            savePreferences()
            for s in sessions.values { s.preferTabbedWindows = preferTabbedWindows }
        }
    }
    var showDockIcon: Bool = true {
        didSet {
            savePreferences()
            guard !isRestoringPreferences else { return }
            applyDockIconPolicy()
        }
    }
    var modifierRemap: ModifierRemapMode = .none {
        didSet {
            savePreferences()
            for s in sessions.values { s.modifierRemap = modifierRemap }
        }
    }
    var customMacros: [CustomShortcutMacro] = CustomShortcutMacro.defaults {
        didSet {
            savePreferences()
            for s in sessions.values { s.customMacros = customMacros }
        }
    }
    var thumbnailRevision: Int = 0
    var auditRecords: [ConnectionAuditRecord] = ConnectionAuditStore.shared.allRecords()
    var hostChatMessages: [ChatMessageItem] = []
    var hostSessionViewOnly: Bool = false {
        didSet { hostGate.set(viewOnly: hostSessionViewOnly) }
    }
    var connectedHostPeerName: String = ""
    var incomingSessionApproval: PendingSessionApproval?
    var showQuickConnect: Bool = false
    var selectedDeviceGroup: String = ""
    let updater = SoftwareUpdater()

    var supportsUpdates: Bool { devHostPort == nil && benchScene == nil && benchConnectTarget == nil }

    /// Strict idle gate used for silent quit-time auto-install (`finishOnQuit`).
    var canInstallUpdate: Bool {
        supportsUpdates && sessions.isEmpty && connectingHostKeys.isEmpty && sessionState != "connected"
            && incomingSessionApproval == nil && incomingPairingRequest == nil
            && !transfers.contains { !$0.completed }
            && NSRunningApplication.runningApplications(withBundleIdentifier: UpdateChecker.bundleID).count <= 1
    }

    /// Interactive gate used when the user explicitly clicks "Install & Restart":
    /// allows updating during active remote desktop sessions (which auto-reconnect after restart),
    /// while still blocking active file transfers, pending approvals, or duplicate instances.
    var canInstallUpdateInteractively: Bool {
        supportsUpdates
            && !isRestartingForUpdate
            && incomingSessionApproval == nil && incomingPairingRequest == nil
            && !transfers.contains { !$0.completed }
            && NSRunningApplication.runningApplications(withBundleIdentifier: UpdateChecker.bundleID).count <= 1
    }

    var hasActiveSessionsForUpdate: Bool {
        !sessions.isEmpty || !connectingHostKeys.isEmpty || (isHostRoleActive && sessionState == "connected")
    }

    struct TakeoverPrompt: Identifiable, Sendable {
        let id = UUID()
        let machine: MachineRecord
        let sessionID: String
        let activePeerName: String
    }
    var takeoverPrompt: TakeoverPrompt?

    var launchAtLogin: Bool = LaunchAtLoginManager.isEnabled
    var hostDisplays: [DisplayInfo] = []
    var hostActiveDisplayID: UInt32 = CGMainDisplayID()
    var hasScreenPermission: Bool = ScreenCaptureEngine.hasScreenCapturePermission()
    var hasAccessibilityPermission: Bool = InputInjector.hasAccessibilityPermission(prompt: false)
    /// Set true when ScreenCaptureKit actually rejects capture with TCC (-3801) even if
    /// `CGPreflightScreenCaptureAccess()` reported a stale `true` (common after app updates).
    var screenCaptureTCCFailed: Bool = false

    var needsScreenPermissionAttention: Bool {
        !hasScreenPermission || screenCaptureTCCFailed
    }

    var needsAccessibilityAttention: Bool {
        !hasAccessibilityPermission
    }

    // Client / Multi-session viewer state
    var sessions: [String: RemoteSession] = [:]
    var sessionOpenRequest: SessionOpenRequest?
    var sessionState: String = "idle" {
        didSet { hostGate.set(connected: sessionState == "connected") }
    }
    var sessionMessage: String = L10n.t("Ready", "就绪")
    var isViewingRemote: Bool = false
    var connectingHostKey: String?
    var connectingHostKeys: Set<String> = []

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
    var localCursorEnabled: Bool = true {
        didSet {
            savePreferences()
            for s in sessions.values { s.applyGlobalPreferenceUpdate(localCursorEnabled: localCursorEnabled) }
        }
    }
    var remoteCursorShape: RemoteCursorShape = .arrow
    var captureShortcuts: Bool = true
    var clipboardSyncEnabled: Bool = true {
        didSet {
            savePreferences()
            clipboardSync.enabled = clipboardSyncEnabled
            if isHostRoleActive && sessionState == "connected" {
                if clipboardSyncEnabled { clipboardSync.start() } else { clipboardSync.stop() }
            }
            for s in sessions.values { s.applyGlobalPreferenceUpdate(clipboardSyncEnabled: clipboardSyncEnabled) }
        }
    }
    var audioEnabled: Bool = true {
        didSet {
            savePreferences()
            for s in sessions.values { s.applyGlobalPreferenceUpdate(audioEnabled: audioEnabled) }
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
    private let hostInputBlocker = HostInputBlocker()
    private let annotationOverlay = RemoteAnnotationOverlay()
    private let virtualDisplay = VirtualDisplayManager()
    private let hostControlBar = HostControlBarController()
    private let screenUnlocker: RemoteScreenUnlocker
    private var hostWasLocked = false
    let isLoginWindowHost: Bool
    let isBackgroundLaunch: Bool
    private var hostConnectedAtEpoch: UInt64 = 0
    private var pendingApprovalReply: (@Sendable (String) -> Void)?
    private let inputDecoder = JSONDecoder()

    private var captureTask: Task<Void, Never>?
    private var captureRecoveryTask: Task<Void, Never>?
    private var captureAutoRecoveryTimestamps: [UInt64] = []
    private var deferredAutoLockTask: Task<Void, Never>?
    private var deferAutoLockForClientUpdate = false
    private(set) var isRestartingForUpdate = false
    private var prewarmTask: Task<Void, Never>?
    private var hostSessionGen: UInt64 = 0
    private var toastTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var discoveryLoopTask: Task<Void, Never>?
    private let encodeMeter = VideoMeter()
    private let decodeMeter = VideoMeter()
    private final class HostGateState: @unchecked Sendable {
        private let lock = NSLock()
        private var hostActive = false
        private var connected = false
        private var viewOnly = false

        func set(hostActive: Bool? = nil, connected: Bool? = nil, viewOnly: Bool? = nil) {
            lock.lock()
            if let hostActive { self.hostActive = hostActive }
            if let connected { self.connected = connected }
            if let viewOnly { self.viewOnly = viewOnly }
            lock.unlock()
        }

        func canAcceptInput() -> Bool {
            lock.lock(); defer { lock.unlock() }
            return hostActive && !viewOnly
        }

        func canPlayIncomingAudio() -> Bool {
            lock.lock(); defer { lock.unlock() }
            return hostActive && connected && !viewOnly
        }
    }

    private final class PendingHostInitialOptions: @unchecked Sendable {
        private let lock = NSLock()
        private var hasPending = false
        private var quality: QualityConfig?
        private var hideCursor: Bool?

        func set(quality: QualityConfig?, hideCursor: Bool?) {
            lock.lock()
            self.hasPending = true
            self.quality = quality
            self.hideCursor = hideCursor
            lock.unlock()
        }

        func take() -> (quality: QualityConfig?, hideCursor: Bool?)? {
            lock.lock()
            defer { lock.unlock() }
            guard hasPending else { return nil }
            let out = (quality, hideCursor)
            hasPending = false
            quality = nil
            hideCursor = nil
            return out
        }
    }

    private let hostGate = HostGateState()
    private let pendingHostInitialOptions = PendingHostInitialOptions()
    private var isHostRoleActive = false {
        didSet { hostGate.set(hostActive: isHostRoleActive) }
    }
    private var matchResolutionTask: Task<Void, Never>?
    private var pendingSessionOpenQueue: [SessionOpenRequest] = []
    private var hostHideCursor = true
    private var activeMachine: MachineRecord?
    private var userInitiatedDisconnect = false
    private var isRestoringPreferences = false
    private var desiredRemoteDisplayID: UInt32 = 0
    private var dynamicScale: Double = 1.0
    private var lastDynamicScaleNs: UInt64 = 0
    private var pendingDynamicScale: Double?
    private var pendingDynamicScaleSinceNs: UInt64 = 0
    private var hostConfigTask: Task<Void, Never>?
    private var activeHostQuality: QualityConfig?
    private var hostQuality: QualityConfig { activeHostQuality ?? qualityConfig }
    private var effectiveHostQuality: QualityConfig {
        var cfg = hostQuality
        if cfg.preset == .auto { cfg.scale = min(cfg.scale, dynamicScale) }
        return cfg
    }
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
        let loginWindowMode = args.contains("--loginwindow-host")
        self.isLoginWindowHost = loginWindowMode
        self.isBackgroundLaunch = args.contains("--background")
        self.screenUnlocker = RemoteScreenUnlocker(isLoginWindowHost: loginWindowMode)
        if let idx = args.firstIndex(of: "--dev-host"), idx + 1 < args.count, let p = UInt16(args[idx + 1]) {
            self.devHostPort = p
            self.devHostIgnoreInput = !args.contains("--allow-input")
            let ephemID = DeviceIdentityManager(ephemeral: true)
            self.identity = ephemID
            self.bridge = TailDeskTransport(identity: ephemID, trustStore: TrustedPeerStore(storageKey: nil))
        } else if loginWindowMode {
            self.devHostPort = nil
            self.devHostIgnoreInput = false
            let lwIdentity = DeviceIdentityManager(keyFileURL: URL(fileURLWithPath: SystemServiceManager.identityFilePath))
            let lwTrust = TrustedPeerStore(fileURL: URL(fileURLWithPath: SystemServiceManager.trustedPeersFilePath))
            self.identity = lwIdentity
            self.bridge = TailDeskTransport(identity: lwIdentity, trustStore: lwTrust)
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

        if devHostPort == nil && benchConnectTarget == nil && !isLoginWindowHost { speakerMute.recoverAfterCrash() }
        let prefs = PreferencesStore.load()
        isRestoringPreferences = true
        if let devPort = devHostPort {
            deviceID = identity.deviceID
            hostPort = devPort
            hostUDPPort = 0
            hostPin = ""
            autoStartHost = true
            bridge.setAllowLoopbackAutoPair(true)
            if benchScene != nil, ProcessInfo.processInfo.environment["TAILDESK_BENCH_PRINT_PUBLIC_KEY"] == "1" {
                FileHandle.standardOutput.write(Data((identity.publicKeyBase64 + "\n").utf8))
            }
        } else if isLoginWindowHost {
            let svcCfg = SystemServiceManager.loadSyncedConfig()
            deviceID = identity.deviceID
            hostPort = svcCfg?.hostPort ?? 7788
            hostUDPPort = svcCfg?.hostUDPPort ?? 7789
            hostPin = ""
            autoStartHost = true
            allowRemoteUnlock = svcCfg?.allowRemoteUnlock ?? true
            headlessVirtualDisplay = svcCfg?.headlessVirtualDisplay ?? true
            hostAccessPolicy = svcCfg?.hostAccessPolicy ?? .autoAllow
        } else {
            deviceID = identity.deviceID
            hostPort = prefs.hostPort
            hostUDPPort = prefs.hostUDPPort
            hostPin = ""
            autoStartHost = prefs.autoStartHost
            allowRemoteUnlock = prefs.allowRemoteUnlock
        }
        trustedPeers = isLoginWindowHost ? [] : TrustedPeerStore.shared.allPeers()
        if !isLoginWindowHost {
            refreshSystemServiceStatus()
        }
        preventSleepWhileHosting = prefs.preventSleepWhileHosting
        localCursorEnabled = prefs.localCursorEnabled
        clipboardSyncEnabled = isLoginWindowHost ? false : prefs.clipboardSyncEnabled
        audioEnabled = prefs.audioEnabled
        muteHostSpeaker = isLoginWindowHost ? false : prefs.muteHostSpeaker
        autoLockOnDisconnect = isLoginWindowHost ? false : prefs.autoLockOnDisconnect
        downloadDir = prefs.downloadDir
        if !isLoginWindowHost {
            hostAccessPolicy = prefs.hostAccessPolicy
            headlessVirtualDisplay = prefs.headlessVirtualDisplay
        }
        showHostControlBar = isLoginWindowHost ? false : prefs.showHostControlBar
        confirmSessionTakeover = isLoginWindowHost ? false : prefs.confirmSessionTakeover
        sharpnessLevel = prefs.sharpnessLevel
        preferTabbedWindows = prefs.preferTabbedWindows
        showDockIcon = prefs.showDockIcon
        modifierRemap = prefs.modifierRemap
        customMacros = prefs.customMacros
        language = prefs.language
        AppLanguageObserver.shared.apply(prefs.language)
        qualityConfig = prefs.qualityConfig
        frameRelay.setWiFiPacing(qualityConfig.wifiPacing)
        if benchScene != nil || benchConnectTarget != nil,
           let value = ProcessInfo.processInfo.environment["TAILDESK_BENCH_FPS"],
           let fps = UInt32(value), (30...120).contains(fps) {
            qualityConfig.targetFps = fps
        }
        clipboardSync.enabled = clipboardSyncEnabled
        hostSessionViewOnly = (hostAccessPolicy == .viewOnly)
        isRestoringPreferences = false

        machines = HostEnvironment.loadMachines()
        bridge.setDeviceID(deviceID)
        bridge.setDownloadDir(path: downloadDir)
        bridge.setQuality(qualityConfig)
        bridge.setHostGovernance(accessPolicy: hostAccessPolicy, confirmTakeover: confirmSessionTakeover)
        wireCallbacks()
        if supportsUpdates && !isLoginWindowHost { updater.start() }

        if devHostPort == nil && !isLoginWindowHost {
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
            } else if self.devHostPort == nil && !self.isLoginWindowHost {
                self.restorePostUpdateSessionsIfNeeded()
                await refreshTailscaleAndProbes()
                self.startAutoDiscoveryLoop()
            }
        }
    }

    private func savePreferences() {
        guard !isRestoringPreferences, devHostPort == nil, benchConnectTarget == nil, !isLoginWindowHost else { return }
        PreferencesStore.save(AppPreferences(
            deviceID: deviceID,
            trustedDevices: [],
            hostPort: hostPort,
            hostUDPPort: hostUDPPort,
            autoStartHost: autoStartHost,
            preventSleepWhileHosting: preventSleepWhileHosting,
            localCursorEnabled: localCursorEnabled,
            clipboardSyncEnabled: clipboardSyncEnabled,
            wifiPacing: qualityConfig.wifiPacing,
            audioEnabled: audioEnabled,
            muteHostSpeaker: muteHostSpeaker,
            autoLockOnDisconnect: autoLockOnDisconnect,
            allowRemoteUnlock: allowRemoteUnlock,
            language: language,
            qualityConfig: qualityConfig,
            downloadDir: downloadDir,
            hostAccessPolicy: hostAccessPolicy,
            headlessVirtualDisplay: headlessVirtualDisplay,
            showHostControlBar: showHostControlBar,
            confirmSessionTakeover: confirmSessionTakeover,
            sharpnessLevel: sharpnessLevel,
            preferTabbedWindows: preferTabbedWindows,
            showDockIcon: showDockIcon,
            modifierRemap: modifierRemap,
            customMacros: customMacros
        ))
        refreshSystemServiceStatus()
    }

    private func updatePowerAssertions(forcePreventDisplay: Bool = false) {
        let preventSys = preventSleepWhileHosting && isHosting
        let preventDisp = preventSleepWhileHosting && isHosting && (sessionState == "connected" || forcePreventDisplay)
        powerAssertions.update(preventSystem: preventSys, preventDisplay: preventDisp)
        powerAssertions.setLockScreenKeepAwake(preventDisp && hostWasLocked && isHostRoleActive)
    }

    func applyDockIconPolicy() {
        guard devHostPort == nil, benchScene == nil, benchConnectTarget == nil else { return }
        let target: NSApplication.ActivationPolicy = showDockIcon ? .regular : .accessory
        guard let app = NSApp, app.activationPolicy() != target else { return }
        let activeKeyWindow = app.keyWindow
        let wasActive = app.isActive
        app.setActivationPolicy(target)
        if wasActive {
            app.activate(ignoringOtherApps: true)
            activeKeyWindow?.makeKeyAndOrderFront(nil)
        }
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

    private func currentSystemServiceConfig() -> SystemHostServiceConfig {
        SystemHostServiceConfig(
            hostPort: hostPort,
            hostUDPPort: hostUDPPort,
            allowRemoteUnlock: allowRemoteUnlock,
            headlessVirtualDisplay: headlessVirtualDisplay,
            hostAccessPolicy: hostAccessPolicy
        )
    }

    func refreshSystemServiceStatus() {
        guard !isLoginWindowHost else { return }
        systemServiceStatus = SystemServiceManager.currentStatus(
            liveConfig: currentSystemServiceConfig(),
            trustedPeers: trustedPeers
        )
    }

    func installOrSyncSystemService() {
        guard !systemServiceBusy else { return }
        systemServiceBusy = true
        systemServiceNotice = nil
        let cfg = currentSystemServiceConfig()
        let peers = TrustedPeerStore.shared.allPeers()
        let idMgr = identity
        Task { @MainActor [weak self] in
            let result = await SystemServiceManager.installOrSync(identity: idMgr, trustedPeers: peers, config: cfg)
            guard let self else { return }
            self.systemServiceBusy = false
            self.refreshSystemServiceStatus()
            switch result {
            case .success:
                let msg = L10n.t(
                    "System Service installed & synced (active on Login Window and after login)",
                    "系统后台服务已安装并同步配置（登录界面与登录后均自动运行）"
                )
                self.systemServiceNotice = msg
                self.showToast(msg)
                self.appendLog(msg)
            case .failure(let err):
                self.systemServiceNotice = err.localizedDescription
                self.errorBanner = err.localizedDescription
            }
        }
    }

    func uninstallSystemService() {
        guard !systemServiceBusy else { return }
        systemServiceBusy = true
        systemServiceNotice = nil
        Task { @MainActor [weak self] in
            let result = await SystemServiceManager.uninstall()
            guard let self else { return }
            self.systemServiceBusy = false
            self.refreshSystemServiceStatus()
            switch result {
            case .success:
                let msg = L10n.t("System Service uninstalled", "已卸载系统后台服务")
                self.systemServiceNotice = msg
                self.showToast(msg)
                self.appendLog(msg)
            case .failure(let err):
                self.systemServiceNotice = err.localizedDescription
                self.errorBanner = err.localizedDescription
            }
        }
    }

    private func sendHostLockStateToClient(_ overrideStatus: HostLockStatus? = nil) {
        guard isHostRoleActive, sessionState == "connected" else { return }
        let status = overrideStatus ?? screenUnlocker.currentStatus()
        if let json = encodeControlJSON([
            "type": "lock_state",
            "locked": status.locked,
            "login_window": status.loginWindow,
            "unlock_allowed": allowRemoteUnlock,
            "system_service": systemServiceStatus.isInstalled || isLoginWindowHost,
        ]) {
            bridge.sendControlJSON(json)
        }
    }

    private func wireCallbacks() {
        bridge.allowFileReceive = { [hostGate] in hostGate.canAcceptInput() }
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



        hostControlBar.onToggleViewOnly = { [weak self] in
            self?.toggleHostViewOnly()
        }
        hostControlBar.onTogglePrivacy = { [weak self] in
            self?.toggleHostPrivacyShield()
        }
        hostControlBar.onToggleInputLock = { [weak self] in
            self?.toggleHostInputLock()
        }
        hostControlBar.onDisconnect = { [weak self] in
            self?.disconnectHostPeer()
        }

        hostInputBlocker.onUnlockedLocally = { [weak self] in
            self?.releaseHostProtection()
        }

        screenUnlocker.onLockStatusChanged = { [weak self] status in
            guard let self, self.isHostRoleActive, self.sessionState == "connected" else { return }
            let transitionedFromLocked = self.hostWasLocked && !status.locked
            self.hostWasLocked = status.locked
            self.powerAssertions.setLockScreenKeepAwake(status.locked && self.preventSleepWhileHosting)
            self.sendHostLockStateToClient(status)
            if transitionedFromLocked {
                self.capture.invalidateContentCache()
                self.startHostCaptureIfNeeded()
            } else if !status.locked {
                self.encoder.requestKeyframe()
                self.capture.resubmitLatestFrameIfIdle()
            }
        }

        bridge.onHostInitialOptions = { [pendingHostInitialOptions] quality, hideCursor in
            pendingHostInitialOptions.set(quality: quality, hideCursor: hideCursor)
        }

        bridge.onHostPeerConnected = { [weak self] peerName, _, viewOnly in
            self?.hostGate.set(hostActive: true, viewOnly: viewOnly)
            Task { @MainActor in
                guard let self else { return }
                self.connectedHostPeerName = peerName
                self.hostSessionViewOnly = viewOnly
                self.hostConnectedAtEpoch = UInt64(Date().timeIntervalSince1970)
                self.hostChatMessages.removeAll()
                // Acquire PreventUserIdleDisplaySleep BEFORE declaring UserIsActive so powerd
                // does not arm a 10s lock-screen dim-to-sleep timer when the display wakes.
                self.updatePowerAssertions(forcePreventDisplay: true)
                self.powerAssertions.wakeDisplay()
                self.syncHostControlBar()
                if self.devHostPort == nil && self.benchScene == nil {
                    HostControlBarController.postConnectionNotification(peerName: peerName, viewOnly: viewOnly)
                }
            }
        }

        bridge.onSessionApprovalRequest = { [weak self] reqID, name, devID, viaTS, reply in
            Task { @MainActor in
                guard let self else { reply("deny"); return }
                // Never orphan an earlier signaling thread blocked on DispatchSemaphore.
                if let previous = self.pendingApprovalReply {
                    previous("deny")
                }
                self.pendingApprovalReply = reply
                self.incomingSessionApproval = PendingSessionApproval(
                    id: reqID, clientName: name, clientDeviceID: devID, viaTailscale: viaTS
                )
                self.bringMainWindowToFront()
            }
        }

        bridge.onSessionApprovalTimeout = { [weak self] reqID in
            Task { @MainActor in
                guard let self else { return }
                if self.incomingSessionApproval?.id == reqID {
                    self.incomingSessionApproval = nil
                    self.pendingApprovalReply = nil
                }
            }
        }

        bridge.onAudioFrame = { [weak self] pcm in
            guard let self, self.hostGate.canPlayIncomingAudio() else { return }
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
                    self.hostSessionGen &+= 1
                    self.captureRecoveryTask?.cancel()
                    self.captureRecoveryTask = nil
                    self.captureAutoRecoveryTimestamps.removeAll()
                    self.deferredAutoLockTask?.cancel()
                    self.deferredAutoLockTask = nil
                    self.deferAutoLockForClientUpdate = false
                    self.updatePowerAssertions()
                    if self.isHostRoleActive {
                        self.powerAssertions.wakeDisplay()
                        self.audioPlayer.start()
                        self.startHostCaptureIfNeeded()
                        self.screenUnlocker.resetSessionFailures()
                        self.screenUnlocker.startMonitoring()
                    }
                    self.reconnectTask?.cancel()
                    self.isReconnecting = false
                    self.reconnectAttempt = 0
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
                        self.syncHostControlBar()
                    }
                } else if state == "disconnected" || (state == "listening" && wasConnected) {
                    self.hostSessionGen &+= 1
                    let gen = self.hostSessionGen
                    self.captureRecoveryTask?.cancel()
                    self.captureRecoveryTask = nil
                    self.captureAutoRecoveryTimestamps.removeAll()
                    self.powerAssertions.setLockScreenKeepAwake(false)
                    self.clipboardSync.stop()
                    self.cursorMonitor.stop()
                    self.audioPlayer.stop()
                    self.speakerMute.restore()
                    self.updatePowerAssertions()
                    if self.isHostRoleActive {
                        if self.hostConnectedAtEpoch > 0 {
                            let now = UInt64(Date().timeIntervalSince1970)
                            let dur = now >= self.hostConnectedAtEpoch ? (now - self.hostConnectedAtEpoch) : 0
                            ConnectionAuditStore.shared.append(ConnectionAuditRecord(
                                peerName: self.connectedHostPeerName.isEmpty ? "Remote Mac" : self.connectedHostPeerName,
                                direction: "incoming",
                                pathType: "TailLink",
                                startedAt: self.hostConnectedAtEpoch,
                                durationSeconds: dur
                            ))
                            self.auditRecords = ConnectionAuditStore.shared.allRecords()
                            self.hostConnectedAtEpoch = 0
                        }
                        self.sessionState = self.isHosting ? "listening" : "idle"
                        self.privacyShield.hide()
                        self.hostPrivacyActive = false
                        self.hostInputBlocker.stop()
                        self.hostInputLocked = false
                        self.annotationOverlay.hide()
                        self.capture.setBackgroundIdle(false)
                        self.hostControlBar.hide()
                        self.screenUnlocker.stopMonitoring()
                        self.hostWasLocked = false
                        self.connectedHostPeerName = ""
                        self.hostSessionViewOnly = (self.hostAccessPolicy == .viewOnly)
                        self.injector.releaseAll()
                        let prevCapture = self.captureTask
                        self.captureTask = nil
                        prevCapture?.cancel()
                        self.matchResolutionTask?.cancel()
                        self.matchResolutionTask = nil
                        self.resetDynamicScale()
                        if self.virtualDisplay.isActive {
                            self.virtualDisplay.destroy()
                            self.capture.invalidateContentCache()
                            Task { await self.refreshLocalDisplays() }
                        }
                        if !self.isHosting {
                            let enc = self.encoder
                            Task.detached(priority: .userInitiated) { enc.invalidate() }
                        } else {
                            self.encoder.requestKeyframe()
                        }
                        await prevCapture?.value
                        guard self.hostSessionGen == gen, self.sessionState != "connected" else { return }
                        await self.capture.stop()
                        let shouldDeferLock = self.deferAutoLockForClientUpdate
                        self.deferAutoLockForClientUpdate = false
                        if self.autoLockOnDisconnect && !self.isRestartingForUpdate && self.devHostPort == nil && self.benchScene == nil && self.benchConnectTarget == nil {
                            if shouldDeferLock {
                                self.scheduleDeferredAutoLockAfterClientUpdate(gen: gen)
                            } else {
                                PrivacyShield.lockHostScreen()
                                self.appendLog(L10n.t("Remote disconnected; locked local screen", "远端已断开，已自动锁定本机屏幕"))
                            }
                        }
                    }
                }
            }
        }

        bridge.onKeyframeReq = { [weak self] in
            self?.encoder.requestKeyframe()
            self?.capture.resubmitLatestFrameIfIdle()
        }

        bridge.onLTRAck = { [weak self] tok in
            self?.encoder.acknowledgeLTR(token: tok)
        }

        bridge.onRefreshReq = { [weak self] in
            self?.encoder.requestLTRRefresh()
            self?.capture.resubmitLatestFrameIfIdle()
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
                self.evaluateDynamicResolution(update: update)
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
            guard let self, !self.devHostIgnoreInput, self.hostGate.canAcceptInput() else { return }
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
                guard let self, self.bridge.isPairingPending(requestID: req.id) else { return }
                self.incomingPairingRequest = req
                self.bringMainWindowToFront()
            }
        }

        bridge.onPairingResolved = { [weak self] clientEdPub in
            Task { @MainActor in
                guard let self,
                      let pending = self.incomingPairingRequest,
                      pending.clientPubKeyB64 == clientEdPub else { return }
                self.incomingPairingRequest = nil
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

        capture.onError = { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                let errDesc = error.localizedDescription
                self.appendLog(L10n.t("Capture error: \(errDesc)", "采集错误: \(errDesc)"))
                if ScreenCaptureEngine.isScreenCapturePermissionError(error) {
                    self.handleHostScreenPermissionDenied(rawDetail: errDesc)
                } else if ScreenCaptureEngine.isSystemStoppedError(error),
                          self.scheduleHostCaptureAutoRecovery(reason: errDesc) {
                    return
                } else {
                    self.errorBanner = L10n.t("Screen capture error: \(errDesc)", "屏幕采集异常: \(errDesc)")
                    self.sendHostCaptureError(code: "capture_failed", message: errDesc)
                }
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

        decoder.onDecodedFrame = { [weak self] pb, ptsUs, decMs, timing in
            self?.frameRelay.render(pb, ptsUs: ptsUs, timing: timing)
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

    static let screenPermissionResetCommand = "tccutil reset ScreenCapture dev.fastvibe.taildesk"

    func refreshPermissions() {
        hasScreenPermission = ScreenCaptureEngine.hasScreenCapturePermission()
        hasAccessibilityPermission = InputInjector.hasAccessibilityPermission(prompt: false)
    }

    func requestScreenPermission() {
        hasScreenPermission = ScreenCaptureEngine.requestScreenCapturePermission()
        openScreenRecordingSettings()
    }

    func requestAccessibilityPermission() {
        hasAccessibilityPermission = InputInjector.hasAccessibilityPermission(prompt: true)
        if !hasAccessibilityPermission {
            openAccessibilitySettings()
        }
    }

    func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func copyScreenPermissionResetCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.screenPermissionResetCommand, forType: .string)
        showToast(L10n.t("Copied Screen Recording reset command", "已复制录屏权限重置命令"))
    }

    func relaunchApp() {
        let bundlePath = Bundle.main.bundleURL.path
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", "sleep 0.6; open -n \"$1\"", "_", bundlePath]
        try? proc.run()
        NSApp.terminate(nil)
    }

    private struct PostUpdateReopenPayload: Codable {
        let savedAt: TimeInterval
        let machines: [MachineRecord]
    }

    private static let postUpdateReopenKey = "updates.reopenSessions"

    /// Installs a staged update and restarts TailDesk while coordinating automatic reconnection
    /// for both incoming host sessions (`host_updating`) and outgoing viewer sessions (`updates.reopenSessions`).
    func installUpdateAndRestart() {
        guard canInstallUpdateInteractively, updater.canInstall else { return }
        isRestartingForUpdate = true
        let nextVersion = updater.release?.version.text ?? ""
        var needsFlushDelay = false

        // 1. If we are currently hosting a remote viewer, tell it we are updating so it holds the
        //    window open, ignores our shutdown `.bye`, and fast-reconnects once the new app launches.
        if isHostRoleActive && sessionState == "connected" {
            if let json = encodeControlJSON(["type": "host_updating", "version": nextVersion]) {
                bridge.sendControlJSON(json)
                needsFlushDelay = true
            }
        }

        // 2. If we have active outgoing viewer sessions, persist them for automatic reopen after restart
        //    and let each remote host defer `autoLockOnDisconnect` briefly while we restart.
        let activeOutgoing = sessions.values.filter { !$0.isClosed }
        if !activeOutgoing.isEmpty {
            let records: [MachineRecord] = activeOutgoing.map { session in
                var m = session.machine
                m.pin = ""
                return m
            }
            if let encoded = try? JSONEncoder().encode(PostUpdateReopenPayload(
                savedAt: Date().timeIntervalSince1970,
                machines: records
            )) {
                UserDefaults.standard.set(encoded, forKey: Self.postUpdateReopenKey)
            }
            for session in activeOutgoing where session.isConnected {
                session.notifyClientUpdating()
                needsFlushDelay = true
            }
        }

        Task { @MainActor [weak self] in
            if needsFlushDelay {
                try? await Task.sleep(for: .milliseconds(180))
            }
            guard let self else { return }
            let started = self.updater.installAndRestart()
            if !started {
                self.isRestartingForUpdate = false
                UserDefaults.standard.removeObject(forKey: Self.postUpdateReopenKey)
            }
        }
    }

    private func restorePostUpdateSessionsIfNeeded() {
        guard let data = UserDefaults.standard.data(forKey: Self.postUpdateReopenKey) else { return }
        // Always consume immediately so a stale record can never loop on future launches.
        UserDefaults.standard.removeObject(forKey: Self.postUpdateReopenKey)
        guard let payload = try? JSONDecoder().decode(PostUpdateReopenPayload.self, from: data) else { return }
        let age = Date().timeIntervalSince1970 - payload.savedAt
        guard age >= -5 && age <= 90, !payload.machines.isEmpty else { return }

        bringMainWindowToFront()
        let savedMachines = payload.machines
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let self else { return }
            for saved in savedMachines {
                let target = self.machines.first(where: { $0.id == saved.id })
                    ?? self.machines.first(where: { $0.host == saved.host && $0.port == saved.port })
                    ?? saved
                self.requestConnect(to: target)
            }
            self.showToast(L10n.t("Update complete; reconnecting previous session…", "更新完成，正在自动重连先前的远程会话…"))
        }
    }

    private func scheduleDeferredAutoLockAfterClientUpdate(gen: UInt64) {
        deferredAutoLockTask?.cancel()
        appendLog(L10n.t(
            "Remote controller is updating; deferring auto-lock for 30s while waiting for reconnect",
            "主控端正在更新重启，已暂缓自动锁屏 30 秒等待重连"
        ))
        deferredAutoLockTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, !Task.isCancelled, self.hostSessionGen == gen,
                  self.sessionState != "connected", self.autoLockOnDisconnect,
                  !self.isRestartingForUpdate else { return }
            self.deferredAutoLockTask = nil
            PrivacyShield.lockHostScreen()
            self.appendLog(L10n.t(
                "Updating controller did not reconnect within 30s; locked local screen",
                "主控端更新后 30 秒内未重连，已自动锁定本机屏幕"
            ))
        }
    }

    func retryHostCapture() {
        screenCaptureTCCFailed = false
        captureRecoveryTask?.cancel()
        captureRecoveryTask = nil
        captureAutoRecoveryTimestamps.removeAll()
        refreshPermissions()
        errorBanner = nil
        if isHosting && isHostRoleActive && sessionState == "connected" {
            updatePowerAssertions()
            powerAssertions.wakeDisplay()
            capture.invalidateContentCache()
            startHostCaptureIfNeeded(preferInPlaceSwitch: false)
        }
    }

    private func scheduleHostCaptureAutoRecovery(reason: String) -> Bool {
        guard isHosting && isHostRoleActive && sessionState == "connected" else { return false }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let windowNs: UInt64 = 20_000_000_000
        captureAutoRecoveryTimestamps.removeAll { nowNs &- $0 > windowNs }
        guard captureAutoRecoveryTimestamps.count < 3 else { return false }
        captureAutoRecoveryTimestamps.append(nowNs)

        appendLog(L10n.t(
            "Screen capture paused by system (\(reason)); waking display and restarting stream…",
            "系统暂停了屏幕采集（\(reason)），正在唤醒显示器并自动恢复画面…"
        ))
        updatePowerAssertions()
        powerAssertions.wakeDisplay()
        capture.invalidateContentCache()
        let gen = hostSessionGen
        captureRecoveryTask?.cancel()
        captureRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled, self.hostSessionGen == gen,
                  self.isHosting, self.isHostRoleActive, self.sessionState == "connected" else { return }
            self.captureRecoveryTask = nil
            self.startHostCaptureIfNeeded(preferInPlaceSwitch: false)
        }
        return true
    }

    private func waitForDisplayWakeIfAsleep(targetDisplayID: CGDirectDisplayID, gen: UInt64) async {
        let initialAsleep = ScreenCaptureEngine.isDisplayAsleep(targetDisplayID)
            || ScreenCaptureEngine.areAllOnlineDisplaysAsleep()
        guard initialAsleep else { return }
        updatePowerAssertions()
        powerAssertions.wakeDisplay()
        for _ in 0..<25 {
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard !Task.isCancelled, self.hostSessionGen == gen,
                  self.isHostRoleActive, self.sessionState == "connected" else { return }
            if !ScreenCaptureEngine.isDisplayAsleep(targetDisplayID)
                && !ScreenCaptureEngine.areAllOnlineDisplaysAsleep() {
                break
            }
        }
        capture.invalidateContentCache()
    }

    private func handleHostScreenPermissionDenied(rawDetail: String) {
        screenCaptureTCCFailed = true
        hasScreenPermission = false
        let friendly = L10n.t(
            "Screen Recording permission is missing or expired. Re-add TailDesk in System Settings → Privacy & Security → Screen & System Audio Recording, then relaunch TailDesk.",
            "缺少「屏幕录制」权限（或更新后系统授权已失效）。请在「系统设置 → 隐私与安全性 → 录屏与系统录音」中移除并重新添加 TailDesk，然后重启本应用。"
        )
        errorBanner = friendly
        appendLog(L10n.t("Screen Recording TCC denied: \(rawDetail)", "屏幕录制 TCC 被拒绝: \(rawDetail)"))
        sendHostCaptureError(code: "screen_permission_denied", message: friendly)
    }

    private func sendHostCaptureError(code: String, message: String) {
        guard isHostRoleActive, sessionState == "connected" else { return }
        if let json = encodeControlJSON([
            "type": "host_capture_error",
            "code": code,
            "message": message,
        ]) {
            bridge.sendControlJSON(json)
        }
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

        // Also collapse same deviceID seen over both LAN IP and Tailscale IP (preferring lower RTT),
        // while preserving alternate IP(s) for seamless multi-path failover!
        var byDevice: [String: DiscoveredHostEntry] = [:]
        var anonymous: [DiscoveredHostEntry] = []
        for entry in bySig.values {
            if entry.deviceID.isEmpty {
                anonymous.append(entry)
                continue
            }
            if var existing = byDevice[entry.deviceID] {
                let preferIncoming = (entry.isOnline && !existing.isOnline) ||
                    (entry.isOnline == existing.isOnline && (entry.rttMs ?? 9999) < (existing.rttMs ?? 9999))
                if preferIncoming {
                    var merged = entry
                    if !merged.machine.alternateHosts.contains(existing.host) && existing.host != merged.host {
                        merged.machine.alternateHosts.append(existing.host)
                    }
                    if merged.machine.macAddress.isEmpty { merged.machine.macAddress = existing.machine.macAddress }
                    if merged.machine.group.isEmpty { merged.machine.group = existing.machine.group }
                    merged.machine.isFavorite = merged.machine.isFavorite || existing.machine.isFavorite
                    byDevice[entry.deviceID] = merged
                } else {
                    if !existing.machine.alternateHosts.contains(entry.host) && entry.host != existing.host {
                        existing.machine.alternateHosts.append(entry.host)
                    }
                    if existing.machine.macAddress.isEmpty { existing.machine.macAddress = entry.machine.macAddress }
                    if existing.machine.group.isEmpty { existing.machine.group = entry.machine.group }
                    existing.machine.isFavorite = existing.machine.isFavorite || entry.machine.isFavorite
                    byDevice[entry.deviceID] = existing
                }
            } else {
                byDevice[entry.deviceID] = entry
            }
        }

        // Enrich discovered entries with any Tailscale MagicDNS name & saved per-device metadata
        let savedByHost = Dictionary(machines.map { ("\($0.host):\($0.port)", $0) }, uniquingKeysWith: { first, _ in first })
        let allEntries: [DiscoveredHostEntry] = (Array(byDevice.values) + anonymous).map { raw in
            var e = raw
            let matchedSaved = savedByHost[e.id] ?? e.machine.alternateHosts.lazy.compactMap { savedByHost["\($0):\(e.port)"] }.first
            if let saved = matchedSaved {
                e.machine.macAddress = saved.macAddress.isEmpty ? e.machine.macAddress : saved.macAddress
                e.machine.group = saved.group
                e.machine.isFavorite = saved.isFavorite
                e.machine.preferredQuality = saved.preferredQuality
                e.machine.preferredAudio = saved.preferredAudio
                e.machine.preferredCaptureShortcuts = saved.preferredCaptureShortcuts
                e.machine.preferredDisplayID = saved.preferredDisplayID
                e.machine.matchClientResolution = saved.matchClientResolution
                e.machine.preferredVirtualPreset = saved.preferredVirtualPreset
                e.machine.autoUnlockOnConnect = saved.autoUnlockOnConnect
                for alt in saved.alternateHosts where !alt.isEmpty && alt != e.host && !e.machine.alternateHosts.contains(alt) {
                    e.machine.alternateHosts.append(alt)
                }
            }
            if let tsPeer = tailscalePeers.first(where: { $0.ip == e.host || e.machine.alternateHosts.contains($0.ip) }),
               !tsPeer.dnsName.isEmpty, tsPeer.dnsName != e.host, !e.machine.alternateHosts.contains(tsPeer.dnsName) {
                e.machine.alternateHosts.append(tsPeer.dnsName)
            }
            return e
        }

        discoveredDevices = allEntries.sorted { lhs, rhs in
            if lhs.machine.isFavorite != rhs.machine.isFavorite { return lhs.machine.isFavorite }
            if lhs.isOnline != rhs.isOnline { return lhs.isOnline }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        // Prevent trapping the user on an empty filter view after unfavoriting or deleting the last device in a group.
        if selectedDeviceGroup == "__favorites__" {
            if !discoveredDevices.contains(where: { $0.machine.isFavorite }) {
                selectedDeviceGroup = ""
            }
        } else if !selectedDeviceGroup.isEmpty && !availableDeviceGroups.contains(selectedDeviceGroup) {
            selectedDeviceGroup = ""
        }

        // Opportunistically learn LAN MAC addresses via ARP for Wake-on-LAN later.
        let lanIPsToLearn = discoveredDevices.filter { $0.isOnline && $0.source == "lan" && $0.machine.macAddress.isEmpty }.map { ($0.host, $0.port, $0.name) }
        if !lanIPsToLearn.isEmpty {
            Task.detached(priority: .background) { [weak self] in
                for (ip, port, name) in lanIPsToLearn {
                    if let mac = WakeOnLAN.lookupARP(ip: ip) {
                        await MainActor.run {
                            self?.recordLearnedMAC(mac, forHost: ip, port: port, name: name)
                        }
                    }
                }
            }
        }
    }

    private func recordLearnedMAC(_ mac: String, forHost host: String, port: UInt16, name: String) {
        if let idx = machines.firstIndex(where: { $0.host == host && $0.port == port }) {
            if machines[idx].macAddress.isEmpty {
                machines[idx].macAddress = mac
                HostEnvironment.saveMachines(machines)
                rebuildDiscoveredList()
            }
        } else if let idx = discoveredDevices.firstIndex(where: { $0.host == host && $0.port == port }) {
            discoveredDevices[idx].machine.macAddress = mac
        }
    }

    var availableDeviceGroups: [String] {
        let groups = Set(discoveredDevices.map { $0.machine.group.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        return groups.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    var filteredDiscoveredDevices: [DiscoveredHostEntry] {
        let g = selectedDeviceGroup.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !g.isEmpty else { return discoveredDevices }
        if g == "__favorites__" {
            return discoveredDevices.filter { $0.machine.isFavorite }
        }
        return discoveredDevices.filter { $0.machine.group.caseInsensitiveCompare(g) == .orderedSame }
    }

    func toggleFavorite(for entry: DiscoveredHostEntry) {
        var m = entry.machine
        m.isFavorite.toggle()
        updateMachine(m)
    }

    func wakeDevice(_ machine: MachineRecord) {
        guard !machine.macAddress.isEmpty else {
            errorBanner = L10n.t("No MAC address saved for \(machine.name). Add it in Edit Device first.", "未保存「\(machine.name)」的 MAC 地址，请先在编辑设备中填写。")
            return
        }
        switch WakeOnLAN.wake(macAddress: machine.macAddress, targetIP: machine.host) {
        case .success:
            showToast(L10n.t("Sent Wake-on-LAN packet to \(machine.name) (\(machine.macAddress))", "已向 \(machine.name) (\(machine.macAddress)) 发送局域网唤醒包"))
            appendLog(L10n.t("Sent WoL Magic Packet to \(machine.name) [\(machine.macAddress)]", "已发送 WoL 魔术包至 \(machine.name) [\(machine.macAddress)]"))
        case .failure(let err):
            errorBanner = err.message
        }
    }

    func addMachine(name: String, host: String, port: UInt16, pin: String, notes: String, macAddress: String = "", group: String = "", alternateHosts: [String] = [], isFavorite: Bool = false, autoUnlockOnConnect: Bool = false) {
        let rec = MachineRecord(
            id: UUID().uuidString,
            name: name.isEmpty ? host : name,
            host: host.trimmingCharacters(in: .whitespacesAndNewlines),
            port: port,
            pin: pin,
            notes: notes,
            lastConnectedAt: nil,
            alternateHosts: alternateHosts,
            macAddress: macAddress.trimmingCharacters(in: .whitespacesAndNewlines),
            group: group.trimmingCharacters(in: .whitespacesAndNewlines),
            isFavorite: isFavorite,
            autoUnlockOnConnect: autoUnlockOnConnect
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
        for s in sessions.values where s.machine.id == updated.id || (s.machine.host == updated.host && s.machine.port == updated.port) {
            s.autoUnlockOnConnect = updated.autoUnlockOnConnect
            s.hasSavedUnlockPassword = UnlockCredentialStore.hasCredential(forKey: UnlockCredentialStore.accountKey(for: updated))
        }
        rebuildDiscoveredList()
        Task { await probeAllMachines() }
    }

    func removeMachine(_ rec: MachineRecord) {
        UnlockCredentialStore.deleteCredential(forKey: UnlockCredentialStore.accountKey(for: rec))
        machines.removeAll { $0.id == rec.id }
        probeResults.removeValue(forKey: rec.id)
        HostEnvironment.saveMachines(machines)
        rebuildDiscoveredList()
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
        switch bridge.startHost(port: hostPort, udpPort: hostUDPPort, pin: hostPin) {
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
            if hostUDPPort > 0 {
                appendLog(L10n.t("Host service listening on TCP :\(actualPort), UDP :\(hostUDPPort)", "被控服务已启动，监听 TCP :\(actualPort) / UDP :\(hostUDPPort)"))
            } else {
                appendLog(L10n.t("Host service listening on TCP :\(actualPort) (UDP auto)", "被控服务已启动，监听 TCP :\(actualPort)（UDP 随机）"))
            }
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
        captureRecoveryTask?.cancel()
        captureRecoveryTask = nil
        captureAutoRecoveryTimestamps.removeAll()
        deferredAutoLockTask?.cancel()
        deferredAutoLockTask = nil
        deferAutoLockForClientUpdate = false
        powerAssertions.setLockScreenKeepAwake(false)
        matchResolutionTask?.cancel()
        matchResolutionTask = nil
        resetDynamicScale()
        if let pending = pendingApprovalReply {
            pendingApprovalReply = nil
            incomingSessionApproval = nil
            pending("deny")
        }
        if hostConnectedAtEpoch > 0 {
            let now = UInt64(Date().timeIntervalSince1970)
            let dur = now >= hostConnectedAtEpoch ? (now - hostConnectedAtEpoch) : 0
            ConnectionAuditStore.shared.append(ConnectionAuditRecord(
                peerName: connectedHostPeerName.isEmpty ? "Remote Mac" : connectedHostPeerName,
                direction: "incoming",
                pathType: "TailLink",
                startedAt: hostConnectedAtEpoch,
                durationSeconds: dur
            ))
            auditRecords = ConnectionAuditStore.shared.allRecords()
            hostConnectedAtEpoch = 0
        }
        cursorMonitor.stop()
        clipboardSync.stop()
        audioPlayer.stop()
        lanDiscovery.stopAdvertising()
        privacyShield.hide()
        hostPrivacyActive = false
        hostInputBlocker.stop()
        hostInputLocked = false
        annotationOverlay.hide()
        capture.setBackgroundIdle(false)
        hostControlBar.hide()
        screenUnlocker.stopMonitoring()
        connectedHostPeerName = ""
        hostSessionViewOnly = (hostAccessPolicy == .viewOnly)
        if virtualDisplay.isActive {
            virtualDisplay.destroy()
            capture.invalidateContentCache()
            Task { await refreshLocalDisplays() }
        }
        speakerMute.restore()
        injector.releaseAll()
        hostSessionGen &+= 1
        Task { await capture.stop() }
        let enc = encoder
        Task.detached(priority: .userInitiated) { enc.invalidate() }
        bridge.stopHost()
        isHosting = false
        isHostRoleActive = false
        sessionState = "idle"
        updatePowerAssertions()
    }

    func toggleHostPrivacyShield() {
        setHostProtection(privacy: !hostPrivacyActive)
    }

    private func releaseHostProtection() {
        guard hostInputLocked || hostPrivacyActive else { return }
        setHostProtection(privacy: false, locked: false)
    }

    private func setHostProtection(privacy: Bool? = nil, locked: Bool? = nil) {
        let shield = privacy ?? hostPrivacyActive
        let block = locked ?? hostInputLocked
        let accepted = hostInputBlocker.configure(blocking: block, privacy: shield)
        if accepted {
            if hostPrivacyActive != shield { privacyShield.setActive(shield) }
            hostPrivacyActive = shield
            hostInputLocked = block
            syncHostControlBar()
            if locked != nil {
                appendLog(block
                    ? L10n.t("Local input locked. Press Esc twice to unlock.", "已锁定本机键鼠，双击 Esc 可紧急解锁。")
                    : L10n.t("Local input unlocked", "本机键鼠已解锁"))
            }
        } else {
            errorBanner = L10n.t("Grant Accessibility to enable the emergency shortcut.", "请授予辅助功能权限以启用紧急退出快捷键。")
        }
        // Report actual state even if the request was refused.
        if privacy != nil, let json = encodeControlJSON(["type": "privacy_state", "enabled": hostPrivacyActive, "denied": !accepted]) {
            bridge.sendControlJSON(json)
        }
        if locked != nil, let json = encodeControlJSON(["type": "host_input_lock_state", "enabled": hostInputLocked, "denied": !accepted]) {
            bridge.sendControlJSON(json)
        }
    }

    func toggleHostViewOnly() {
        hostSessionViewOnly.toggle()
        if hostSessionViewOnly {
            injector.releaseAll()
        }
        syncHostControlBar()
        if let json = encodeControlJSON(["type": "host_policy", "view_only": hostSessionViewOnly]) {
            bridge.sendControlJSON(json)
        }
        appendLog(hostSessionViewOnly
            ? L10n.t("Host switched session to View-Only", "已将当前被控会话切换为仅限观看（只读）")
            : L10n.t("Host resumed remote input control", "已恢复当前被控会话的键鼠控制"))
    }

    func respondToIncomingSessionApproval(_ decision: SessionApprovalDecision) {
        incomingSessionApproval = nil
        let reply = pendingApprovalReply
        pendingApprovalReply = nil
        switch decision {
        case .allowFull: reply?("allow")
        case .allowViewOnly: reply?("view_only")
        case .deny: reply?("deny")
        }
    }

    func toggleHostInputLock() {
        setHostProtection(locked: !hostInputLocked)
    }

    func sendHostChatReply(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isHosting, sessionState == "connected" else { return }
        let sender = localInfo.hostname
        hostChatMessages.append(ChatMessageItem(sender: sender, text: trimmed, isLocal: true, timestamp: Date()))
        if let json = encodeControlJSON(["type": "chat_msg", "sender": sender, "text": trimmed]) {
            bridge.sendControlJSON(json)
        }
    }

    func clearAuditRecords() {
        ConnectionAuditStore.shared.clear()
        auditRecords = []
    }

    func addCustomMacro(title: String, keyCode: UInt16, modifiersRaw: UInt, displayCombo: String) {
        let m = CustomShortcutMacro(title: title, keyCode: keyCode, modifiersRaw: modifiersRaw, displayCombo: displayCombo)
        customMacros.append(m)
    }

    func removeCustomMacro(_ macro: CustomShortcutMacro) {
        customMacros.removeAll { $0.id == macro.id }
    }

    private func syncHostControlBar() {
        guard isHosting && sessionState == "connected" && showHostControlBar && devHostPort == nil && benchScene == nil else {
            hostControlBar.hide()
            return
        }
        let name = connectedHostPeerName.isEmpty ? L10n.t("Remote Mac", "远端 Mac") : connectedHostPeerName
        hostControlBar.show(peerName: name, viewOnly: hostSessionViewOnly, privacyActive: hostPrivacyActive, inputLocked: hostInputLocked)
    }

    func pickDownloadDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.t("Choose Folder", "选择接收目录")
        if panel.runModal() == .OK, let url = panel.url {
            updateDownloadDir(url.path)
            showToast(L10n.t("Download folder updated", "文件接收目录已更新"))
        }
    }

    func disconnectHostPeer() {
        guard isHostRoleActive else { return }
        bridge.sendControlJSON("{\"type\":\"bye\"}")
        captureTask?.cancel()
        captureRecoveryTask?.cancel()
        captureRecoveryTask = nil
        captureAutoRecoveryTimestamps.removeAll()
        powerAssertions.setLockScreenKeepAwake(false)
        matchResolutionTask?.cancel()
        matchResolutionTask = nil
        resetDynamicScale()
        if hostConnectedAtEpoch > 0 {
            let now = UInt64(Date().timeIntervalSince1970)
            let dur = now >= hostConnectedAtEpoch ? (now - hostConnectedAtEpoch) : 0
            ConnectionAuditStore.shared.append(ConnectionAuditRecord(
                peerName: connectedHostPeerName.isEmpty ? "Remote Mac" : connectedHostPeerName,
                direction: "incoming",
                pathType: "TailLink",
                startedAt: hostConnectedAtEpoch,
                durationSeconds: dur
            ))
            auditRecords = ConnectionAuditStore.shared.allRecords()
            hostConnectedAtEpoch = 0
        }
        cursorMonitor.stop()
        clipboardSync.stop()
        audioPlayer.stop()
        privacyShield.hide()
        hostPrivacyActive = false
        hostInputBlocker.stop()
        hostInputLocked = false
        annotationOverlay.hide()
        capture.setBackgroundIdle(false)
        hostControlBar.hide()
        connectedHostPeerName = ""
        hostSessionViewOnly = (hostAccessPolicy == .viewOnly)
        if virtualDisplay.isActive {
            virtualDisplay.destroy()
            capture.invalidateContentCache()
            Task { await refreshLocalDisplays() }
        }
        speakerMute.restore()
        injector.releaseAll()
        Task { await capture.stop() }
        let enc = encoder
        Task.detached(priority: .userInitiated) { enc.invalidate() }
        bridge.disconnect()
        sessionState = isHosting ? "listening" : "idle"
        sessionMessage = L10n.t("Disconnected", "已断开远端连接")
        updatePowerAssertions()
        appendLog(L10n.t("Disconnected remote control session", "已主动断开远端控制连接"))
    }

    private func resetDynamicScale(endingSession: Bool = true) {
        hostConfigTask?.cancel()
        hostConfigTask = nil
        if endingSession {
            activeHostQuality = nil
            bridge.setQuality(qualityConfig)
        }
        dynamicScale = 1.0
        lastDynamicScaleNs = 0
        pendingDynamicScale = nil
        pendingDynamicScaleSinceNs = 0
        AudioAACELDEncoder.shared.reset()
    }

    private func evaluateDynamicResolution(update: BitrateUpdate) {
        guard isHostRoleActive, sessionState == "connected", hostQuality.preset == .auto else { return }
        let targetMbps = update.targetBitrateMbps
        let healthyLAN = update.rttMs > 0 && update.rttMs < 8.0 && update.lossPct < 1.0
        // Protect native Retina sharpness on healthy LAN and during normal scrolling/browsing;
        // only downscale under sustained severe bandwidth starvation (< 7.5 Mbps) and require
        // continuous persistence so transient jitter never causes resolution ping-pong.
        let desiredScale: Double
        if healthyLAN {
            desiredScale = 1.0
        } else if targetMbps < 4.0 {
            desiredScale = 0.60
        } else if targetMbps < 7.5 {
            desiredScale = 0.80
        } else if targetMbps >= 11.5 {
            desiredScale = 1.0
        } else {
            pendingDynamicScale = nil
            pendingDynamicScaleSinceNs = 0
            return
        }
        if abs(desiredScale - dynamicScale) <= 0.01 {
            pendingDynamicScale = nil
            pendingDynamicScaleSinceNs = 0
            return
        }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let isDowngrade = desiredScale < dynamicScale
        let holdNs: UInt64 = isDowngrade ? 3_000_000_000 : 2_500_000_000
        if pendingDynamicScale != desiredScale {
            pendingDynamicScale = desiredScale
            pendingDynamicScaleSinceNs = nowNs
            return
        }
        if nowNs &- pendingDynamicScaleSinceNs < holdNs {
            return
        }
        if lastDynamicScaleNs != 0 && nowNs &- lastDynamicScaleNs < holdNs {
            return
        }
        dynamicScale = desiredScale
        lastDynamicScaleNs = nowNs
        pendingDynamicScale = nil
        pendingDynamicScaleSinceNs = 0

        updateHostCapture(targetMbps: targetMbps)
    }

    // Serialize ScreenCaptureKit changes; a cursor toggle and a bitrate change
    // must use the same session config, even while startCapture is suspended.
    private func updateHostCapture(targetMbps: Double? = nil) {
        guard isHostRoleActive, sessionState == "connected" else { return }
        let previous = hostConfigTask
        previous?.cancel()
        let startup = captureTask
        hostConfigTask = Task { [weak self] in
            await previous?.value
            await startup?.value
            guard let self, !Task.isCancelled, self.isHostRoleActive, self.sessionState == "connected" else { return }
            let cfg = self.effectiveHostQuality
            let use444 = cfg.prefer444 && self.codecStatus.supports444
            let use10 = cfg.prefer10bit && self.codecStatus.supports10Bit
            if let dims = await self.capture.updateConfig(config: cfg, use10Bit: use10, use444: use444, showsCursor: !self.hostHideCursor) {
                guard !Task.isCancelled, self.isHostRoleActive, self.sessionState == "connected" else { return }
                let enc = self.encoder
                let recreated = await Task.detached(priority: .userInitiated) {
                    enc.configure(width: dims.width, height: dims.height, config: cfg, captureFPS: dims.fps)
                }.value
                guard !Task.isCancelled, self.isHostRoleActive, self.sessionState == "connected" else { return }
                if recreated {
                    self.encoder.requestKeyframe()
                    self.capture.resubmitLatestFrameIfIdle()
                }
                guard let targetMbps else { return }
                let pct = Int((cfg.scale * 100).rounded())
                self.appendLog(L10n.t(
                    "Auto resolution ladder -> \(pct)% (\(dims.width)×\(dims.height) @ \(String(format: "%.1f", targetMbps)) Mbps)",
                    "自适应分辨率档位 -> \(pct)% (\(dims.width)×\(dims.height) @ \(String(format: "%.1f", targetMbps)) Mbps)"
                ))
            }
        }
    }

    private func prewarmHostPipeline() {
        prewarmTask?.cancel()
        let displayID = hostActiveDisplayID
        let cfg = qualityConfig
        let targetWID = benchWindowID
        prewarmTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.sessionState != "connected" else { return }
            if let dims = await self.capture.prewarm(displayID: displayID, config: cfg, targetWindowID: targetWID) {
                guard !Task.isCancelled, self.isHostRoleActive, self.sessionState != "connected" else { return }
                let enc = self.encoder
                await Task.detached(priority: .userInitiated) {
                    enc.prewarm(width: dims.width, height: dims.height, config: cfg, captureFPS: dims.fps)
                }.value
            }
        }
    }

    private func startHostCaptureIfNeeded(preferInPlaceSwitch: Bool = false) {
        prewarmTask?.cancel()
        prewarmTask = nil
        let previousCapture = captureTask
        previousCapture?.cancel()
        resetDynamicScale(endingSession: false)
        if let initOpts = pendingHostInitialOptions.take() {
            activeHostQuality = initOpts.quality
            bridge.setQuality(initOpts.quality ?? qualityConfig)
            if let hide = initOpts.hideCursor {
                hostHideCursor = hide
            }
        }
        let cfg = effectiveHostQuality
        let hideCursor = hostHideCursor
        let gen = hostSessionGen
        let tConnect = tailDeskUptimeNs()
        captureTask = Task {
            await previousCapture?.value
            guard !Task.isCancelled, self.hostSessionGen == gen, isHostRoleActive, sessionState == "connected" else { return }
            do {
                await waitForDisplayWakeIfAsleep(targetDisplayID: hostActiveDisplayID, gen: gen)
                guard !Task.isCancelled, self.hostSessionGen == gen, isHostRoleActive, sessionState == "connected" else { return }
                await refreshLocalDisplays()
                if hostDisplays.isEmpty && headlessVirtualDisplay && VirtualDisplayManager.isSupported {
                    if let vid = virtualDisplay.createOrUpdate(logicalWidth: 1920, logicalHeight: 1200, hiDPI: true, refreshRate: 60.0) {
                        hostActiveDisplayID = vid
                        await waitForVirtualDisplayReady(displayID: vid, expectedLogicalWidth: 1920, expectedLogicalHeight: 1200, expectedHiDPI: true)
                        appendLog(L10n.t("Created headless virtual display (\(vid))", "无头模式已自动创建虚拟显示器 (\(vid))"))
                    }
                }
                guard !Task.isCancelled, self.hostSessionGen == gen, isHostRoleActive, sessionState == "connected" else { return }
                let currentDisplayID = hostActiveDisplayID
                let targetDisplayID = hostDisplays.contains(where: { $0.id == currentDisplayID }) ? currentDisplayID : (hostDisplays.first?.id ?? currentDisplayID)
                hostActiveDisplayID = targetDisplayID
                let use444 = cfg.prefer444 && codecStatus.supports444
                let use10 = cfg.prefer10bit && codecStatus.supports10Bit

                // Pre-configure HEVCEncoder off MainActor BEFORE SCStream starts so the
                // very first frame(s) emitted on a static display never race with AVE rebuild.
                var preconfiguredDims: (width: Int32, height: Int32, fps: UInt32)?
                if benchWindowID == nil,
                   let expected = ScreenCaptureEngine.expectedDimensions(displayID: targetDisplayID, config: cfg) {
                    let enc = encoder
                    _ = await Task.detached(priority: .userInitiated) {
                        enc.configure(width: expected.width, height: expected.height, config: cfg, captureFPS: expected.fps)
                    }.value
                    preconfiguredDims = expected
                }
                guard !Task.isCancelled, self.hostSessionGen == gen, isHostRoleActive, sessionState == "connected" else { return }
                encoder.requestKeyframe()
                let dims: (width: Int32, height: Int32, fps: UInt32)
                if preferInPlaceSwitch, benchWindowID == nil,
                   let fastDims = await capture.switchDisplayInPlace(
                       displayID: targetDisplayID,
                       config: cfg,
                       use10Bit: use10,
                       use444: use444,
                       showsCursor: !hideCursor,
                       capturesAudio: true
                   ) {
                    dims = fastDims
                } else {
                    dims = try await capture.start(
                        displayID: targetDisplayID,
                        config: cfg,
                        use10Bit: use10,
                        use444: use444,
                        showsCursor: !hideCursor,
                        capturesAudio: benchWindowID == nil,
                        targetWindowID: benchWindowID
                    )
                }
                guard !Task.isCancelled, self.hostSessionGen == gen, isHostRoleActive, sessionState == "connected" else {
                    await capture.stop()
                    return
                }
                injector.activeDisplayID = targetDisplayID
                var recreated = false
                if preconfiguredDims?.width != dims.width || preconfiguredDims?.height != dims.height || preconfiguredDims?.fps != dims.fps {
                    let enc = encoder
                    recreated = await Task.detached(priority: .userInitiated) {
                        enc.configure(width: dims.width, height: dims.height, config: cfg, captureFPS: dims.fps)
                    }.value
                }
                guard !Task.isCancelled, self.hostSessionGen == gen, isHostRoleActive, sessionState == "connected" else {
                    await capture.stop()
                    return
                }
                encoder.requestKeyframe()
                capture.resubmitLatestFrameIfIdle()
                if ProcessInfo.processInfo.environment["TAILDESK_STAGE_TIMING"] == "1" {
                    let ms = Double(tailDeskUptimeNs() - tConnect) / 1e6
                    FileHandle.standardError.write(Data(String(format: "[startup] host_capture_ready=%.1fms (recreated=%@)\n", ms, recreated ? "yes" : "no").utf8))
                }
                let modeLabel = cfg.hidpi ? "HiDPI" : "1x"
                let fmtLabel = use444 ? (use10 ? "10-bit 4:4:4" : "8-bit 4:4:4") : (use10 ? "10-bit P010" : "8-bit NV12")
                appendLog(L10n.t("Capturing display \(targetDisplayID) (\(dims.width)×\(dims.height) \(modeLabel), \(fmtLabel), stereo audio)", "开始采集显示器 \(targetDisplayID) (\(dims.width)×\(dims.height) \(modeLabel), \(fmtLabel), 立体声音频)"))
                if screenCaptureTCCFailed {
                    screenCaptureTCCFailed = false
                    hasScreenPermission = true
                    errorBanner = nil
                }
                sendHostCaptureError(code: "resolved", message: "")
                sendDisplaysToClient()
            } catch {
                if ScreenCaptureEngine.isScreenCapturePermissionError(error) {
                    handleHostScreenPermissionDenied(rawDetail: error.localizedDescription)
                } else if ScreenCaptureEngine.isTransientDisplayWakeError(error),
                          scheduleHostCaptureAutoRecovery(reason: error.localizedDescription) {
                    return
                } else {
                    let msg = L10n.t("Failed to start capture: \(error.localizedDescription)", "屏幕采集启动失败: \(error.localizedDescription)")
                    errorBanner = msg
                    appendLog(msg)
                    sendHostCaptureError(code: "capture_failed", message: msg)
                }
            }
        }
    }

    func switchHostDisplay(to displayID: UInt32, forceRestart: Bool = false) {
        let sameDisplay = (hostActiveDisplayID == displayID)
        hostActiveDisplayID = displayID
        injector.activeDisplayID = displayID
        if isHosting && sessionState == "connected" {
            if sameDisplay && !forceRestart && captureTask != nil {
                encoder.requestKeyframe()
                capture.resubmitLatestFrameIfIdle()
            } else {
                startHostCaptureIfNeeded(preferInPlaceSwitch: !forceRestart)
            }
        }
    }

    private func waitForVirtualDisplayReady(
        displayID: CGDirectDisplayID,
        expectedLogicalWidth: UInt32,
        expectedLogicalHeight: UInt32,
        expectedHiDPI: Bool
    ) async {
        capture.invalidateContentCache()
        let expectedScale = expectedHiDPI ? 2.0 : 1.0
        for _ in 0..<15 {
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard !Task.isCancelled else { return }
            await refreshLocalDisplays()
            if let disp = hostDisplays.first(where: { $0.id == displayID }),
               disp.width > 0, disp.height > 0 {
                let logicalW = UInt32((Double(disp.width) / max(1.0, disp.backingScale)).rounded())
                let logicalH = UInt32((Double(disp.height) / max(1.0, disp.backingScale)).rounded())
                let sizeMatches = abs(Int(logicalW) - Int(expectedLogicalWidth)) <= 4 &&
                                  abs(Int(logicalH) - Int(expectedLogicalHeight)) <= 4
                let scaleMatches = abs(disp.backingScale - expectedScale) < 0.25
                if sizeMatches && scaleMatches {
                    capture.invalidateContentCache()
                    return
                }
            }
        }
        capture.invalidateContentCache()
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
            let hostPID = ProcessInfo.processInfo.environment["TAILDESK_BENCH_HOST_PID"].flatMap(Int32.init)
            var hostLoad = hostPID.flatMap { BenchProcessLoad(pid: $0) }
            var clientLoad = BenchProcessLoad(pid: getpid())
            let startTraffic = session.sessionTraffic
            let freshCollector = BenchMetricsCollector()
            session.frameRelay.measure(with: freshCollector)
            let clock = ContinuousClock()
            let end = clock.now + .seconds(duration)
            while clock.now < end {
                try? await clock.sleep(until: min(end, clock.now + .milliseconds(250)))
                clientLoad?.sample()
                hostLoad?.sample()
                if Task.isCancelled { break }
            }
            session.frameRelay.measure(with: nil)
            // Freeze the measurement interval before closing the window.
            var summary = freshCollector.summaryDict(startTraffic: startTraffic, endTraffic: session.sessionTraffic,
                                                     client: clientLoad, host: hostLoad,
                                                     stagesPath: ProcessInfo.processInfo.environment["TAILDESK_BENCH_STAGES"])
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
        refreshSystemServiceStatus()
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

    func bringMainWindowToFront() {
        NSApp.activate(ignoringOtherApps: true)
        if let mainWin = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" || $0.title == "TailDesk" }) {
            mainWin.makeKeyAndOrderFront(nil)
        } else {
            NotificationCenter.default.post(name: .tailDeskOpenMainWindow, object: nil)
        }
    }

    func enqueueSessionOpen(_ sessionID: String) {
        let req = SessionOpenRequest(sessionID: sessionID)
        if sessionOpenRequest == nil {
            sessionOpenRequest = req
        } else {
            pendingSessionOpenQueue.append(req)
        }
    }

    func consumeSessionOpenRequest() {
        if let next = pendingSessionOpenQueue.first {
            pendingSessionOpenQueue.removeFirst()
            sessionOpenRequest = next
        } else {
            sessionOpenRequest = nil
        }
    }

    func requestConnect(to entry: DiscoveredHostEntry) {
        if sessions[entry.id] != nil {
            enqueueSessionOpen(entry.id)
            return
        }
        connectingHostKeys.insert(entry.id)
        connectingHostKey = entry.id
        openRemoteSession(for: entry.machine, sessionID: entry.id)
    }

    func requestConnect(to machine: MachineRecord) {
        let sid = "\(machine.host):\(machine.port)"
        if sessions[sid] != nil {
            enqueueSessionOpen(sid)
            return
        }
        connectingHostKeys.insert(sid)
        connectingHostKey = sid
        openRemoteSession(for: machine, sessionID: sid)
    }

    func openRemoteSession(
        for machine: MachineRecord,
        sessionID: String? = nil,
        forceTakeover: Bool = false,
        initialDisplayID: UInt32? = nil
    ) {
        let sid = sessionID ?? "\(machine.host):\(machine.port)"
        if sessions[sid] != nil {
            connectingHostKeys.remove(sid)
            connectingHostKey = connectingHostKeys.first
            enqueueSessionOpen(sid)
            return
        }
        connectingHostKeys.insert(sid)
        connectingHostKey = sid
        errorBanner = nil
        if let idx = machines.firstIndex(where: { $0.id == machine.id }) {
            machines[idx].lastConnectedAt = UInt64(Date().timeIntervalSince1970)
            HostEnvironment.saveMachines(machines)
        }

        // Pin only the dev-host launched by this benchmark. No network-reported
        // identity is trusted, and the user's persistent trust store is untouched.
        let trustStore: TrustedPeerStore
        if let target = benchConnectTarget, target.host == "127.0.0.1", machine.host == target.host,
           machine.port == target.port, sid == "bench-\(target.port)",
           let key = ProcessInfo.processInfo.environment["TAILDESK_BENCH_HOST_PUBLIC_KEY"],
           Data(base64Encoded: key)?.count == 32 {
            trustStore = TrustedPeerStore(storageKey: nil)
            _ = trustStore.trust(name: machine.name, pubKeyB64: key, viaTailscale: false)
        } else {
            trustStore = .shared
        }
        let session = RemoteSession(
            id: sid,
            trustStore: trustStore,
            machine: machine,
            deviceID: deviceID,
            downloadDir: downloadDir,
            initialQuality: qualityConfig,
            localCursorEnabled: localCursorEnabled,
            clipboardSyncEnabled: clipboardSyncEnabled,
            audioEnabled: audioEnabled,
            sharpnessLevel: sharpnessLevel,
            modifierRemap: modifierRemap,
            preferTabbedWindows: preferTabbedWindows,
            customMacros: customMacros,
            initialDisplayID: initialDisplayID
        )
        session.onLog = { [weak self] line in
            self?.appendLog(line)
        }
        session.onFileEvent = { [weak self] sid, json in
            self?.handleFileEventJSON(json, sessionID: sid, peerName: machine.name)
        }
        session.onFileResumeReady = { [weak self] sid, tid, offset in
            self?.recordConfirmedResumeOffset(sessionID: sid, transferID: tid, offset: offset)
        }
        session.onDisconnectedByPeer = { [weak self] name in
            self?.showToast(L10n.t("\(name) ended the session", "对方「\(name)」已断开连接"))
        }
        session.onPersistDevicePrefs = { [weak self] updated in
            self?.persistPerDevicePreferences(updated)
        }
        session.onThumbnailUpdated = { [weak self] in
            self?.thumbnailRevision += 1
        }
        session.onClosed = { [weak self] closedID in
            guard let self else { return }
            self.sessions.removeValue(forKey: closedID)
            self.connectingHostKeys.remove(closedID)
            self.connectingHostKey = self.connectingHostKeys.first
            self.isViewingRemote = !self.sessions.isEmpty
            self.auditRecords = ConnectionAuditStore.shared.allRecords()
        }

        sessions[sid] = session
        isViewingRemote = true

        Task { @MainActor [weak self] in
            let res = await session.connect(forceTakeover: forceTakeover)
            guard let self else { return }
            self.connectingHostKeys.remove(sid)
            self.connectingHostKey = self.connectingHostKeys.first
            switch res {
            case .success:
                guard self.sessions[sid] === session, !session.isClosed else { return }
                if self.benchConnectTarget == nil {
                    self.enqueueSessionOpen(sid)
                }
            case .failure(let err):
                self.sessions.removeValue(forKey: sid)
                self.isViewingRemote = !self.sessions.isEmpty
                if err.message == "PAIRING_REQUIRED" {
                    self.pairingMachine = machine
                } else if err.message.hasPrefix("SESSION_BUSY:") {
                    let peer = String(err.message.dropFirst("SESSION_BUSY:".count))
                    self.takeoverPrompt = TakeoverPrompt(machine: machine, sessionID: sid, activePeerName: peer)
                } else if !session.isClosed {
                    self.errorBanner = L10n.t("Failed to connect to \(machine.name): \(err)", "连接 \(machine.name) 失败: \(err)")
                }
            }
        }
    }

    func confirmTakeover(_ prompt: TakeoverPrompt) {
        takeoverPrompt = nil
        openRemoteSession(for: prompt.machine, sessionID: prompt.sessionID, forceTakeover: true)
    }

    private func persistPerDevicePreferences(_ updated: MachineRecord) {
        if let idx = machines.firstIndex(where: { $0.id == updated.id || ($0.host == updated.host && $0.port == updated.port) }) {
            machines[idx].preferredQuality = updated.preferredQuality
            machines[idx].preferredAudio = updated.preferredAudio
            machines[idx].preferredCaptureShortcuts = updated.preferredCaptureShortcuts
            machines[idx].preferredDisplayID = updated.preferredDisplayID
            machines[idx].matchClientResolution = updated.matchClientResolution
            machines[idx].preferredVirtualPreset = updated.preferredVirtualPreset
            machines[idx].autoUnlockOnConnect = updated.autoUnlockOnConnect
            HostEnvironment.saveMachines(machines)
        }
    }

    func closeSession(id: String) {
        guard let s = sessions.removeValue(forKey: id) else { return }
        s.disconnect()
        // The per-window bridge may disappear before its queued callbacks run.
        for index in transfers.indices where transfers[index].sessionID == id && !transfers[index].completed {
            transfers[index].completed = true
            transfers[index].speedMbps = 0
            transfers[index].error = L10n.t("Disconnected", "连接已断开")
        }
        isViewingRemote = !sessions.isEmpty
    }

    func disconnectAllSessions() {
        for id in Array(sessions.keys) { closeSession(id: id) }
    }

    /// Unified live diagnostics across either active client session(s) or active host session.
    var diagnosticStats: SessionStats {
        if let active = sessions.values.first(where: { $0.isConnected }) ?? sessions.values.first {
            return active.stats
        }
        return stats
    }

    var diagnosticDecodeMs: Double {
        if let active = sessions.values.first(where: { $0.isConnected }) ?? sessions.values.first {
            return active.decodeMs
        }
        return decodeMs
    }

    var diagnosticRenderFps: Double {
        if let active = sessions.values.first(where: { $0.isConnected }) ?? sessions.values.first {
            return active.renderFps
        }
        return renderFps
    }

    func updateDownloadDir(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        downloadDir = trimmed
        try? FileManager.default.createDirectory(atPath: trimmed, withIntermediateDirectories: true)
        bridge.setDownloadDir(path: trimmed)
        for s in sessions.values {
            s.updateDownloadDir(trimmed)
        }
        savePreferences()
    }

    func applyQualityPreset(_ preset: QualityPreset) {
        let cfg = preset.defaultConfig()
        applyQualityConfig(cfg)
    }

    /// Applies an incoming client's `quality_config` strictly to the host's active stream
    /// without mutating local UserDefaults or cascading into outgoing viewer sessions.
    private func applyIncomingHostQualityConfig(_ cfg: QualityConfig) {
        activeHostQuality = cfg
        dynamicScale = 1.0
        lastDynamicScaleNs = 0
        pendingDynamicScale = nil
        pendingDynamicScaleSinceNs = 0
        bridge.setQuality(cfg)
        updateHostCapture()
    }

    func applyQualityConfig(_ cfg: QualityConfig) {
        qualityConfig = cfg
        frameRelay.setWiFiPacing(cfg.wifiPacing)
        savePreferences()
        if isHostRoleActive && sessionState == "connected" {
            applyIncomingHostQualityConfig(cfg)
        } else {
            bridge.setQuality(cfg)
        }
        for session in sessions.values where session.isConnected {
            session.applyQualityConfig(cfg)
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

    func toggle444Color() {
        var cfg = qualityConfig
        cfg.prefer444.toggle()
        applyQualityConfig(cfg)
        showToast(cfg.prefer444
                  ? L10n.t("4:4:4 chroma enabled (higher text sharpness, ~2ms extra latency)", "已开启 YUV 4:4:4（文字更锐利，约增加 2ms 延迟）")
                  : L10n.t("Switched to 4:2:0 chroma", "已切换为 YUV 4:2:0"))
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
        guard isHostRoleActive, sessionState == "connected", !hostSessionViewOnly else {
            errorBanner = L10n.t("File transfer requires an active control session", "请在可控制的会话中发送文件")
            return
        }
        let count = urls.filter { bridge.sendFile(path: $0.path) }.count
        if count > 0 {
            showToast(L10n.t("Sending \(count) item(s)…", "正在发送 \(count) 个项目…"))
        }
    }

    // MARK: - Active File Transfer Routing (Multi-Session + Host)

    var activeTransferTargets: [(id: String, label: String)] {
        var list: [(id: String, label: String)] = []
        for s in sessions.values.sorted(by: { $0.machine.name.localizedCaseInsensitiveCompare($1.machine.name) == .orderedAscending }) {
            if s.isConnected || s.stats.filesOpen {
                list.append((id: s.id, label: s.machine.name))
            }
        }
        if isHosting && sessionState == "connected" && stats.filesOpen {
            list.append((id: "__host__", label: L10n.t("Connected Peer (Host)", "已连入的主控端（被控）")))
        }
        return list
    }

    var canTransferFiles: Bool {
        !activeTransferTargets.isEmpty
    }

    var selectedTransferTargetID: String = ""

    func resolvedTransferTargetID() -> String? {
        let targets = activeTransferTargets
        if let match = targets.first(where: { $0.id == selectedTransferTargetID }) {
            return match.id
        }
        return targets.first?.id
    }

    func sendFilesToSelectedTarget(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard let targetID = resolvedTransferTargetID() else {
            errorBanner = L10n.t("No active connection available for file transfer.", "当前没有可用的已连接会话用于传输文件。")
            return
        }
        if targetID == "__host__" {
            sendFiles(urls)
        } else if let session = sessions[targetID] {
            session.sendFiles(urls)
        }
    }

    func pickAndSendFilesToSelectedTarget() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = L10n.t("Send via TailLink", "通过 TailLink 发送")
        if panel.runModal() == .OK {
            sendFilesToSelectedTarget(panel.urls)
        }
    }

    func cancelFileTransfer(_ item: FileTransferItem) {
        if let sid = item.sessionID {
            if let session = sessions[sid] {
                session.cancelFileTransfer(item.transferID, receiving: item.direction == "receive")
            } else if let idx = transfers.firstIndex(where: { $0.id == item.id }) {
                // Target session already closed — mark locally cancelled so the task never gets stuck.
                transfers[idx].completed = true
                transfers[idx].speedMbps = 0
                transfers[idx].error = L10n.t("Cancelled", "已取消")
            }
        } else {
            if isHostRoleActive && sessionState == "connected" {
                bridge.cancelFile(transferID: item.transferID, receiving: item.direction == "receive")
            } else if let idx = transfers.firstIndex(where: { $0.id == item.id }) {
                transfers[idx].completed = true
                transfers[idx].speedMbps = 0
                transfers[idx].error = L10n.t("Cancelled", "已取消")
            }
        }
        appendLog(L10n.t("Requested cancel for transfer #\(item.transferID)", "已请求取消文件传输 #\(item.transferID)"))
    }

    func cancelAllActiveTransfers() {
        let active = transfers.filter { $0.isActive }
        guard !active.isEmpty else { return }
        for item in active {
            cancelFileTransfer(item)
        }
        showToast(L10n.t("Cancelled \(active.count) active transfer(s)", "已取消 \(active.count) 个进行中的任务"))
    }

    func removeTransferRecord(_ item: FileTransferItem) {
        if item.isActive {
            cancelFileTransfer(item)
        }
        transfers.removeAll { $0.id == item.id }
    }

    func trashFileAndRemoveTransfer(_ item: FileTransferItem) {
        guard item.direction == "receive", let saved = item.savedPath else {
            removeTransferRecord(item)
            return
        }
        let url = URL(fileURLWithPath: saved)
        if FileManager.default.fileExists(atPath: saved) {
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                transfers.removeAll { $0.id == item.id }
                showToast(L10n.t("Moved \"\(item.fileName)\" to Trash", "已将「\(item.fileName)」移到废纸篓"))
            } catch {
                errorBanner = L10n.t("Failed to move file to Trash: \(error.localizedDescription)", "移到废纸篓失败：\(error.localizedDescription)")
            }
        } else {
            transfers.removeAll { $0.id == item.id }
            showToast(L10n.t("Removed transfer record", "已移除传输记录"))
        }
    }

    func clearCompletedTransfers() {
        let count = transfers.filter { $0.isSucceeded }.count
        guard count > 0 else { return }
        transfers.removeAll { $0.isSucceeded }
        showToast(L10n.t("Cleared \(count) completed transfer(s)", "已清理 \(count) 条已完成任务"))
    }

    func clearFailedTransfers() {
        let count = transfers.filter { $0.isFailed }.count
        guard count > 0 else { return }
        transfers.removeAll { $0.isFailed }
        showToast(L10n.t("Cleared \(count) failed transfer(s)", "已清理 \(count) 条失败/已取消任务"))
    }

    func clearAllFinishedTransfers() {
        let count = transfers.filter { $0.completed }.count
        guard count > 0 else { return }
        transfers.removeAll { $0.completed }
        showToast(L10n.t("Cleared \(count) finished transfer(s)", "已清空 \(count) 条历史传输记录"))
    }

    func retryAllFailedTransfers() {
        let failed = transfers.filter { $0.isFailed && $0.direction == "send" && $0.sourcePath != nil }
        guard !failed.isEmpty else { return }
        for item in failed {
            retryFileTransfer(item)
        }
    }

    /// Renames a completed received file on disk (or updates the display label if not locally editable).
    @discardableResult
    func renameTransferFile(_ item: FileTransferItem, to rawName: String) -> Bool {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains(":"), trimmed != ".", trimmed != ".." else {
            errorBanner = L10n.t("Invalid file name.", "文件名不合法（不能包含 / 或 :）。")
            return false
        }
        guard let idx = transfers.firstIndex(where: { $0.id == item.id }) else { return false }

        if item.direction == "receive", let saved = item.savedPath, FileManager.default.fileExists(atPath: saved) {
            let srcURL = URL(fileURLWithPath: saved)
            let dstURL = srcURL.deletingLastPathComponent().appendingPathComponent(trimmed)
            if srcURL.path == dstURL.path { return true }
            if FileManager.default.fileExists(atPath: dstURL.path) {
                errorBanner = L10n.t("A file named \"\(trimmed)\" already exists in this folder.", "该目录下已存在名为「\(trimmed)」的文件。")
                return false
            }
            do {
                try FileManager.default.moveItem(at: srcURL, to: dstURL)
                transfers[idx].fileName = trimmed
                transfers[idx].savedPath = dstURL.path
                showToast(L10n.t("Renamed to \"\(trimmed)\"", "已重命名为「\(trimmed)」"))
                return true
            } catch {
                errorBanner = L10n.t("Rename failed: \(error.localizedDescription)", "重命名失败：\(error.localizedDescription)")
                return false
            }
        } else {
            transfers[idx].fileName = trimmed
            showToast(L10n.t("Updated task name", "已更新任务名称"))
            return true
        }
    }

    /// Moves a completed received file to a user-chosen folder and updates the task's `savedPath`.
    func moveReceivedTransferFile(_ item: FileTransferItem) {
        guard item.direction == "receive", let saved = item.savedPath,
              FileManager.default.fileExists(atPath: saved),
              let idx = transfers.firstIndex(where: { $0.id == item.id }) else {
            errorBanner = L10n.t("Local file no longer exists.", "本地文件已不存在。")
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.t("Move Here", "移动到此处")
        guard panel.runModal() == .OK, let destDir = panel.url else { return }

        let srcURL = URL(fileURLWithPath: saved)
        var dstURL = destDir.appendingPathComponent(srcURL.lastPathComponent)
        if srcURL.path == dstURL.path { return }
        if FileManager.default.fileExists(atPath: dstURL.path) {
            let base = srcURL.deletingPathExtension().lastPathComponent
            let ext = srcURL.pathExtension
            var suffix = 2
            while FileManager.default.fileExists(atPath: dstURL.path) {
                let candidate = ext.isEmpty ? "\(base) (\(suffix))" : "\(base) (\(suffix)).\(ext)"
                dstURL = destDir.appendingPathComponent(candidate)
                suffix += 1
            }
        }
        do {
            try FileManager.default.moveItem(at: srcURL, to: dstURL)
            transfers[idx].savedPath = dstURL.path
            transfers[idx].fileName = dstURL.lastPathComponent
            showToast(L10n.t("Moved to \(destDir.lastPathComponent)", "已移动到「\(destDir.lastPathComponent)」"))
        } catch {
            errorBanner = L10n.t("Move failed: \(error.localizedDescription)", "移动文件失败：\(error.localizedDescription)")
        }
    }

    /// Re-sends a transfer's local file to the currently selected (or specified) connected target.
    func resendTransfer(_ item: FileTransferItem, toTargetID targetID: String? = nil) {
        guard let path = item.localFilePath, FileManager.default.fileExists(atPath: path) else {
            errorBanner = L10n.t("Original file not found on disk.", "找不到本地文件，无法重新发送。")
            return
        }
        let url = URL(fileURLWithPath: path)
        let resolved = targetID ?? resolvedTransferTargetID()
        guard let resolved else {
            errorBanner = L10n.t("Connect to a device before sending.", "请先连接设备后再发送。")
            return
        }
        if resolved == "__host__" {
            sendFiles([url])
        } else if let session = sessions[resolved] {
            session.sendFiles([url])
        }
    }

    func retryFileTransfer(_ item: FileTransferItem) {
        guard item.direction == "send", item.error != nil, let peer = item.filePeer,
              let index = transfers.firstIndex(where: { $0.id == item.id }) else { return }
        guard let src = item.sourcePath, FileManager.default.fileExists(atPath: src) else {
            errorBanner = L10n.t("Original file not found. Please drag and drop again.", "找不到原文件，请重新拖拽发送")
            return
        }
        let started: Bool
        if let sid = item.sessionID {
            started = sessions[sid]?.retryFile(path: src, peer: peer) == true
        } else {
            started = isHostRoleActive && sessionState == "connected" && !hostSessionViewOnly
                && bridge.sendFile(path: src, retryPeer: peer)
        }
        if started {
            transfers.remove(at: index)
        } else {
            errorBanner = L10n.t("Reconnect to the original device with control permission before retrying.", "请先与原设备重新建立可控制的会话，再重试。")
        }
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
        case "retry_capture":
            if isHostRoleActive {
                retryHostCapture()
            }
        case "client_updating":
            if isHostRoleActive && sessionState == "connected" {
                deferAutoLockForClientUpdate = true
            }
        case "quality_config":
            if isHostRoleActive,
               let cfgObj = obj["config"],
               let cfgData = try? JSONSerialization.data(withJSONObject: cfgObj),
               let cfg = try? JSONDecoder().decode(QualityConfig.self, from: cfgData) {
                applyIncomingHostQualityConfig(cfg)
            }
        case "codec_info":
            if let c = obj["codec"] as? String { codecStatus.codec = c }
            if let ch = obj["chroma"] as? String { codecStatus.chroma = ch }
            if let bd = obj["bit_depth"] as? NSNumber { codecStatus.bitDepth = bd.uint32Value }
            if !isHostRoleActive {
                decoder.setExpectedFormat(
                    is10Bit: codecStatus.bitDepth >= 10,
                    is444: codecStatus.chroma == "4:4:4"
                )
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
                if hostHideCursor != hide {
                    hostHideCursor = hide
                    updateHostCapture()
                }
                if hide && sessionState == "connected" {
                    cursorMonitor.start()
                } else {
                    cursorMonitor.stop()
                }
            }
        case "privacy_screen":
            if isHostRoleActive && !hostSessionViewOnly, let en = obj["enabled"] as? Bool {
                setHostProtection(privacy: en)
            }
        case "host_input_lock":
            if isHostRoleActive && !hostSessionViewOnly, let en = obj["enabled"] as? Bool {
                setHostProtection(locked: en)
            }
        case "viewer_idle":
            if isHostRoleActive, let idle = obj["idle"] as? Bool {
                capture.setBackgroundIdle(idle)
            }
        case "annotate":
            if isHostRoleActive && !hostSessionViewOnly, let action = obj["action"] as? String {
                let x = (obj["x"] as? NSNumber)?.doubleValue ?? 0
                let y = (obj["y"] as? NSNumber)?.doubleValue ?? 0
                annotationOverlay.handleAnnotation(action: action, x: x, y: y, displayID: hostActiveDisplayID)
            }
        case "chat_msg":
            if isHostRoleActive, let text = obj["text"] as? String, !text.isEmpty {
                let sender = (obj["sender"] as? String) ?? connectedHostPeerName
                hostChatMessages.append(ChatMessageItem(sender: sender, text: text, isLocal: false, timestamp: Date()))
                showToast("💬 \(sender): \(text)")
                appendLog("💬 [\(sender)] \(text)")
            }
        case "match_resolution":
            if isHostRoleActive && !hostSessionViewOnly, let enabled = obj["enabled"] as? Bool {
                matchResolutionTask?.cancel()
                if enabled && VirtualDisplayManager.isSupported {
                    let w = (obj["width"] as? NSNumber)?.uint32Value ?? 1920
                    let h = (obj["height"] as? NSNumber)?.uint32Value ?? 1200
                    let hiDPI = (obj["hidpi"] as? Bool) ?? true
                    let hz = (obj["refresh_rate"] as? NSNumber)?.doubleValue ?? 60.0
                    if let vid = virtualDisplay.createOrUpdate(logicalWidth: w, logicalHeight: h, hiDPI: hiDPI, refreshRate: hz) {
                        capture.invalidateContentCache()
                        matchResolutionTask = Task { @MainActor [weak self] in
                            guard let self else { return }
                            await self.waitForVirtualDisplayReady(
                                displayID: vid,
                                expectedLogicalWidth: w,
                                expectedLogicalHeight: h,
                                expectedHiDPI: hiDPI
                            )
                            guard !Task.isCancelled, self.isHostRoleActive, self.sessionState == "connected", self.virtualDisplay.isActive, self.virtualDisplay.displayID == vid else { return }
                            self.switchHostDisplay(to: vid, forceRestart: true)
                            self.sendDisplaysToClient()
                            self.appendLog(L10n.t("Matched virtual display to \(w)×\(h) (\(hiDPI ? "HiDPI" : "1x"))", "已创建自适应虚拟屏 \(w)×\(h) (\(hiDPI ? "HiDPI" : "1x"))"))
                        }
                    }
                } else if !enabled && virtualDisplay.isActive {
                    let activeVirtualID = virtualDisplay.displayID
                    matchResolutionTask = Task { @MainActor [weak self] in
                        guard let self else { return }
                        let current = await ScreenCaptureEngine.enumerateDisplays()
                        let hasPhysical = current.contains(where: { $0.id != activeVirtualID })
                        guard !Task.isCancelled, self.isHostRoleActive, self.sessionState == "connected" else { return }
                        if !hasPhysical {
                            // Headless Mac mini: keep the sole virtual display alive instead of going black.
                            if let json = self.encodeControlJSON(["type": "virtual_display_state", "active": true, "headless_only": true]) {
                                self.bridge.sendControlJSON(json)
                            }
                            self.sendDisplaysToClient()
                            return
                        }
                        self.virtualDisplay.destroy()
                        self.capture.invalidateContentCache()
                        for _ in 0..<10 {
                            try? await Task.sleep(nanoseconds: 60_000_000)
                            guard !Task.isCancelled, self.isHostRoleActive, self.sessionState == "connected" else { return }
                            await self.refreshLocalDisplays()
                            if !self.hostDisplays.contains(where: { $0.id == activeVirtualID }), !self.hostDisplays.isEmpty {
                                break
                            }
                        }
                        self.capture.invalidateContentCache()
                        if let primary = self.hostDisplays.first(where: { $0.isPrimary }) ?? self.hostDisplays.first {
                            self.switchHostDisplay(to: primary.id, forceRestart: true)
                            self.sendDisplaysToClient()
                        }
                    }
                }
            }
        case "unlock_screen":
            guard isHostRoleActive else { break }
            if hostSessionViewOnly {
                if let json = encodeControlJSON([
                    "type": "unlock_result",
                    "ok": false,
                    "reason": L10n.t("Blocked in View-Only mode", "被控端当前为只读模式"),
                ]) {
                    bridge.sendControlJSON(json)
                }
                break
            }
            if !allowRemoteUnlock {
                if let json = encodeControlJSON([
                    "type": "unlock_result",
                    "ok": false,
                    "reason": L10n.t("Host has not enabled Remote Screen Unlock in Settings", "被控端未开启「允许远程解锁锁屏」，请在被控端设置中开启"),
                ]) {
                    bridge.sendControlJSON(json)
                }
                break
            }
            let password = (obj["password"] as? String) ?? ""
            let username = (obj["username"] as? String) ?? ""
            screenUnlocker.performUnlock(username: username, password: password, powerAssertions: powerAssertions) { [weak self] outcome in
                guard let self, self.isHostRoleActive, self.sessionState == "connected" else { return }
                switch outcome {
                case .unlocked(let already):
                    if let json = self.encodeControlJSON([
                        "type": "unlock_result",
                        "ok": true,
                        "already_unlocked": already,
                    ]) {
                        self.bridge.sendControlJSON(json)
                    }
                    self.sendHostLockStateToClient(HostLockStatus(locked: false, loginWindow: false))
                    self.encoder.requestKeyframe()
                    self.capture.resubmitLatestFrameIfIdle()
                    self.appendLog(L10n.t("Remote screen unlocked by trusted peer", "已响应受信任设备完成远程锁屏解锁"))
                case .rateLimited:
                    if let json = self.encodeControlJSON([
                        "type": "unlock_result",
                        "ok": false,
                        "reason": L10n.t("Please wait a few seconds before retrying unlock", "请稍候几秒再重试解锁"),
                    ]) {
                        self.bridge.sendControlJSON(json)
                    }
                case .denied(let reason), .failed(let reason):
                    if let json = self.encodeControlJSON([
                        "type": "unlock_result",
                        "ok": false,
                        "reason": reason,
                    ]) {
                        self.bridge.sendControlJSON(json)
                    }
                }
            }
        case "power_action":
            if isHostRoleActive && !hostSessionViewOnly, let action = obj["action"] as? String {
                switch action {
                case "wake_display":
                    powerAssertions.wakeDisplay()
                case "lock":
                    releaseHostProtection()
                    PrivacyShield.lockHostScreen()
                case "sleep":
                    releaseHostProtection()
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
                    proc.arguments = ["sleepnow"]
                    try? proc.run()
                case "restart":
                    releaseHostProtection()
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                    proc.arguments = ["-e", "tell application \"System Events\" to restart"]
                    try? proc.run()
                default:
                    break
                }
            }
        case "volume_adjust":
            if isHostRoleActive && !hostSessionViewOnly, let delta = (obj["delta"] as? NSNumber)?.floatValue {
                let next = SystemVolumeController.adjustVolume(by: delta)
                if let json = encodeControlJSON(["type": "volume_state", "volume": Double(next)]) {
                    bridge.sendControlJSON(json)
                }
            }
        case "fs_list":
            if isHostRoleActive {
                guard !hostSessionViewOnly else {
                    if let json = encodeControlJSON([
                        "type": "fs_list_resp",
                        "path": "~",
                        "entries": [],
                        "error": L10n.t("Blocked in View-Only mode", "被控端当前为只读模式，禁止浏览文件"),
                    ]) {
                        bridge.sendControlJSON(json)
                    }
                    return
                }
                let reqPath = (obj["path"] as? String) ?? "~"
                Task.detached(priority: .userInitiated) { [weak self] in
                    let res = RemoteFileBrowserHost.listDirectory(path: reqPath)
                    let entriesData = (try? JSONEncoder().encode(res.entries)) ?? Data("[]".utf8)
                    let entriesObj = (try? JSONSerialization.jsonObject(with: entriesData)) ?? []
                    await MainActor.run {
                        guard let self else { return }
                        var payload: [String: Any] = [
                            "type": "fs_list_resp",
                            "path": res.resolvedPath,
                            "entries": entriesObj,
                        ]
                        if let err = res.error { payload["error"] = err }
                        if let json = self.encodeControlJSON(payload) {
                            self.bridge.sendControlJSON(json)
                        }
                    }
                }
            }
        case "fs_pull":
            if isHostRoleActive, let reqPath = obj["path"] as? String {
                guard !hostSessionViewOnly else {
                    if let json = encodeControlJSON(["type": "fs_op_resp", "error": L10n.t("Blocked in View-Only mode", "被控端当前为只读模式")]) {
                        bridge.sendControlJSON(json)
                    }
                    return
                }
                switch RemoteFileBrowserHost.resolveSafePath(reqPath) {
                case .success(let url):
                    sendFiles([url])
                case .failure(let err):
                    if let json = encodeControlJSON(["type": "fs_op_resp", "error": err.localizedDescription]) {
                        bridge.sendControlJSON(json)
                    }
                }
            }
        case "fs_mkdir":
            if isHostRoleActive, let reqPath = obj["path"] as? String {
                guard !hostSessionViewOnly else {
                    if let json = encodeControlJSON(["type": "fs_op_resp", "error": L10n.t("Blocked in View-Only mode", "被控端当前为只读模式")]) {
                        bridge.sendControlJSON(json)
                    }
                    return
                }
                let err = RemoteFileBrowserHost.makeDirectory(at: reqPath)
                var payload: [String: Any] = ["type": "fs_op_resp"]
                if let err { payload["error"] = err }
                if let json = encodeControlJSON(payload) { bridge.sendControlJSON(json) }
            }
        case "fs_delete":
            if isHostRoleActive, let reqPath = obj["path"] as? String {
                guard !hostSessionViewOnly else {
                    if let json = encodeControlJSON(["type": "fs_op_resp", "error": L10n.t("Blocked in View-Only mode", "被控端当前为只读模式")]) {
                        bridge.sendControlJSON(json)
                    }
                    return
                }
                let err = RemoteFileBrowserHost.trashItem(at: reqPath)
                var payload: [String: Any] = ["type": "fs_op_resp"]
                if let err { payload["error"] = err }
                if let json = encodeControlJSON(payload) { bridge.sendControlJSON(json) }
            }
        case "privacy_state":
            if !isHostRoleActive, let en = obj["enabled"] as? Bool {
                remotePrivacyActive = en
            }
        case "clipboard_text", "clipboard_begin", "clipboard_chunk", "clipboard_end":
            if isHostRoleActive && hostSessionViewOnly { return }
            clipboardSync.handleControlMessage(type: type, obj: obj)
        case "file_resume_ready":
            if let tid = (obj["transfer_id"] as? NSNumber)?.uint64Value,
               let offset = (obj["offset"] as? NSNumber)?.uint64Value,
               offset > 0 {
                recordConfirmedResumeOffset(sessionID: nil, transferID: tid, offset: offset)
            }
        default:
            break
        }
    }

    private func recordConfirmedResumeOffset(sessionID: String?, transferID: UInt64, offset: UInt64) {
        let itemID = "\(sessionID ?? "host"):send:\(transferID)"
        if let idx = transfers.firstIndex(where: { $0.id == itemID }), offset <= transfers[idx].totalBytes || transfers[idx].totalBytes == 0 {
            transfers[idx].confirmedResumeOffset = offset
        }
    }

    private func handleFileEventJSON(_ json: String, sessionID: String? = nil, peerName: String? = nil) {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String,
              let tidNum = (obj["transfer_id"] as? NSNumber) ?? (obj["id"] as? NSNumber) else { return }
        let tid = tidNum.uint64Value
        let dir = obj["direction"] as? String == "send" ? "send" : "receive"
        let itemID = "\(sessionID ?? "host"):\(dir):\(tid)"
        let existingItem = transfers.first(where: { $0.id == itemID })
        guard existingItem?.completed != true else { return }
        let name = (obj["file_name"] as? String) ?? existingItem?.fileName ?? "file"
        let existingSource = (obj["source_path"] as? String) ?? existingItem?.sourcePath
        let peer = (obj["file_peer"] as? String) ?? existingItem?.filePeer

        let existingCreatedAt = existingItem?.createdAt ?? Date()

        if type == "progress" {
            let sent = (obj["transferred_bytes"] as? NSNumber)?.uint64Value
                ?? (obj["transferred"] as? NSNumber)?.uint64Value ?? 0
            let total = (obj["total_bytes"] as? NSNumber)?.uint64Value
                ?? (obj["total"] as? NSNumber)?.uint64Value ?? 0
            let speed = (obj["speed_mbps"] as? NSNumber)?.doubleValue ?? 0
            let item = FileTransferItem(
                id: itemID, transferID: tid, sessionID: sessionID, peerName: peerName ?? existingItem?.peerName,
                direction: dir, fileName: name,
                transferredBytes: sent, totalBytes: total, speedMbps: speed,
                completed: false, verified: false, savedPath: nil, error: nil,
                sourcePath: existingSource, filePeer: peer, confirmedResumeOffset: existingItem?.confirmedResumeOffset ?? 0,
                createdAt: existingCreatedAt
            )
            if let idx = transfers.firstIndex(where: { $0.id == itemID }) {
                transfers[idx] = item
            } else {
                transfers.insert(item, at: 0)
            }
        } else if type == "completed" || type == "failed" {
            let total = (obj["total_bytes"] as? NSNumber)?.uint64Value
                ?? (obj["total"] as? NSNumber)?.uint64Value
                ?? existingItem?.totalBytes ?? 0
            let verified = (obj["verified"] as? Bool) ?? false
            let saved = obj["saved_path"] as? String
            let err = (obj["error"] as? String) ?? (type == "failed" ? L10n.t("Transfer failed", "传输失败") : nil)
            let transferred = err == nil ? total : (existingItem?.transferredBytes ?? 0)
            let resumeOffset = err == nil ? 0 : (existingItem?.confirmedResumeOffset ?? 0)
            let item = FileTransferItem(
                id: itemID, transferID: tid, sessionID: sessionID, peerName: peerName ?? existingItem?.peerName,
                direction: dir, fileName: name,
                transferredBytes: transferred, totalBytes: total, speedMbps: 0,
                completed: true, verified: err == nil && verified, savedPath: saved, error: err,
                sourcePath: existingSource, filePeer: peer, confirmedResumeOffset: resumeOffset,
                createdAt: existingCreatedAt
            )
            if let idx = transfers.firstIndex(where: { $0.id == itemID }) {
                transfers[idx] = item
            } else {
                transfers.insert(item, at: 0)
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

extension Notification.Name {
    static let tailDeskOpenMainWindow = Notification.Name("com.taildesk.openMainWindow")
}
