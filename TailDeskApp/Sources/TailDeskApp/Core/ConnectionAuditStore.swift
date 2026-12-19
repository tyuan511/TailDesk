import Foundation

/// Persists recent incoming and outgoing remote desktop session audit records.
final class ConnectionAuditStore: @unchecked Sendable {
    static let shared = ConnectionAuditStore()
    private static let key = "com.taildesk.audit.v1"
    private let lock = NSLock()
    private var records: [ConnectionAuditRecord] = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode([ConnectionAuditRecord].self, from: data) {
            records = decoded
        }
    }

    func allRecords() -> [ConnectionAuditRecord] {
        lock.withLock { records }
    }

    func append(_ rec: ConnectionAuditRecord) {
        lock.withLock {
            records.insert(rec, at: 0)
            if records.count > 50 {
                records.removeLast(records.count - 50)
            }
            if let data = try? JSONEncoder().encode(records) {
                UserDefaults.standard.set(data, forKey: Self.key)
            }
        }
    }

    func clear() {
        lock.withLock {
            records.removeAll()
            UserDefaults.standard.removeObject(forKey: Self.key)
        }
    }
}
