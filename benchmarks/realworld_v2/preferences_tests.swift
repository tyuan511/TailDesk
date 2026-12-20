import Foundation

@main
struct PreferencesTests {
    static func main() throws {
        let suite = "TailDeskTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = AppPreferences(hostPort: 8042, autoStartHost: false, hostAccessPolicy: .askEveryTime)
        PreferencesStore.save(original, to: defaults)
        let key = defaults.persistentDomain(forName: suite)!.keys.first!
        var dict = try JSONSerialization.jsonObject(with: defaults.data(forKey: key)!) as! [String: Any]
        precondition(dict["hostPin"] == nil)
        dict.removeValue(forKey: "schemaVersion")
        dict["sharpnessLevel"] = "future-unknown"
        dict["qualityConfig"] = "invalid"
        func check(_ input: Data, expectedPort: UInt16) {
            defaults.set(input, forKey: key)
            let prefs = PreferencesStore.load(from: defaults)
            precondition(!prefs.autoStartHost && prefs.hostAccessPolicy == .askEveryTime)
            precondition(prefs.hostPort == expectedPort)
            precondition(defaults.data(forKey: key) == input)
        }
        try check(JSONSerialization.data(withJSONObject: dict), expectedPort: 8042)
        dict["hostAccessPolicy"] = "unsupported"
        dict["autoStartHost"] = "broken"
        try check(JSONSerialization.data(withJSONObject: dict), expectedPort: 8042)
        dict["schemaVersion"] = 9999
        try check(JSONSerialization.data(withJSONObject: dict), expectedPort: 7788)
        check(Data([0xff]), expectedPort: 7788)
        print("PASS: isolated preferences migration, safe recovery and original data preservation")
    }
}
