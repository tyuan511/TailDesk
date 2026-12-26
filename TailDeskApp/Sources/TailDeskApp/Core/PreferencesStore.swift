import Foundation
import ServiceManagement

struct AppPreferences: Codable, Sendable {
    var deviceID: String = UUID().uuidString
    var trustedDevices: [TrustedDevice] = []
    var hostPort: UInt16 = 7788
    var hostUDPPort: UInt16 = 7789
    private(set) var schemaVersion = 1
    var autoStartHost: Bool = true
    var preventSleepWhileHosting: Bool = true
    var localCursorEnabled: Bool = true
    var clipboardSyncEnabled: Bool = true
    var wifiPacing: Bool = true
    var audioEnabled: Bool = true
    var muteHostSpeaker: Bool = false
    var autoLockOnDisconnect: Bool = false
    var allowRemoteUnlock: Bool = false
    var language: AppLanguage = .system
    var qualityConfig: QualityConfig = QualityPreset.auto.defaultConfig()
    var downloadDir: String = "\(FileManager.default.homeDirectoryForCurrentUser.path)/Downloads/TailDesk"
    var hostAccessPolicy: HostAccessPolicy = .autoAllow
    var headlessVirtualDisplay: Bool = true
    var showHostControlBar: Bool = true
    var confirmSessionTakeover: Bool = true
    var sharpnessLevel: SharpnessLevel = .auto
    var preferTabbedWindows: Bool = false
    var showDockIcon: Bool = true
    var modifierRemap: ModifierRemapMode = .none
    var customMacros: [CustomShortcutMacro] = CustomShortcutMacro.defaults

    enum CodingKeys: String, CodingKey {
        case deviceID, trustedDevices
        case hostPort, hostUDPPort, schemaVersion, autoStartHost, preventSleepWhileHosting
        case localCursorEnabled, clipboardSyncEnabled, wifiPacing
        case audioEnabled, muteHostSpeaker, autoLockOnDisconnect, allowRemoteUnlock, language
        case qualityConfig
        case downloadDir, hostAccessPolicy, headlessVirtualDisplay
        case showHostControlBar, confirmSessionTakeover
        case sharpnessLevel, preferTabbedWindows, showDockIcon, modifierRemap, customMacros
    }

