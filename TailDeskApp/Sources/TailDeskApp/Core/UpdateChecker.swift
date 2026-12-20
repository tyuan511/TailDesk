import CryptoKit
import Foundation

/// Version grammar shared with scripts/version.sh and the update publisher.
struct ReleaseVersion: Comparable, Sendable {
    let text: String
    private let order: [Int]
    var isPreview: Bool { order[3] != 3 }

    init?(_ text: String) {
        func number(_ s: Substring) -> Int? {
            guard !s.isEmpty, s.count == 1 || s.first != "0",
                  s.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(s)
        }
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        let core = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard core.count == 3, let major = number(core[0]), let minor = number(core[1]),
              let patch = number(core[2]) else { return nil }
        var rank = 3, sequence = 0
        if parts.count == 2 {
            let suffix = parts[1].split(separator: ".", omittingEmptySubsequences: false)
            guard suffix.count == 2, let index = ["alpha", "beta", "rc"].firstIndex(of: String(suffix[0])),
                  let n = number(suffix[1]), n > 0 else { return nil }
            rank = index
            sequence = n
        }
        self.text = text
        order = [major, minor, patch, rank, sequence]
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.order.lexicographicallyPrecedes(rhs.order) }
}

enum UpdateSource: String, CaseIterable, Sendable {
    case github, ghfast = "ghfast.top", ghProxy = "gh-proxy.com"

    var title: String { self == .github ? L10n.t("GitHub (official)", "GitHub 官方") : rawValue }
    private var prefix: String { self == .github ? "" : "https://\(rawValue)/" }
    var feedURL: URL {
        URL(string: prefix + "https://raw.githubusercontent.com/tyuan511/TailDesk/update-feed/macos-arm64.json")!
    }
    func archiveURL(_ version: ReleaseVersion) -> URL {
        let v = version.text
        return URL(string: prefix + "https://github.com/tyuan511/TailDesk/releases/download/v\(v)/TailDesk-\(v)-macOS-arm64.zip")!
    }

    func allows(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased(),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return false }
        if self == .github {
            return host == "github.com" || host.hasSuffix(".githubusercontent.com")
        }
        return host == rawValue || host.hasSuffix("." + rawValue)
    }
}

struct AppUpdateInfo: Sendable {
    let version: ReleaseVersion
    let notes: String
    let size: Int
    let sha256: String

    func checkArchive(_ data: Data) throws {
        guard data.count == size, SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256
        else { throw UpdateFailure.integrity }
    }
}

enum UpdateFailure: LocalizedError {
    case invalidFeed, integrity, invalidApp, blockedRedirect, notWritable, replace, rollback, busy, http(Int)

    var errorDescription: String? {
        switch self {
        case .invalidFeed: L10n.t("The update manifest is invalid or its signature could not be verified.", "更新清单无效或签名验证失败。")
        case .integrity: L10n.t("The download does not match the signed release.", "下载内容与签名清单不符。")
        case .invalidApp: L10n.t("Cannot verify the app’s version, developer or notarization.", "无法验证应用版本、开发者签名或公证。")
        case .blockedRedirect: L10n.t("Redirect outside the selected source was blocked.", "已阻止跳转至所选更新源之外的地址。")
        case .notWritable: L10n.t("Move TailDesk to a writable Applications folder and reopen it.", "请将 TailDesk 移至可写的应用程序目录后重新打开。")
        case .replace: L10n.t("Installation failed. Your existing app was kept.", "安装失败，已保留原应用。")
        case .rollback: L10n.t("Could not restart or restore. Reopen TailDesk from Finder.", "重启和恢复失败，请从访达重新打开 TailDesk。")
        case .busy: L10n.t("End sessions and transfers and close any other TailDesk instances first.", "请先结束会话和传输，并关闭其他 TailDesk 实例。")
        case .http(let code): L10n.t("Update source returned HTTP \(code). Retry or choose another source.", "更新源返回 HTTP \(code)，请重试或手动更换更新源。")
        }
    }
}

/// Only the publication key can authorize a version, notes, size and SHA-256.
/// No URL or executable path comes from the feed, including on a mirror.
enum UpdateChecker {
    static let bundleID = "dev.fastvibe.taildesk"
    static let product = bundleID + "/arm64/v1"
    static let publicKey = "9vPRGn+0TpL2nXLrMGXwAel8FQsZn+jnO1RHbPoxrtI="
    private struct Envelope: Decodable { let payload: Data; let signature: Data }
    private struct Manifest: Decodable {
        let product: String
        let version: String
        let notes: String
        let size: Int
        let sha256: String
    }

    static func latest(in data: Data, current: String, includePreviews: Bool,
                       publicKey: String = publicKey) throws -> AppUpdateInfo? {
        let decoder = JSONDecoder()
        guard let installed = ReleaseVersion(current), let raw = Data(base64Encoded: publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
              let records = try? decoder.decode([Envelope].self, from: data), (1...2).contains(records.count)
        else { throw UpdateFailure.invalidFeed }
        var best: AppUpdateInfo?
        for record in records {
            guard key.isValidSignature(record.signature, for: record.payload),
                  let item = try? decoder.decode(Manifest.self, from: record.payload),
                  item.product == product, let version = ReleaseVersion(item.version),
                  (1...64 * 1024 * 1024).contains(item.size), item.sha256.utf8.count == 64,
                  item.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw UpdateFailure.invalidFeed }
            guard includePreviews || !version.isPreview, version > (best?.version ?? installed) else { continue }
            best = AppUpdateInfo(version: version, notes: item.notes, size: item.size, sha256: item.sha256)
        }
        return best
    }

    static func check(source: UpdateSource, current: String, includePreviews: Bool) async throws -> AppUpdateInfo? {
        let data = try await fetch(source.feedURL, source: source, limit: 512 * 1024)
        return try latest(in: data, current: current, includePreviews: includePreviews)
    }

    static func download(_ item: AppUpdateInfo, source: UpdateSource,
                         progress: @escaping @Sendable (Double) -> Void) async throws -> Data {
        try await fetch(source.archiveURL(item.version), source: source, limit: item.size, progress: progress)
    }

    private final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
        let source: UpdateSource
        init(_ source: UpdateSource) { self.source = source }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(request.url.map(source.allows) == true ? request : nil)
        }
    }

    private static func fetch(_ url: URL, source: UpdateSource, limit: Int,
                              progress: (@Sendable (Double) -> Void)? = nil) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = progress == nil ? 30 : 240
        let session = URLSession(configuration: config, delegate: RedirectPolicy(source), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, let final = http.url, source.allows(final),
              !(300..<400).contains(http.statusCode) else { throw UpdateFailure.blockedRedirect }
        guard http.statusCode == 200 else { throw UpdateFailure.http(http.statusCode) }
        guard http.expectedContentLength <= limit else { throw UpdateFailure.integrity }
        var buffer = Data()
        buffer.reserveCapacity(min(limit, 4 * 1024 * 1024))
        for try await byte in bytes {
            guard buffer.count < limit else { throw UpdateFailure.integrity }
            buffer.append(byte)
            if buffer.count.isMultiple(of: 65536) {
                try Task.checkCancellation()
                progress?(Double(buffer.count) / Double(limit))
            }
        }
        try Task.checkCancellation()
        return buffer
    }
}
