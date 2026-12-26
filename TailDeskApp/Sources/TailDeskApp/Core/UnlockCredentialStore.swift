import Foundation
import Security

/// Per-device macOS system login credentials stored strictly in the client's local macOS Keychain
/// (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`). Never written to JSON, UserDefaults, or logs.
struct StoredUnlockCredential: Codable, Sendable, Equatable {
    var username: String
    var password: String
}

enum UnlockCredentialStore {
    private static let service = "dev.fastvibe.taildesk.unlock.v1"

    static func accountKey(for machine: MachineRecord) -> String {
        accountKey(host: machine.host, port: machine.port)
    }

    static func accountKey(host: String, port: UInt16) -> String {
        "\(host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()):\(port)"
    }

    static func hasCredential(forKey accountKey: String) -> Bool {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: accountKey,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        return SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess
    }

    static func loadCredential(forKey accountKey: String) -> StoredUnlockCredential? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: accountKey,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data,
              let cred = try? JSONDecoder().decode(StoredUnlockCredential.self, from: data),
              !cred.password.isEmpty else {
            return nil
        }
        return cred
    }

    @discardableResult
    static func saveCredential(username: String, password: String, forKey accountKey: String) -> Bool {
        guard !password.isEmpty, !accountKey.isEmpty else { return false }
        let payload = StoredUnlockCredential(
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            password: password
        )
        guard let data = try? JSONEncoder().encode(payload) else { return false }

        let baseQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: accountKey,
        ]
        SecItemDelete(baseQuery as CFDictionary)

        var addQuery = baseQuery
        addQuery[kSecValueData] = data
        addQuery[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        addQuery[kSecAttrLabel] = "TailDesk Auto-Unlock (\(accountKey))"
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    static func deleteCredential(forKey accountKey: String) {
        guard !accountKey.isEmpty else { return }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: accountKey,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
