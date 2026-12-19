import AppKit
import CryptoKit
import Foundation

/// Bidirectional clipboard sync (text + PNG image) over the existing `control` DataChannel.
/// Uses `NSPasteboard.changeCount` polling + SHA-256 deduplication to prevent echo loops,
/// and chunks large payloads (<= 24 KB raw / ~32 KB base64) to stay safely within SCTP limits.
@MainActor
final class ClipboardSync {
    var enabled: Bool = true
    var onSendControlJSON: ((String) -> Void)?
    var onSyncNotice: ((String) -> Void)?

    private static let inlineTextLimit = 16 * 1024
    private static let rawChunkSize = 24 * 1024
    private static let maxPayloadBytes = 12 * 1024 * 1024

    private var timer: Timer?
    private var lastObservedChangeCount: Int = NSPasteboard.general.changeCount
    private var lastAppliedHash: String = ""
    private var lastSentHash: String = ""
    private var sendTask: Task<Void, Never>?

    private struct IncomingTransfer {
        let id: String
        let kind: String
        let hash: String
        let totalChunks: Int
        let totalBytes: Int
        var chunks: [Int: String]
    }
    private var incoming: [String: IncomingTransfer] = [:]

    func start() {
        stop()
        // Baseline current clipboard so connecting doesn't immediately overwrite the peer's clipboard.
        lastObservedChangeCount = NSPasteboard.general.changeCount
        lastAppliedHash = currentClipboardHash() ?? ""
        lastSentHash = lastAppliedHash

        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollLocalPasteboard()
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        sendTask?.cancel()
        sendTask = nil
        incoming.removeAll()
    }

    func handleControlMessage(type: String, obj: [String: Any]) {
        guard enabled else { return }

        switch type {
        case "clipboard_text":
            guard let text = obj["text"] as? String else { return }
            let hash = (obj["hash"] as? String) ?? sha256Hex(Data(text.utf8))
            applyRemoteText(text, hash: hash)

        case "clipboard_begin":
            guard let id = obj["id"] as? String,
                  let kind = obj["kind"] as? String,
                  let hash = obj["hash"] as? String,
                  let totalChunks = (obj["total_chunks"] as? NSNumber)?.intValue,
                  let totalBytes = (obj["total_bytes"] as? NSNumber)?.intValue,
                  totalChunks > 0, totalBytes > 0, totalBytes <= Self.maxPayloadBytes else { return }
            incoming[id] = IncomingTransfer(
                id: id,
                kind: kind,
                hash: hash,
                totalChunks: totalChunks,
                totalBytes: totalBytes,
                chunks: [:]
            )
            // Keep memory bounded if a transfer is abandoned.
            if incoming.count > 4 {
                if let oldestKey = incoming.keys.first(where: { $0 != id }) {
                    incoming.removeValue(forKey: oldestKey)
                }
            }

        case "clipboard_chunk":
            guard let id = obj["id"] as? String,
                  let idx = (obj["index"] as? NSNumber)?.intValue,
                  let data = obj["data"] as? String,
                  var xfer = incoming[id] else { return }
            xfer.chunks[idx] = data
            incoming[id] = xfer

        case "clipboard_end":
            guard let id = obj["id"] as? String,
                  let xfer = incoming.removeValue(forKey: id) else { return }
            guard xfer.chunks.count == xfer.totalChunks else { return }

            var assembled = Data()
            assembled.reserveCapacity(xfer.totalBytes)
            for idx in 0..<xfer.totalChunks {
                guard let b64 = xfer.chunks[idx],
                      let part = Data(base64Encoded: b64) else { return }
                assembled.append(part)
            }
            guard sha256Hex(assembled) == xfer.hash else { return }

            if xfer.kind == "text", let text = String(data: assembled, encoding: .utf8) {
                applyRemoteText(text, hash: xfer.hash)
            } else if xfer.kind == "png" {
                applyRemotePNG(assembled, hash: xfer.hash)
            }

        default:
            break
        }
    }

