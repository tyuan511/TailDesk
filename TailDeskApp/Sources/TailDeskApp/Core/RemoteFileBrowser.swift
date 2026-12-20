import Foundation

/// Host-side remote file system helper supporting directory listing, folder creation,
/// moving to Trash, and sandboxed/canonicalized path resolution for the Remote File Browser.
enum RemoteFileBrowserHost {
    private static let maxDirectoryEntries = 2_000

    private static var allowedRootURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL
    }

    private static var blockedSubtrees: [URL] {
        let home = allowedRootURL
        return [
            home.appendingPathComponent("Library/Application Support/TailDesk").resolvingSymlinksInPath().standardizedFileURL,
            home.appendingPathComponent(".ssh").resolvingSymlinksInPath().standardizedFileURL,
            home.appendingPathComponent(".gnupg").resolvingSymlinksInPath().standardizedFileURL,
            home.appendingPathComponent(".aws").resolvingSymlinksInPath().standardizedFileURL,
            home.appendingPathComponent("Library/Keychains").resolvingSymlinksInPath().standardizedFileURL,
        ]
    }

    private static func isInside(_ url: URL, root: URL) -> Bool {
        let p = url.path
        let r = root.path.hasSuffix("/") ? String(root.path.dropLast()) : root.path
        return p == r || p.hasPrefix(r + "/")
    }

    private static func isBlocked(_ url: URL) -> Bool {
        for blocked in blockedSubtrees where isInside(url, root: blocked) {
            return true
        }
        return false
    }

    /// Resolves and canonicalizes a user-supplied path while enforcing home-directory confinement
    /// and denying sensitive credential/key directories (including TailDesk's own device private key).
    static func resolveSafePath(_ raw: String, allowNonExistentLeaf: Bool = false) -> Result<URL, TailDeskError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = allowedRootURL
        let candidate: URL
        if trimmed.isEmpty || trimmed == "~" {
            candidate = root
        } else if trimmed.hasPrefix("~/") {
            candidate = root.appendingPathComponent(String(trimmed.dropFirst(2))).standardizedFileURL
        } else {
            candidate = URL(fileURLWithPath: trimmed).standardizedFileURL
        }

        let resolved: URL
        let fm = FileManager.default
        if allowNonExistentLeaf && !fm.fileExists(atPath: candidate.path) {
            // Walk up to the deepest existing ancestor so nested symlinks (e.g. ~/link/a/b) are fully canonicalized.
            var cursor = candidate
            var suffix: [String] = []
            while !fm.fileExists(atPath: cursor.path) && cursor.path != "/" {
                let comp = cursor.lastPathComponent
                if comp == ".." || comp.isEmpty {
                    return .failure(TailDeskError(message: L10n.t("Invalid path component", "路径包含非法组件")))
                }
                suffix.append(comp)
                cursor = cursor.deletingLastPathComponent()
            }
            var canon = cursor.resolvingSymlinksInPath().standardizedFileURL
            guard isInside(canon, root: root), !isBlocked(canon) else {
                return .failure(TailDeskError(message: L10n.t("Access denied: protected or out-of-bounds ancestor directory", "拒绝访问：父目录超出主目录或受保护")))
            }
            for comp in suffix.reversed() {
                canon = canon.appendingPathComponent(comp)
            }
            resolved = canon.standardizedFileURL
        } else {
            resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        }

        guard isInside(resolved, root: root) else {
            return .failure(TailDeskError(message: L10n.t("Access denied: path is outside the user's home directory", "拒绝访问：路径超出当前用户主目录范围")))
        }
        guard !isBlocked(resolved) else {
            return .failure(TailDeskError(message: L10n.t("Access denied: protected system or credential directory", "拒绝访问：受保护的凭证或系统目录")))
        }
        return .success(resolved)
    }

    static func resolvePath(_ raw: String) -> URL {
        switch resolveSafePath(raw) {
        case .success(let url): return url
        case .failure: return allowedRootURL
        }
    }

    static func listDirectory(path raw: String) -> (resolvedPath: String, entries: [RemoteFileEntry], error: String?) {
        let url: URL
        switch resolveSafePath(raw) {
        case .success(let u): url = u
        case .failure(let err): return (allowedRootURL.path, [], err.localizedDescription)
        }
        let fm = FileManager.default
        do {
            let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isHiddenKey]
            let items = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
            var result: [RemoteFileEntry] = []
            result.reserveCapacity(min(items.count, maxDirectoryEntries))
            for item in items {
                let canon = item.resolvingSymlinksInPath().standardizedFileURL
                if !isInside(canon, root: allowedRootURL) || isBlocked(canon) { continue }
                let vals = try? item.resourceValues(forKeys: Set(keys))
                let isDir = vals?.isDirectory ?? false
                let size = UInt64(max(0, vals?.fileSize ?? 0))
                let mod = UInt64(max(0, vals?.contentModificationDate?.timeIntervalSince1970 ?? 0))
                result.append(RemoteFileEntry(
                    name: item.lastPathComponent,
                    path: item.path,
                    isDirectory: isDir,
                    size: size,
                    modifiedAt: mod
                ))
            }
            result.sort { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            if result.count > maxDirectoryEntries {
                result = Array(result.prefix(maxDirectoryEntries))
            }
            return (url.path, result, nil)
        } catch {
            return (url.path, [], error.localizedDescription)
        }
    }

    static func makeDirectory(at rawPath: String) -> String? {
        let url: URL
        switch resolveSafePath(rawPath, allowNonExistentLeaf: true) {
        case .success(let u): url = u
        case .failure(let err): return err.localizedDescription
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    static func trashItem(at rawPath: String) -> String? {
        let url: URL
        switch resolveSafePath(rawPath) {
        case .success(let u): url = u
        case .failure(let err): return err.localizedDescription
        }
        guard url.path != allowedRootURL.path else {
            return L10n.t("Cannot delete the home directory", "不能删除主目录")
        }
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
