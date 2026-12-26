import CommonCrypto
import CryptoKit
import Foundation
import Security

/// Pinned trusted peer record (Ed25519 public key identity).
struct TrustedPeerRecord: Codable, Identifiable, Hashable, Sendable {
    var id: String { deviceID }
    var deviceID: String       // SHA-256 fingerprint of Ed25519 public key
    var name: String
    var pubKeyB64: String      // Raw 32-byte Ed25519 public key (base64)
    var pairedAt: UInt64
    var lastConnectedAt: UInt64
    var viaTailscale: Bool
}

/// Pending in-person LAN pairing request awaiting user approval on the host.
struct PendingPairingRequest: Identifiable, Sendable {
    let id: String
    let clientName: String
    let clientDeviceID: String
    let clientPubKeyB64: String
    let sasCode: String        // 6-digit "XXX XXX" verification code
    let createdAt: Date
}

/// Active one-time remote pairing code (8 Crockford Base32 chars = 40 bits, 10 min TTL, single-use, 5-fail lockout).
struct ActivePairingCode: Sendable {
    let formatted: String      // e.g. "7K9P-3M2X"
    let normalized: String     // e.g. "7K9P3M2X"
    let createdAt: Date
    let expiresAt: Date
    var failedAttempts: Int = 0
}

enum TailLinkSecurity {
    static let protocolVersion: Int = 1
    static let protocolName: String = "taillink"

    /// Canonical device ID derived strictly from the Ed25519 public key (64-bit hex fingerprint).
    static func fingerprint(pubKeyRaw: Data) -> String {
        let digest = SHA256.hash(data: pubKeyRaw)
        let bytes = Array(digest.prefix(8))
        return stride(from: 0, to: 8, by: 2).map {
            String(format: "%02X%02X", bytes[$0], bytes[$0 + 1])
        }.joined(separator: "-")
    }

    static func fingerprint(pubKeyB64: String) -> String? {
        guard let raw = Data(base64Encoded: pubKeyB64), raw.count == 32 else { return nil }
        return fingerprint(pubKeyRaw: raw)
    }

    /// Handshake transcript hash binding protocol version, both Ed25519 identities, both X25519 ephemerals,
    /// sessionID, and nonces.
    static func transcriptHash(
        clientEdPubB64: String,
        hostEdPubB64: String,
        clientX25519B64: String,
        hostX25519B64: String,
        sessionID: String,
        clientNonce: String,
        hostNonce: String
    ) -> Data {
        var h = SHA256()
        for part in [
            "TailLink-transcript",
            clientEdPubB64,
            hostEdPubB64,
            clientX25519B64,
            hostX25519B64,
            sessionID,
            clientNonce,
            hostNonce,
        ] {
            h.update(data: Data(part.utf8))
            h.update(data: Data([0]))
        }
        return Data(h.finalize())
    }

