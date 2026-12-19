import Foundation

/// Host-side remote file system helper supporting directory listing, folder creation,
/// moving to Trash, and safe path resolution for the Remote File Browser.
enum RemoteFileBrowserHost {
    static func resolvePath(_ raw: String) -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let home = FileManager.default.homeDirectoryForCurrentUser
        if trimmed.isEmpty || trimmed == "~" {
            return home
        }
        if trimmed.hasPrefix("~/") {
            return home.appendingPathComponent(String(trimmed.dropFirst(2))).standardizedFileURL
        }
        return URL(fileURLWithPath: trimmed).standardizedFileURL
    }

    static func listDirectory(path raw: String) -> (resolvedPath: String, entries: [RemoteFileEntry], error: String?) {
        let url = resolvePath(raw)
        let fm = FileManager.default
        do {
            let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isHiddenKey]
            let items = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
            var result: [RemoteFileEntry] = []
            result.reserveCapacity(items.count)
            for item in items {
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
            return (url.path, result, nil)
        } catch {
            return (url.path, [], error.localizedDescription)
        }
    }

    static func makeDirectory(at rawPath: String) -> String? {
        let url = resolvePath(rawPath)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    static func trashItem(at rawPath: String) -> String? {
        let url = resolvePath(rawPath)
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
