import Foundation

struct AppUpdateInfo: Sendable {
    let latestVersion: String
    let releaseURL: URL
    let releaseNotes: String
    let isUpdateAvailable: Bool
}

/// Pure-Swift GitHub Releases update checker (zero external dependencies).
enum UpdateChecker {
    private static let apiURL = URL(string: "https://api.github.com/repos/tyuan511/TailDesk/releases/latest")!
    static let releasesPageURL = URL(string: "https://github.com/tyuan511/TailDesk/releases")!

    static func checkForUpdates(currentVersion: String = HostEnvironment.appVersion) async -> Result<AppUpdateInfo, TailDeskError> {
        var req = URLRequest(url: apiURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8.0)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("TailDesk/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 {
                return .success(AppUpdateInfo(
                    latestVersion: currentVersion,
                    releaseURL: releasesPageURL,
                    releaseNotes: L10n.t("No published release yet.", "尚无正式发布版本。"),
                    isUpdateAvailable: false
                ))
            }
            guard code == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = obj["tag_name"] as? String else {
                return .failure(TailDeskError(message: L10n.t("Update check failed (HTTP \(code))", "检查更新失败 (HTTP \(code))")))
            }
            let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            let htmlURL = (obj["html_url"] as? String).flatMap(URL.init(string:)) ?? releasesPageURL
            let notes = (obj["body"] as? String) ?? ""
            let isNewer = compareSemver(latest, currentVersion) > 0
            return .success(AppUpdateInfo(
                latestVersion: latest,
                releaseURL: htmlURL,
                releaseNotes: notes,
                isUpdateAvailable: isNewer
            ))
        } catch {
            return .failure(TailDeskError(message: error.localizedDescription))
        }
    }

    private static func compareSemver(_ a: String, _ b: String) -> Int {
        let pa = a.split(separator: ".").compactMap { Int($0.prefix(while: \.isNumber)) }
        let pb = b.split(separator: ".").compactMap { Int($0.prefix(while: \.isNumber)) }
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va < vb ? -1 : 1 }
        }
        return 0
    }
}
