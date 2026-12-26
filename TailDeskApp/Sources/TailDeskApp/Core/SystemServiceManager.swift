import AppKit
import CryptoKit
import Foundation

/// Shared non-secret host configuration synchronized to `/Library/Application Support/TailDesk/`
/// so the pre-login `LoginWindow` agent serves the exact same ports, access policy, and unlock
/// authorization as the user's logged-in desktop session.
struct SystemHostServiceConfig: Codable, Equatable, Sendable {
    var hostPort: UInt16
    var hostUDPPort: UInt16
    var allowRemoteUnlock: Bool
    var headlessVirtualDisplay: Bool
    var hostAccessPolicy: HostAccessPolicy
    var trustedPeersHash: String? = nil
}

struct SystemServiceStatus: Equatable, Sendable {
    let loginWindowAgentInstalled: Bool
    let aquaAgentInstalled: Bool
    let configSynced: Bool
    let appInApplications: Bool
    let needsSync: Bool

    var isInstalled: Bool {
        loginWindowAgentInstalled && aquaAgentInstalled
    }
}

/// Manages macOS system-level LaunchAgents for unattended `LoginWindow` + `Aqua` hosting:
/// - `/Library/LaunchAgents/dev.fastvibe.taildesk.loginwindow.plist` (`LimitLoadToSessionType = LoginWindow`)
/// - `/Library/LaunchAgents/dev.fastvibe.taildesk.agent.plist` (`LimitLoadToSessionType = Aqua`)
/// - `/Library/Application Support/TailDesk/` (shared root-owned identity, trusted peers, and host config)
@MainActor
enum SystemServiceManager {
    static let supportDirectory = "/Library/Application Support/TailDesk"
    static let identityFilePath = "\(supportDirectory)/device_identity.ed25519"
    static let trustedPeersFilePath = "\(supportDirectory)/trusted_peers.json"
    static let configFilePath = "\(supportDirectory)/host_service_config.json"

    static let loginWindowLabel = "dev.fastvibe.taildesk.loginwindow"
    static let aquaLabel = "dev.fastvibe.taildesk.agent"
    static let loginWindowPlistPath = "/Library/LaunchAgents/\(loginWindowLabel).plist"
    static let aquaPlistPath = "/Library/LaunchAgents/\(aquaLabel).plist"
    static let canonicalAppPath = "/Applications/TailDesk.app"
    static let canonicalBinaryPath = "\(canonicalAppPath)/Contents/MacOS/TailDesk"