    init(
        deviceID: String = UUID().uuidString,
        trustedDevices: [TrustedDevice] = [],
        hostPort: UInt16 = 7788,
        hostUDPPort: UInt16 = 7789,
        autoStartHost: Bool = true,
        preventSleepWhileHosting: Bool = true,
        localCursorEnabled: Bool = true,
        clipboardSyncEnabled: Bool = true,
        wifiPacing: Bool = true,
        audioEnabled: Bool = true,
        muteHostSpeaker: Bool = false,
        autoLockOnDisconnect: Bool = false,
        allowRemoteUnlock: Bool = false,
        language: AppLanguage = .system,
        qualityConfig: QualityConfig = QualityPreset.auto.defaultConfig(),
        downloadDir: String = "\(FileManager.default.homeDirectoryForCurrentUser.path)/Downloads/TailDesk",
        hostAccessPolicy: HostAccessPolicy = .autoAllow,
        headlessVirtualDisplay: Bool = true,
        showHostControlBar: Bool = true,
        confirmSessionTakeover: Bool = true,
        sharpnessLevel: SharpnessLevel = .auto,
        preferTabbedWindows: Bool = false,
        showDockIcon: Bool = true,
        modifierRemap: ModifierRemapMode = .none,
        customMacros: [CustomShortcutMacro] = CustomShortcutMacro.defaults
    ) {
        self.deviceID = deviceID
        self.trustedDevices = trustedDevices
        self.hostPort = hostPort
        self.hostUDPPort = hostUDPPort
        self.autoStartHost = autoStartHost
        self.preventSleepWhileHosting = preventSleepWhileHosting
        self.localCursorEnabled = localCursorEnabled
        self.clipboardSyncEnabled = clipboardSyncEnabled
        self.wifiPacing = wifiPacing
        self.audioEnabled = audioEnabled
        self.muteHostSpeaker = muteHostSpeaker
        self.autoLockOnDisconnect = autoLockOnDisconnect
        self.allowRemoteUnlock = allowRemoteUnlock
        self.language = language
        self.qualityConfig = qualityConfig
        self.downloadDir = downloadDir
        self.hostAccessPolicy = hostAccessPolicy
        self.headlessVirtualDisplay = headlessVirtualDisplay
        self.showHostControlBar = showHostControlBar
        self.confirmSessionTakeover = confirmSessionTakeover
        self.sharpnessLevel = sharpnessLevel
        self.preferTabbedWindows = preferTabbedWindows
        self.showDockIcon = showDockIcon
        self.modifierRemap = modifierRemap
        self.customMacros = customMacros
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Version 0 had no version field. Migrate each field independently.
        func value<T: Decodable>(_ type: T.Type, _ key: CodingKeys, _ fallback: @autoclosure () -> T) -> T {
            (try? c.decode(type, forKey: key)) ?? fallback()
        }
        let version = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        guard (0...schemaVersion).contains(version) else {
            throw DecodingError.dataCorruptedError(forKey: .schemaVersion, in: c, debugDescription: "Unsupported preferences version")
        }
        deviceID = value(String.self, .deviceID, UUID().uuidString)
        trustedDevices = value([TrustedDevice].self, .trustedDevices, [])
        hostPort = value(UInt16.self, .hostPort, 7788)
        hostUDPPort = value(UInt16.self, .hostUDPPort, 7789)
        autoStartHost = value(Bool.self, .autoStartHost, false)
        preventSleepWhileHosting = value(Bool.self, .preventSleepWhileHosting, true)
        localCursorEnabled = value(Bool.self, .localCursorEnabled, true)
        clipboardSyncEnabled = value(Bool.self, .clipboardSyncEnabled, false)
        wifiPacing = value(Bool.self, .wifiPacing, true)
        audioEnabled = value(Bool.self, .audioEnabled, true)
        muteHostSpeaker = value(Bool.self, .muteHostSpeaker, false)
        autoLockOnDisconnect = value(Bool.self, .autoLockOnDisconnect, false)
        allowRemoteUnlock = value(Bool.self, .allowRemoteUnlock, false)
        language = value(AppLanguage.self, .language, .system)
        qualityConfig = value(QualityConfig.self, .qualityConfig, QualityPreset.auto.defaultConfig())
        downloadDir = value(String.self, .downloadDir, "\(FileManager.default.homeDirectoryForCurrentUser.path)/Downloads/TailDesk")
        hostAccessPolicy = value(HostAccessPolicy.self, .hostAccessPolicy, .askEveryTime)
        headlessVirtualDisplay = value(Bool.self, .headlessVirtualDisplay, true)
        showHostControlBar = value(Bool.self, .showHostControlBar, true)
        confirmSessionTakeover = value(Bool.self, .confirmSessionTakeover, true)
        sharpnessLevel = value(SharpnessLevel.self, .sharpnessLevel, .auto)
        preferTabbedWindows = value(Bool.self, .preferTabbedWindows, false)
        showDockIcon = value(Bool.self, .showDockIcon, true)
        modifierRemap = value(ModifierRemapMode.self, .modifierRemap, .none)
        customMacros = value([CustomShortcutMacro].self, .customMacros, CustomShortcutMacro.defaults)
    }
}

enum PreferencesStore {
    private static let key = "com.taildesk.preferences.v1"

    static func load(from defaults: UserDefaults = .standard) -> AppPreferences {
        guard defaults.object(forKey: key) != nil else {
            let fresh = AppPreferences()
            save(fresh, to: defaults)
            return fresh
        }
        guard let data = defaults.data(forKey: key),
              let prefs = try? JSONDecoder().decode(AppPreferences.self, from: data) else {
            // Leave unreadable or newer data untouched; never turn hosting back on.
            return AppPreferences(autoStartHost: false, clipboardSyncEnabled: false, hostAccessPolicy: .askEveryTime)
        }
        return prefs
    }

    static func save(_ prefs: AppPreferences, to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(prefs) {
            defaults.set(data, forKey: key)
        }
    }
}

@MainActor
enum LaunchAtLoginManager {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static func setEnabled(_ enabled: Bool) -> Result<Void, Error> {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                }
            }
            return .success(())
        } catch {
            return .failure(error)
        }
    }
}