    /// 6-digit Short Authentication String (SAS) for in-person visual comparison.
    /// Any MITM key substitution produces a completely different 6-digit code on the two screens.
    static func sasCode6(transcript: Data) -> String {
        var h = SHA256()
        h.update(data: Data("TailDesk-SAS:".utf8))
        h.update(data: transcript)
        let d = Data(h.finalize())
        let v = d.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } % 1_000_000
        return String(format: "%03d %03d", v / 1000, v % 1000)
    }

    /// Generates an 8-character Crockford Base32 one-time pairing code (40 bits entropy, excludes 0/O/1/I/L).
    static func generatePairingCode() -> ActivePairingCode {
        let alphabet = Array("23456789ABCDEFGHJKMNPQRSTVWXYZ")
        var rngBytes = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, rngBytes.count, &rngBytes)
        let chars = rngBytes.map { alphabet[Int($0) % alphabet.count] }
        let norm = String(chars)
        let fmt = "\(String(chars[0..<4]))-\(String(chars[4..<8]))"
        let now = Date()
        return ActivePairingCode(formatted: fmt, normalized: norm, createdAt: now, expiresAt: now.addingTimeInterval(600))
    }

    static func normalizePairingCode(_ input: String) -> String {
        input.uppercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Slow PBKDF2-HMAC-SHA256 (~0.25s on Apple Silicon) over normalized pairing code + handshake salt,
    /// followed by domain-separated HMAC proof. The pairing code itself is NEVER sent on the wire.
    static func pairingProof(code: String, salt: Data, label: String, transcript: Data, rounds: UInt32 = 250_000) -> String {
        let norm = normalizePairingCode(code)
        let passBytes = Array(norm.utf8)
        let saltBytes = Array(Data("TailDesk-Pair:".utf8) + salt)
        var derived = [UInt8](repeating: 0, count: 32)
        _ = passBytes.withUnsafeBytes { pRaw in
            saltBytes.withUnsafeBytes { sRaw in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    pRaw.baseAddress?.assumingMemoryBound(to: Int8.self),
                    passBytes.count,
                    sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    saltBytes.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    rounds,
                    &derived,
                    derived.count
                )
            }
        }
        let key = SymmetricKey(data: derived)
        var msg = Data(label.utf8)
        msg.append(transcript)
        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: key)
        return Data(mac).base64EncodedString()
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let da = Array(a.utf8)
        let db = Array(b.utf8)
        guard da.count == db.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<da.count { diff |= da[i] ^ db[i] }
        return diff == 0
    }

    static func randomNonceBase64() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
    }

    static func sign(privateKey: Curve25519.Signing.PrivateKey, label: String, transcript: Data) -> String {
        var payload = Data(label.utf8)
        payload.append(transcript)
        guard let sig = try? privateKey.signature(for: payload) else { return "" }
        return sig.base64EncodedString()
    }

    static func verify(pubKeyB64: String, signatureB64: String, label: String, transcript: Data) -> Bool {
        guard let pubRaw = Data(base64Encoded: pubKeyB64),
              let sigRaw = Data(base64Encoded: signatureB64),
              let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: pubRaw) else {
            return false
        }
        var payload = Data(label.utf8)
        payload.append(transcript)
        return pub.isValidSignature(sigRaw, for: payload)
    }
}

/// Manages this Mac's persistent Ed25519 device identity (stored in Keychain; ephemeral override for `--dev-host` tests).
final class DeviceIdentityManager: @unchecked Sendable {
    static let shared = DeviceIdentityManager()

    private let lock = NSLock()
    private var key: Curve25519.Signing.PrivateKey
    private static let kcService = "com.taildesk.identity.ed25519"
    private static let kcAccount = "primary"

    private init() {
        if let loaded = Self.loadFromKeychain() ?? Self.loadFromFallbackFile() {
            self.key = loaded
        } else {
            let fresh = Curve25519.Signing.PrivateKey()
            self.key = fresh
            if !Self.saveToKeychain(fresh) {
                Self.saveToFallbackFile(fresh)
            }
        }
    }

    /// Creates an isolated ephemeral Ed25519 identity (used by `--dev-host` / unit tests).
    init(ephemeral: Bool) {
        self.key = Curve25519.Signing.PrivateKey()
    }

