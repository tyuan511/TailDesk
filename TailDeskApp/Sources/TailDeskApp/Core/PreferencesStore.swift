import Foundation
import ServiceManagement

struct AppPreferences: Codable, Sendable {
    var deviceID: String = UUID().uuidString
    var trustedDevices: [TrustedDevice] = []
    var hostPort: UInt16 = 7788
    var hostPin: String = ""
    var autoStartHost: Bool = true
    var preventSleepWhileHosting: Bool = true
    var localCursorEnabled: Bool = true
    var clipboardSyncEnabled: Bool = true
    var wifiPacing: Bool = true
    var audioEnabled: Bool = true
    var muteHostSpeaker: Bool = false
    var autoLockOnDisconnect: Bool = false
    var language: AppLanguage = .system
    var transportMode: TransportMode = .tailLink
    var tailLinkEncrypt: Bool = true
    var qualityConfig: QualityConfig = QualityPreset.auto.defaultConfig()

    enum CodingKeys: String, CodingKey {
        case deviceID, trustedDevices
        case hostPort, hostPin, autoStartHost, preventSleepWhileHosting
        case localCursorEnabled, clipboardSyncEnabled, wifiPacing
        case audioEnabled, muteHostSpeaker, autoLockOnDisconnect, language
        case transportMode, tailLinkEncrypt, qualityConfig
    }

    init(
        deviceID: String = UUID().uuidString,
        trustedDevices: [TrustedDevice] = [],
        hostPort: UInt16 = 7788,
        hostPin: String = "",
        autoStartHost: Bool = true,
        preventSleepWhileHosting: Bool = true,
        localCursorEnabled: Bool = true,
        clipboardSyncEnabled: Bool = true,
        wifiPacing: Bool = true,
        audioEnabled: Bool = true,
        muteHostSpeaker: Bool = false,
        autoLockOnDisconnect: Bool = false,
        language: AppLanguage = .system,
        transportMode: TransportMode = .tailLink,
        tailLinkEncrypt: Bool = true,
        qualityConfig: QualityConfig = QualityPreset.auto.defaultConfig()
    ) {
        self.deviceID = deviceID
        self.trustedDevices = trustedDevices
        self.hostPort = hostPort
        self.hostPin = hostPin
        self.autoStartHost = autoStartHost
        self.preventSleepWhileHosting = preventSleepWhileHosting
        self.localCursorEnabled = localCursorEnabled
        self.clipboardSyncEnabled = clipboardSyncEnabled
        self.wifiPacing = wifiPacing
        self.audioEnabled = audioEnabled
        self.muteHostSpeaker = muteHostSpeaker
        self.autoLockOnDisconnect = autoLockOnDisconnect
        self.language = language
        self.transportMode = transportMode
        self.tailLinkEncrypt = tailLinkEncrypt
        self.qualityConfig = qualityConfig
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceID = try c.decodeIfPresent(String.self, forKey: .deviceID) ?? UUID().uuidString
        trustedDevices = try c.decodeIfPresent([TrustedDevice].self, forKey: .trustedDevices) ?? []
        hostPort = try c.decodeIfPresent(UInt16.self, forKey: .hostPort) ?? 7788
        hostPin = try c.decodeIfPresent(String.self, forKey: .hostPin) ?? ""
        autoStartHost = try c.decodeIfPresent(Bool.self, forKey: .autoStartHost) ?? true
        preventSleepWhileHosting = try c.decodeIfPresent(Bool.self, forKey: .preventSleepWhileHosting) ?? true
        localCursorEnabled = try c.decodeIfPresent(Bool.self, forKey: .localCursorEnabled) ?? true
        clipboardSyncEnabled = try c.decodeIfPresent(Bool.self, forKey: .clipboardSyncEnabled) ?? true
        wifiPacing = try c.decodeIfPresent(Bool.self, forKey: .wifiPacing) ?? true
        audioEnabled = try c.decodeIfPresent(Bool.self, forKey: .audioEnabled) ?? true
        muteHostSpeaker = try c.decodeIfPresent(Bool.self, forKey: .muteHostSpeaker) ?? false
        autoLockOnDisconnect = try c.decodeIfPresent(Bool.self, forKey: .autoLockOnDisconnect) ?? false
        language = try c.decodeIfPresent(AppLanguage.self, forKey: .language) ?? .system
        transportMode = try c.decodeIfPresent(TransportMode.self, forKey: .transportMode) ?? .tailLink
        tailLinkEncrypt = try c.decodeIfPresent(Bool.self, forKey: .tailLinkEncrypt) ?? true
        qualityConfig = try c.decodeIfPresent(QualityConfig.self, forKey: .qualityConfig) ?? QualityPreset.auto.defaultConfig()
    }
}

enum PreferencesStore {
    private static let key = "com.taildesk.preferences.v1"

    static func load() -> AppPreferences {
        guard let data = UserDefaults.standard.data(forKey: key),
              let prefs = try? JSONDecoder().decode(AppPreferences.self, from: data) else {
            let fresh = AppPreferences()
            save(fresh)
            return fresh
        }
        return prefs
    }

    static func save(_ prefs: AppPreferences) {
        if let data = try? JSONEncoder().encode(prefs) {
            UserDefaults.standard.set(data, forKey: key)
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
