import Foundation
import Observation

enum AppLanguage: String, Codable, CaseIterable, Identifiable, Sendable {
    case system = "system"
    case english = "en"
    case simplifiedChinese = "zh-Hans"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: L10n.t("Follow System", "跟随系统")
        case .english: "English"
        case .simplifiedChinese: "简体中文"
        }
    }

    var resolvesToChinese: Bool {
        switch self {
        case .english:
            return false
        case .simplifiedChinese:
            return true
        case .system:
            let preferred = Locale.preferredLanguages.first?.lowercased() ?? "en"
            return preferred.hasPrefix("zh")
        }
    }
}

/// Thread-safe backing store so non-MainActor media/bridge code can read the active locale.
final class LocalizationStore: @unchecked Sendable {
    static let shared = LocalizationStore()

    private let lock = NSLock()
    private var _language: AppLanguage = .system
    private var _isChinese: Bool = AppLanguage.system.resolvesToChinese

    private init() {}

    var language: AppLanguage {
        lock.lock()
        defer { lock.unlock() }
        return _language
    }

    var isChinese: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isChinese
    }

    func set(_ language: AppLanguage) {
        lock.lock()
        _language = language
        _isChinese = language.resolvesToChinese
        lock.unlock()
    }
}

/// Observable main-actor mirror so SwiftUI scenes re-render immediately on language switch.
@Observable
@MainActor
final class AppLanguageObserver {
    static let shared = AppLanguageObserver()
    var language: AppLanguage = .system

    private init() {}

    func apply(_ language: AppLanguage) {
        LocalizationStore.shared.set(language)
        self.language = language
    }
}

/// Concise bilingual string helper (English default, Simplified Chinese option).
enum L10n {
    nonisolated static var isChinese: Bool {
        LocalizationStore.shared.isChinese
    }

    nonisolated static func t(_ en: String, _ zh: String) -> String {
        LocalizationStore.shared.isChinese ? zh : en
    }

    nonisolated static func sourceLabel(for code: String) -> String {
        switch code {
        case "saved": t("Saved", "已保存")
        case "lan": t("LAN", "局域网")
        case "tailscale": "Tailscale"
        default: code
        }
    }
}