    /// Loads a system-shared Ed25519 identity key from disk (used by `--loginwindow-host`).
    init(keyFileURL: URL) {
        if let data = try? Data(contentsOf: keyFileURL),
           let loaded = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) {
            self.key = loaded
        } else {
            self.key = Curve25519.Signing.PrivateKey()
        }
    }

    var privateKey: Curve25519.Signing.PrivateKey {
        lock.lock(); defer { lock.unlock() }
        return key
    }

    var publicKeyBase64: String {
        privateKey.publicKey.rawRepresentation.base64EncodedString()
    }

    var deviceID: String {
        TailLinkSecurity.fingerprint(pubKeyRaw: privateKey.publicKey.rawRepresentation)
    }

    private static func loadFromKeychain() -> Curve25519.Signing.PrivateKey? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: kcService,
            kSecAttrAccount: kcAccount,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data,
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) else {
            return nil
        }
        return key
    }

    private static func saveToKeychain(_ key: Curve25519.Signing.PrivateKey) -> Bool {
        let raw = key.rawRepresentation
        let delQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: kcService,
            kSecAttrAccount: kcAccount,
        ]
        SecItemDelete(delQuery as CFDictionary)
        let addQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: kcService,
            kSecAttrAccount: kcAccount,
            kSecValueData: raw,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    private static var fallbackURL: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TailDesk", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("device_identity.ed25519")
    }

    private static func loadFromFallbackFile() -> Curve25519.Signing.PrivateKey? {
        guard let data = try? Data(contentsOf: fallbackURL),
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) else {
            return nil
        }
        return key
    }

    private static func saveToFallbackFile(_ key: Curve25519.Signing.PrivateKey) {
        let url = fallbackURL
        try? key.rawRepresentation.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// Persistent thread-safe store of pinned Ed25519 trusted peers.
final class TrustedPeerStore: @unchecked Sendable {
    static let shared = TrustedPeerStore()

    private let lock = NSLock()
    private let storageKey: String?
    private let storageFileURL: URL?
    private var peers: [String: TrustedPeerRecord] = [:] // deviceID -> record

    init(storageKey: String? = "com.taildesk.trusted_peers.v1") {
        self.storageKey = storageKey
        self.storageFileURL = nil
        if let k = storageKey,
           let data = UserDefaults.standard.data(forKey: k),
           let list = try? JSONDecoder().decode([TrustedPeerRecord].self, from: data) {
            for p in list { peers[p.deviceID] = p }
        }
    }

    /// Loads pinned trusted peers from a shared root-owned file (used by `--loginwindow-host`).
    init(fileURL: URL) {
        self.storageKey = nil
        self.storageFileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let list = try? JSONDecoder().decode([TrustedPeerRecord].self, from: data) {
            for p in list { peers[p.deviceID] = p }
        }
    }

    func allPeers() -> [TrustedPeerRecord] {
        lock.lock(); defer { lock.unlock() }
        return peers.values.sorted { $0.lastConnectedAt > $1.lastConnectedAt }
    }

    func isTrusted(pubKeyB64: String) -> Bool {
        guard let fp = TailLinkSecurity.fingerprint(pubKeyB64: pubKeyB64) else { return false }
        lock.lock(); defer { lock.unlock() }
        return peers[fp]?.pubKeyB64 == pubKeyB64
    }

    func record(forDeviceID id: String) -> TrustedPeerRecord? {
        lock.lock(); defer { lock.unlock() }
        return peers[id]
    }

    @discardableResult
    func trust(name: String, pubKeyB64: String, viaTailscale: Bool) -> TrustedPeerRecord? {
        guard let fp = TailLinkSecurity.fingerprint(pubKeyB64: pubKeyB64) else { return nil }
        let now = UInt64(Date().timeIntervalSince1970)
        lock.lock()
        var rec = peers[fp] ?? TrustedPeerRecord(
            deviceID: fp,
            name: name.isEmpty ? fp : name,
            pubKeyB64: pubKeyB64,
            pairedAt: now,
            lastConnectedAt: now,
            viaTailscale: viaTailscale
        )
        if !name.isEmpty { rec.name = name }
        rec.lastConnectedAt = now
        if viaTailscale { rec.viaTailscale = true }
        peers[fp] = rec
        persistLocked()
        lock.unlock()
        return rec
    }

    func touch(pubKeyB64: String) {
        guard let fp = TailLinkSecurity.fingerprint(pubKeyB64: pubKeyB64) else { return }
        lock.lock()
        if var rec = peers[fp], rec.pubKeyB64 == pubKeyB64 {
            rec.lastConnectedAt = UInt64(Date().timeIntervalSince1970)
            peers[fp] = rec
            persistLocked()
        }
        lock.unlock()
    }

    func revoke(deviceID: String) {
        lock.lock()
        peers.removeValue(forKey: deviceID)
        persistLocked()
        lock.unlock()
    }

    private func persistLocked() {
        if let url = storageFileURL {
            if let data = try? JSONEncoder().encode(Array(peers.values)) {
                try? data.write(to: url, options: .atomic)
            }
            return
        }
        guard let k = storageKey else { return }
        if let data = try? JSONEncoder().encode(Array(peers.values)) {
            UserDefaults.standard.set(data, forKey: k)
        }
    }
}

/// Verifies whether a TCP connection genuinely came from a device in THIS user's Tailscale tailnet
/// by querying the local `tailscale status --json` daemon directly (NEVER relying on IP prefix alone!).
final class TailscalePeerVerifier: @unchecked Sendable {
    static let shared = TailscalePeerVerifier()

    private struct Snapshot {
        let fetchedAt: Date
        let selfUserID: Int64
        let selfIPs: Set<String>
        let ownPeersByIP: [String: String] // tailscaleIP -> hostName (strictly same UserID & Online)
    }

    private let lock = NSLock()
    private var cache: Snapshot?

    /// Returns `(true, hostName)` ONLY if `localIP` is one of this machine's active Tailscale IPs
    /// AND `peerIP` is an online peer in `tailscale status --json` belonging to the SAME Tailscale user (`UserID`).
    func verifyOwnTailscalePeer(peerIP: String, localIP: String) -> (verified: Bool, hostName: String?) {
        // Fast reject loopback / obviously non-matching IPs before spawning CLI
        if peerIP == "127.0.0.1" || peerIP == "::1" || peerIP.isEmpty || localIP.isEmpty {
            return (false, nil)
        }
        if let snap = freshSnapshot(allowStale: true), snap.selfIPs.contains(localIP), let name = snap.ownPeersByIP[peerIP] {
            return (true, name)
        }
        // Cache miss -> force one fresh query to `tailscale status --json`
        if let snap = freshSnapshot(allowStale: false), snap.selfIPs.contains(localIP), let name = snap.ownPeersByIP[peerIP] {
            return (true, name)
        }
        return (false, nil)
    }

    private func freshSnapshot(allowStale: Bool) -> Snapshot? {
        lock.lock()
        if allowStale, let c = cache, Date().timeIntervalSince(c.fetchedAt) < 30.0 {
            lock.unlock()
            return c
        }
        lock.unlock()

        guard let parsed = Self.queryTailscaleStatus() else { return nil }
        lock.lock()
        cache = parsed
        lock.unlock()
        return parsed
    }

    private static func findTailscaleBinary() -> String? {
        let candidates = [
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "/usr/local/bin/tailscale",
            "/opt/homebrew/bin/tailscale",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func queryTailscaleStatus() -> Snapshot? {
        guard let bin = findTailscaleBinary() else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["status", "--json"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let selfObj = root["Self"] as? [String: Any],
              let selfUID = (selfObj["UserID"] as? NSNumber)?.int64Value,
              let selfIPsArr = selfObj["TailscaleIPs"] as? [String] else {
            return nil
        }
        let selfIPs = Set(selfIPsArr)
        var ownPeers: [String: String] = [:]
        if let peerMap = root["Peer"] as? [String: Any] {
            for (_, v) in peerMap {
                guard let p = v as? [String: Any],
                      let uid = (p["UserID"] as? NSNumber)?.int64Value,
                      uid == selfUID,
                      (p["Online"] as? Bool) == true,
                      let ips = p["TailscaleIPs"] as? [String] else { continue }
                let hostName = (p["HostName"] as? String) ?? ""
                for ip in ips { ownPeers[ip] = hostName }
            }
        }
        return Snapshot(fetchedAt: Date(), selfUserID: selfUID, selfIPs: selfIPs, ownPeersByIP: ownPeers)
    }
}
