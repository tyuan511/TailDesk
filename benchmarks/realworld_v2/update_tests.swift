import CryptoKit
import Foundation

enum HostEnvironment { static let appVersion = "0.0.1-alpha.1" }

@main
struct UpdateTests {
    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @MainActor static func main() async throws {
        let ordered = ["0.0.1-alpha.1", "0.0.1-alpha.2", "0.0.1-alpha.10", "0.0.1-beta.1",
                       "0.0.1-rc.1", "0.0.1", "0.0.2-alpha.1", "0.0.10", "1.0.0"]
        let versions = ordered.compactMap(ReleaseVersion.init)
        precondition(versions.count == ordered.count && versions.reversed().sorted() == versions)
        for pair in zip(versions, versions.dropFirst()) { precondition(pair.0 < pair.1) }
        for invalid in ["", "1", "v1.0.0", "0.01.1", "1.0.0-beta", "1.0.0-beta.0", "1.0.0-alpha.1/", "1.0.0-a.1"] {
            precondition(ReleaseVersion(invalid) == nil)
        }
        let signer = Curve25519.Signing.PrivateKey()
        let key = signer.publicKey.rawRepresentation.base64EncodedString()
        let sample = Data("archive".utf8)
        func record(_ v: String) throws -> [String: String] {
            let payload = try JSONSerialization.data(withJSONObject: ["product": UpdateChecker.product,
                "size": sample.count, "notes": "Alpha / 测试", "sha256": digest(sample), "version": v])
            return ["payload": payload.base64EncodedString(), "signature": try signer.signature(for: payload).base64EncodedString()]
        }
        func choose(_ records: [[String: String]], _ current: String, _ previews: Bool) throws -> AppUpdateInfo? {
            try UpdateChecker.latest(in: JSONSerialization.data(withJSONObject: records), current: current,
                                     includePreviews: previews, publicKey: key)
        }
        let alpha = try record("0.0.1-alpha.10"), stable = try record("0.0.1"), beta = try record("0.0.2-beta.1")
        let next = try choose([alpha], "0.0.1-alpha.2", true)
        precondition(next?.version.text == "0.0.1-alpha.10")
        try next!.checkArchive(sample)
        do { try next!.checkArchive(Data("invalid".utf8)); fatalError() } catch UpdateFailure.integrity {}
        let disabled = try choose([alpha], "0.0.1-alpha.2", false)
        let promoted = try choose([stable, alpha], "0.0.1-alpha.2", true)
        let test = try choose([stable, beta], "0.0.1", true)
        let release = try choose([beta, stable], "0.0.1-rc.1", false)
        let older = try choose([beta, stable], "0.0.2-rc.1", true)
        precondition(disabled == nil && promoted?.version.text == "0.0.1" && test?.version.text == "0.0.2-beta.1")
        precondition(release?.version.text == "0.0.1" && older == nil)
        var altered = alpha
        altered["payload"] = stable["payload"]
        do { _ = try choose([altered], "0.0.0", true); fatalError() } catch UpdateFailure.invalidFeed {}
        precondition(Data(base64Encoded: UpdateChecker.publicKey)?.count == 32)
        print("PASS: alpha/beta/rc/stable ordering, opt-out, no downgrade, signatures and archive SHA-256")

        let suite = "UpdateTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let updater = SoftwareUpdater(defaults: defaults)
        precondition(updater.activeSource == nil && updater.includePreviews && updater.automaticChecks && !updater.installOnQuit)
        precondition(UpdateSource.allCases == [.github, .ghProxy, .ghproxyNet])
        precondition(UpdateSource(rawValue: "ghfast.top") == nil)
        precondition(UpdateSource.ordered(preferring: .ghProxy) == [.ghProxy, .github, .ghproxyNet])
        for source in UpdateSource.allCases {
            let zip = source.archiveURL(versions[0])
            for url in [source.feedURL, zip] {
                precondition(source.allows(url))
                precondition(UpdateSource.allCases.filter { $0.allows(url) } == [source])
                if source != .github { precondition(url.absoluteString.hasPrefix("https://\(source.rawValue)/https://")) }
            }
            precondition(!source.allows(URL(string: "http://\(source.rawValue)/")!))
            precondition(!source.allows(URL(string: "https://\(source.rawValue).example.com/")!))
        }
        updater.installOnQuit = true
        updater.automaticChecks = false
        updater.includePreviews = false
        let reloaded = SoftwareUpdater(defaults: defaults)
        precondition(!reloaded.installOnQuit && !reloaded.automaticChecks && !reloaded.includePreviews)
        print("PASS: three update routes, redirect policy, preference persistence")

        let validFeed = try JSONSerialization.data(withJSONObject: [stable, alpha])
        // Auto-race skips 503 and tampered feeds and picks the healthy source.
        let raced = try await UpdateChecker.check(current: "0.0.1-alpha.2", includePreviews: true, publicKey: key) { source in
            switch source {
            case .github: throw UpdateFailure.http(503)
            case .ghProxy: return Data("not-a-signed-feed".utf8)
            case .ghproxyNet: return validFeed
            }
        }
        precondition(raced.source == .ghproxyNet && raced.update?.version.text == "0.0.1")

        // Auto-race picks the fastest healthy source without waiting for a stalled source.
        let t0 = Date()
        let fastest = try await UpdateChecker.check(current: "0.0.1-alpha.2", includePreviews: true, publicKey: key) { source in
            switch source {
            case .github:
                try await Task.sleep(for: .seconds(5))
                return validFeed
            case .ghProxy:
                return validFeed
            case .ghproxyNet:
                try await Task.sleep(for: .seconds(5))
                return validFeed
            }
        }
        precondition(fastest.source == .ghProxy && Date().timeIntervalSince(t0) < 1.5)

        // All sources failing surfaces the failure.
        do {
            _ = try await UpdateChecker.check(current: "0.0.1-alpha.2", includePreviews: true, publicKey: key) { _ in
                throw UpdateFailure.http(503)
            }
            fatalError("Expected failure when every source fails")
        } catch UpdateFailure.http(503) {}

        // Download tries preferredSource first, falls back across 503 and corrupted data, and resets progress.
        final class DownloadTracker: @unchecked Sendable {
            private let lock = NSLock()
            var tried: [UpdateSource] = []
            var progressEvents: [Double] = []
            func recordSource(_ s: UpdateSource) { lock.withLock { tried.append(s) } }
            func recordProgress(_ p: Double) { lock.withLock { progressEvents.append(p) } }
        }
        let tracker = DownloadTracker()
        let downloaded = try await UpdateChecker.download(raced.update!, preferredSource: .ghProxy, progress: {
            tracker.recordProgress($0)
        }) { source, report in
            tracker.recordSource(source)
            switch source {
            case .ghProxy:
                report(0.4)
                throw UpdateFailure.http(503)
            case .github:
                report(0.7)
                return Data("corrupt".utf8)
            case .ghproxyNet:
                report(0.5)
                return sample
            }
        }
        precondition(downloaded.source == .ghproxyNet && downloaded.data == sample)
        precondition(tracker.tried == [.ghProxy, .github, .ghproxyNet])
        precondition(tracker.progressEvents == [0.4, 0.0, 0.7, 0.0, 0.5])
        print("PASS: automatic source race, failover on 503/corruption, download fallback")

        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let target = root.appendingPathComponent("Test App.app")
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        let marker = target.appendingPathComponent("previous")
        try sample.write(to: marker)
        let replacement = root.appendingPathComponent("new.app")
        try fm.createDirectory(at: replacement, withIntermediateDirectories: false)
        try UpdateInstaller.exchange(target, replacement)
        precondition(!fm.fileExists(atPath: marker.path))
        try UpdateInstaller.exchange(target, replacement)
        precondition(fm.fileExists(atPath: marker.path))
        print("PASS: atomic bundle exchange and rollback in an isolated directory")
        if CommandLine.arguments.count == 3 {
            let archive = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
            let version = ReleaseVersion(CommandLine.arguments[2])!
            let item = AppUpdateInfo(version: version, notes: "", size: archive.count, sha256: digest(archive))
            let update = try UpdateInstaller.stage(archive, item: item, destination: target)
            defer { update.discard() }
            try UpdateInstaller.exchange(target, update.candidate)
            try UpdateInstaller.validate(target, version: version)
            try UpdateInstaller.exchange(target, update.candidate)
            precondition(fm.fileExists(atPath: marker.path))
            print("PASS: release ZIP extraction, Developer ID, bundle ID, version, Gatekeeper and replacement")
        }
    }
}