    static func peersDigest(_ peers: [TrustedPeerRecord]) -> String {
        let canonical = peers
            .sorted { $0.deviceID < $1.deviceID }
            .map { "\($0.deviceID):\($0.pubKeyB64)" }
            .joined(separator: "\n")
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func currentStatus(
        liveConfig: SystemHostServiceConfig? = nil,
        trustedPeers: [TrustedPeerRecord]? = nil
    ) -> SystemServiceStatus {
        let fm = FileManager.default
        let lw = fm.fileExists(atPath: loginWindowPlistPath)
        let aq = fm.fileExists(atPath: aquaPlistPath)
        let cfgExists = fm.fileExists(atPath: configFilePath)
        let inApps = fm.isExecutableFile(atPath: canonicalBinaryPath)
        var needsSync = false
        if lw && aq {
            if let synced = loadSyncedConfig() {
                if var expected = liveConfig {
                    if let peers = trustedPeers {
                        expected.trustedPeersHash = peersDigest(peers)
                    }
                    needsSync = (synced != expected)
                }
            } else {
                needsSync = true
            }
        }
        return SystemServiceStatus(
            loginWindowAgentInstalled: lw,
            aquaAgentInstalled: aq,
            configSynced: cfgExists,
            appInApplications: inApps,
            needsSync: needsSync
        )
    }

    static func loadSyncedConfig() -> SystemHostServiceConfig? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: configFilePath)),
              let cfg = try? JSONDecoder().decode(SystemHostServiceConfig.self, from: data) else {
            return nil
        }
        return cfg
    }

    /// Installs (or updates & re-syncs) the LoginWindow + Aqua LaunchAgents and syncs the host's
    /// Ed25519 identity, trusted peers, and host service config using macOS native admin approval.
    static func installOrSync(
        identity: DeviceIdentityManager,
        trustedPeers: [TrustedPeerRecord],
        config: SystemHostServiceConfig
    ) async -> Result<Void, NSError> {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: canonicalBinaryPath) else {
            return .failure(NSError(
                domain: "TailDesk.SystemService",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: L10n.t(
                    "Please move TailDesk.app into /Applications before installing the System Service.",
                    "请先将 TailDesk.app 移入「应用程序 (/Applications)」目录后再安装系统后台服务。"
                )]
            ))
        }

        let staging = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("taildesk-svc-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return .failure(error as NSError)
        }
        defer { try? fm.removeItem(at: staging) }

        let stageIdentity = staging.appendingPathComponent("device_identity.ed25519")
        let stagePeers = staging.appendingPathComponent("trusted_peers.json")
        let stageConfig = staging.appendingPathComponent("host_service_config.json")
        let stageLWPlist = staging.appendingPathComponent("\(loginWindowLabel).plist")
        let stageAquaPlist = staging.appendingPathComponent("\(aquaLabel).plist")

        do {
            // Stage identity key with strict 0600 permissions before privileged root install.
            let keyRaw = identity.privateKey.rawRepresentation
            try keyRaw.write(to: stageIdentity, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stageIdentity.path)

            let peersData = try JSONEncoder().encode(trustedPeers)
            try peersData.write(to: stagePeers, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stagePeers.path)

            var stampedConfig = config
            stampedConfig.trustedPeersHash = peersDigest(trustedPeers)
            let cfgData = try JSONEncoder().encode(stampedConfig)
            try cfgData.write(to: stageConfig, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: stageConfig.path)

            try makeLoginWindowPlist().write(to: stageLWPlist, atomically: true, encoding: .utf8)
            try makeAquaAgentPlist().write(to: stageAquaPlist, atomically: true, encoding: .utf8)
        } catch {
            return .failure(error as NSError)
        }

        let uid = getuid()
        let cmd = [
            "set -e",
            "install -d -m 755 -o root -g wheel \(shellQuote(supportDirectory))",
            "install -m 600 -o root -g wheel \(shellQuote(stageIdentity.path)) \(shellQuote(identityFilePath))",
            "install -m 600 -o root -g wheel \(shellQuote(stagePeers.path)) \(shellQuote(trustedPeersFilePath))",
            "install -m 644 -o root -g wheel \(shellQuote(stageConfig.path)) \(shellQuote(configFilePath))",
            "install -m 644 -o root -g wheel \(shellQuote(stageLWPlist.path)) \(shellQuote(loginWindowPlistPath))",
            "install -m 644 -o root -g wheel \(shellQuote(stageAquaPlist.path)) \(shellQuote(aquaPlistPath))",
            // Ensure Aqua agent is registered for future logins without killing the active app right now.
            "launchctl enable gui/\(uid)/\(aquaLabel) >/dev/null 2>&1 || true",
        ].joined(separator: "; ")

        return await runPrivilegedShell(cmd)
    }

    static func uninstall() async -> Result<Void, NSError> {
        let uid = getuid()
        let cmd = [
            "launchctl bootout gui/\(uid) \(shellQuote(aquaPlistPath)) >/dev/null 2>&1 || true",
            "launchctl bootout loginwindow \(shellQuote(loginWindowPlistPath)) >/dev/null 2>&1 || true",
            "rm -f \(shellQuote(loginWindowPlistPath)) \(shellQuote(aquaPlistPath))",
            "rm -rf \(shellQuote(supportDirectory))",
        ].joined(separator: "; ")
        return await runPrivilegedShell(cmd)
    }

    private static func makeLoginWindowPlist() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(loginWindowLabel)</string>
            <key>LimitLoadToSessionType</key>
            <string>LoginWindow</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(canonicalBinaryPath)</string>
                <string>--loginwindow-host</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <true/>
            <key>ProcessType</key>
            <string>Interactive</string>
        </dict>
        </plist>
        """
    }

    private static func makeAquaAgentPlist() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(aquaLabel)</string>
            <key>LimitLoadToSessionType</key>
            <string>Aqua</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(canonicalBinaryPath)</string>
                <string>--background</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <dict>
                <key>SuccessfulExit</key>
                <false/>
            </dict>
            <key>ProcessType</key>
            <string>Interactive</string>
        </dict>
        </plist>
        """
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func runPrivilegedShell(_ command: String) async -> Result<Void, NSError> {
        await Task.detached(priority: .userInitiated) {
            let escaped = command
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let source = "do shell script \"\(escaped)\" with administrator privileges"
            var errDict: NSDictionary?
            guard let script = NSAppleScript(source: source) else {
                return .failure(NSError(
                    domain: "TailDesk.SystemService",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: L10n.t("Unable to invoke macOS authorization dialog.", "无法调起 macOS 管理员授权弹窗。")]
                ))
            }
            _ = script.executeAndReturnError(&errDict)
            if let errDict {
                let code = (errDict[NSAppleScript.errorNumber] as? Int) ?? -1
                if code == -128 {
                    return .failure(NSError(
                        domain: "TailDesk.SystemService",
                        code: -128,
                        userInfo: [NSLocalizedDescriptionKey: L10n.t("Administrator authorization cancelled.", "已取消管理员授权。")]
                    ))
                }
                let msg = (errDict[NSAppleScript.errorMessage] as? String) ?? L10n.t("Privileged operation failed.", "系统服务配置失败。")
                return .failure(NSError(domain: "TailDesk.SystemService", code: code, userInfo: [NSLocalizedDescriptionKey: msg]))
            }
            return .success(())
        }.value
    }
}