    private func pollLocalPasteboard() {
        guard enabled else { return }
        let pb = NSPasteboard.general
        let cc = pb.changeCount
        guard cc != lastObservedChangeCount else { return }
        lastObservedChangeCount = cc

        // Avoid syncing local file URLs as empty text.
        if let types = pb.types, types.contains(.fileURL), !types.contains(.string) {
            return
        }

        // Prefer image when the clipboard explicitly contains a screenshot/image (without text or with TIFF/PNG).
        if let pngData = readClipboardPNG(pb) {
            guard pngData.count <= Self.maxPayloadBytes else { return }
            let hash = sha256Hex(pngData)
            guard hash != lastAppliedHash, hash != lastSentHash else { return }
            lastSentHash = hash
            sendChunked(kind: "png", data: pngData, hash: hash)
            onSyncNotice?(L10n.t("Synced local clipboard image (\(formatBytes(pngData.count)))", "已同步本地图片剪贴板 (\(formatBytes(pngData.count)))"))
            return
        }

        if let text = pb.string(forType: .string), !text.isEmpty {
            let data = Data(text.utf8)
            guard data.count <= Self.maxPayloadBytes else { return }
            let hash = sha256Hex(data)
            guard hash != lastAppliedHash, hash != lastSentHash else { return }
            lastSentHash = hash

            if data.count <= Self.inlineTextLimit {
                emitJSON([
                    "type": "clipboard_text",
                    "hash": hash,
                    "text": text,
                ])
            } else {
                sendChunked(kind: "text", data: data, hash: hash)
            }
            onSyncNotice?(L10n.t("Synced local clipboard text (\(text.count) chars)", "已同步本地文本剪贴板 (\(text.count) 字)"))
        }
    }

    private func sendChunked(kind: String, data: Data, hash: String) {
        sendTask?.cancel()
        let transferID = UUID().uuidString
        let chunkSize = Self.rawChunkSize
        let totalBytes = data.count
        let totalChunks = (totalBytes + chunkSize - 1) / chunkSize

        var chunks: [String] = []
        chunks.reserveCapacity(totalChunks)
        var offset = 0
        while offset < totalBytes {
            let end = min(totalBytes, offset + chunkSize)
            chunks.append(data[offset..<end].base64EncodedString())
            offset = end
        }

        emitJSON([
            "type": "clipboard_begin",
            "id": transferID,
            "kind": kind,
            "hash": hash,
            "total_chunks": totalChunks,
            "total_bytes": totalBytes,
        ])

        sendTask = Task { @MainActor [weak self] in
            for (idx, b64) in chunks.enumerated() {
                if Task.isCancelled { return }
                self?.emitJSON([
                    "type": "clipboard_chunk",
                    "id": transferID,
                    "index": idx,
                    "data": b64,
                ])
                if chunks.count > 2 {
                    try? await Task.sleep(for: .milliseconds(2))
                }
            }
            if !Task.isCancelled {
                self?.emitJSON([
                    "type": "clipboard_end",
                    "id": transferID,
                ])
            }
        }
    }

    private func applyRemoteText(_ text: String, hash: String) {
        guard hash != lastAppliedHash else { return }
        lastAppliedHash = hash
        lastSentHash = hash

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastObservedChangeCount = pb.changeCount
        onSyncNotice?(L10n.t("Received remote clipboard text (\(text.count) chars)", "已接收远端文本剪贴板 (\(text.count) 字)"))
    }

    private func applyRemotePNG(_ data: Data, hash: String) {
        guard hash != lastAppliedHash, NSImage(data: data) != nil else { return }
        lastAppliedHash = hash
        lastSentHash = hash

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setData(data, forType: .png)
        lastObservedChangeCount = pb.changeCount
        onSyncNotice?(L10n.t("Received remote clipboard image (\(formatBytes(data.count)))", "已接收远端图片剪贴板 (\(formatBytes(data.count)))"))
    }

    private func readClipboardPNG(_ pb: NSPasteboard) -> Data? {
        // If clipboard has plain text AND no explicit PNG/TIFF (common in browsers/editors), prefer text.
        let types = pb.types ?? []
        let hasImage = types.contains(.png) || types.contains(.tiff)
        if !hasImage { return nil }
        // If it's a web/editor snippet that also contains plain text + tiny icon, prefer text unless PNG was directly copied.
        if types.contains(.string) && !types.contains(.png) {
            return nil
        }

        if let png = pb.data(forType: .png), !png.isEmpty {
            return png
        }
        if let tiff = pb.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            return png
        }
        return nil
    }

    private func currentClipboardHash() -> String? {
        let pb = NSPasteboard.general
        if let png = readClipboardPNG(pb) {
            return sha256Hex(png)
        }
        if let text = pb.string(forType: .string), !text.isEmpty {
            return sha256Hex(Data(text.utf8))
        }
        return nil
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func emitJSON(_ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else { return }
        onSendControlJSON?(str)
    }

    private func formatBytes(_ n: Int) -> String {
        if n >= 1024 * 1024 {
            return String(format: "%.1f MB", Double(n) / (1024 * 1024))
        }
        return String(format: "%.0f KB", Double(n) / 1024)
    }
}
