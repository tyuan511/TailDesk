import Foundation
import ServiceManagement

struct AppPreferences: Codable, Sendable {
    var hostPort: UInt16 = 7788
    var hostPin: String = ""
    var autoStartHost: Bool = false
    var preventSleepWhileHosting: Bool = true
    var localCursorEnabled: Bool = true
    var clipboardSyncEnabled: Bool = true
    var wifiPacing: Bool = true
    var qualityConfig: QualityConfig = QualityPreset.auto.defaultConfig()
}

enum PreferencesStore {
    private static let key = "com.taildesk.preferences.v1"

    static func load() -> AppPreferences {
        guard let data = UserDefaults.standard.data(forKey: key),
              let prefs = try? JSONDecoder().decode(AppPreferences.self, from: data) else {
            return AppPreferences()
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
