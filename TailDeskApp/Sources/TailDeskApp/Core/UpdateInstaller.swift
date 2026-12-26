import Darwin
import Foundation

/// Staging stays on the destination volume. The existing bundle is never
/// removed first, and no privileged helper or downloaded script is run.
struct PreparedUpdate: Sendable {
    let directory: URL
    let destination: URL
    let version: ReleaseVersion
    var candidate: URL { directory.appendingPathComponent("TailDesk.app") }
    func discard() { try? FileManager.default.removeItem(at: directory) }
}

enum UpdateInstaller {
    private static let requirement = "anchor apple generic and identifier \"\(UpdateChecker.bundleID)\" and certificate leaf[subject.OU] = \"J24Y9W38D8\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateFailure.invalidApp }
    }

    static func validate(_ app: URL, version: ReleaseVersion, assess: Bool = true) throws {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        guard app.resolvingSymlinksInPath().standardizedFileURL.path == app.standardizedFileURL.path,
              let plist = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == UpdateChecker.bundleID,
              info["TailDeskVersion"] as? String == version.text,
              info["CFBundleExecutable"] as? String == "TailDesk",
              let minimum = info["LSMinimumSystemVersion"] as? String,
              minimum.compare(osVersion, options: .numeric) != .orderedDescending
        else { throw UpdateFailure.invalidApp }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R=" + requirement, app.path])
        if assess { try run("/usr/sbin/spctl", ["--assess", "--type", "execute", app.path]) }
    }

    static func stage(_ archive: Data, item: AppUpdateInfo, destination: URL) throws -> PreparedUpdate {
        try item.checkArchive(archive)
        let manager = FileManager.default
        let target = destination.resolvingSymlinksInPath().standardizedFileURL
        let parent = target.deletingLastPathComponent()
        guard target.pathExtension == "app", !target.path.contains("/AppTranslocation/"),
              manager.isWritableFile(atPath: parent.path), manager.isWritableFile(atPath: target.path)
        else { throw UpdateFailure.notWritable }
        let dir = parent.appendingPathComponent(".TailDesk-update-" + UUID().uuidString, isDirectory: true)
        let prepared = PreparedUpdate(directory: dir, destination: target, version: item.version)
        try manager.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let file = dir.appendingPathComponent("release.zip")
            try archive.write(to: file, options: .withoutOverwriting)
            try run("/usr/bin/ditto", ["-x", "-k", file.path, dir.path])
            try manager.removeItem(at: file)
            try validate(prepared.candidate, version: item.version)
            return prepared
        } catch {
            prepared.discard()
            throw error
        }
    }

    static func exchange(_ first: URL, _ second: URL) throws {
        guard renamex_np(first.path, second.path, UInt32(RENAME_SWAP)) == 0 else { throw UpdateFailure.replace }
    }

    static func install(_ prepared: PreparedUpdate, restart: Bool) throws {
        let installed = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
        guard installed == prepared.destination, Bundle.main.bundleIdentifier == UpdateChecker.bundleID,
              let current = ReleaseVersion(HostEnvironment.appVersion), current < prepared.version else {
            throw UpdateFailure.invalidApp
        }
        // Recheck the staged code at the point of use, not just at download time.
        try validate(prepared.candidate, version: prepared.version, assess: false)
        try exchange(installed, prepared.candidate)
        if restart {
            // Launch through LaunchServices (`/usr/bin/open -n`) instead of direct posix_spawn
            // so macOS TCC assigns a fresh responsible process rooted at `/Applications/TailDesk.app`
            // rather than inheriting the retiring process's path (which is about to move to Trash
            // and would trigger ScreenCaptureKit -3801 once Trash is emptied).
            do {
                try run("/usr/bin/open", ["-n", installed.path, "--args", "--after-update", String(getpid())])
            } catch {
                do { try exchange(installed, prepared.candidate) } catch { throw UpdateFailure.rollback }
                throw UpdateFailure.replace
            }
        }
        // Retain the previous copy in Trash for manual recovery, never an
        // executable backup alongside the installed app in /Applications.
        if (try? FileManager.default.trashItem(at: prepared.candidate, resultingItemURL: nil)) != nil {
            prepared.discard()
        }
    }

    static func waitForPreviousInstance() {
        let args = CommandLine.arguments
        guard let flagIdx = args.firstIndex(of: "--after-update"),
              flagIdx + 1 < args.count,
              let pid = Int32(args[flagIdx + 1]),
              pid > 1, pid != getpid() else { return }
        // Let the previous process release its listener before starting the host.
        for _ in 0..<200 {
            if kill(pid, 0) != 0 && errno == ESRCH { break }
            usleep(50_000)
        }
    }
}
