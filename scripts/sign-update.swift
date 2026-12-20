import CryptoKit
import Foundation

@main
struct SignUpdate {
    static func main() throws {
        let env = ProcessInfo.processInfo.environment
        guard let encoded = env["UPDATE_SIGNING_KEY"], let bytes = Data(base64Encoded: encoded),
              let version = ReleaseVersion(String(CommandLine.arguments.last ?? "")) else {
            throw UpdateFailure.invalidFeed
        }
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: bytes)
        guard key.publicKey.rawRepresentation.base64EncodedString() == UpdateChecker.publicKey else {
            throw UpdateFailure.invalidFeed
        }
        let zip = URL(fileURLWithPath: "dist/TailDesk-\(version.text)-macOS-arm64.zip")
        let data = try Data(contentsOf: zip)
        let notes = try String(contentsOfFile: "dist/release.md", encoding: .utf8)
        let payload = try JSONSerialization.data(withJSONObject: [
            "product": UpdateChecker.product, "version": version.text, "notes": notes,
            "size": data.count, "sha256": SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        ], options: .sortedKeys)
        let record = ["payload": payload.base64EncodedString(),
                      "signature": try key.signature(for: payload).base64EncodedString()]
        // Fail before publishing an update the bundled verifier cannot consume.
        let feed = try JSONSerialization.data(withJSONObject: [record])
        guard feed.count < 250 * 1024,
              let item = try UpdateChecker.latest(in: feed, current: "0.0.0", includePreviews: true)
        else { throw UpdateFailure.invalidFeed }
        try item.checkArchive(data)
        try JSONSerialization.data(withJSONObject: record, options: .sortedKeys)
            .write(to: URL(fileURLWithPath: "dist/update.json"), options: .atomic)
    }
}
