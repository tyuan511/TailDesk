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
    private var assemblyTask: Task<Void, Never>?
    private var localRevision: UInt64 = 0
    private var remoteRevision: UInt64 = 0

    private struct IncomingTransfer: Sendable {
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
        assemblyTask?.cancel()
        assemblyTask = nil
        remoteRevision = 0
        incoming.removeAll()
    }

    func handleControlMessage(type: String, obj: [String: Any]) {
        guard enabled else { return }

        // A short text copy can overtake an image on the paced lane. Never
        // replace the newer clipboard when a previous set of chunks arrives.
        if type == "clipboard_text" || type == "clipboard_begin" {
            if let revision = (obj["revision"] as? NSNumber)?.uint64Value {
                guard revision > remoteRevision else { return }
                remoteRevision = revision
            }
            assemblyTask?.cancel()
            incoming.removeAll(keepingCapacity: true)
        }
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
                  (1...1024).contains(totalChunks), totalBytes > 0, totalBytes <= Self.maxPayloadBytes else { return }
            incoming[id] = IncomingTransfer(
                id: id,
                kind: kind,
                hash: hash,
                totalChunks: totalChunks,
                totalBytes: totalBytes,
                chunks: [:]
            )

        case "clipboard_chunk":
            guard let id = obj["id"] as? String,
                  let idx = (obj["index"] as? NSNumber)?.intValue,
                  let data = obj["data"] as? String,
                  let count = incoming[id]?.totalChunks, (0..<count).contains(idx),
                  data.utf8.count <= 4 * Self.rawChunkSize / 3 else { return }
            incoming[id]?.chunks[idx] = data

        case "clipboard_end":
            guard let id = obj["id"] as? String,
                  let xfer = incoming.removeValue(forKey: id) else { return }
            guard xfer.chunks.count == xfer.totalChunks else { return }

            let changeCount = NSPasteboard.general.changeCount
            assemblyTask = Task.detached(priority: .userInitiated) { [weak self] in
                var assembled = Data()
                assembled.reserveCapacity(xfer.totalBytes)
                for idx in 0..<xfer.totalChunks {
                    guard !Task.isCancelled, let b64 = xfer.chunks[idx],
                          let part = Data(base64Encoded: b64),
                          assembled.count + part.count <= xfer.totalBytes else { return }
                    assembled.append(part)
                }
                guard assembled.count == xfer.totalBytes,
                      self?.sha256Hex(assembled) == xfer.hash else { return }
                await self?.applyTransfer(xfer, data: assembled, changeCount: changeCount)
            }

        default:
            break
        }
    }

    private func applyTransfer(_ transfer: IncomingTransfer, data: Data, changeCount: Int) {
        guard enabled, !Task.isCancelled, NSPasteboard.general.changeCount == changeCount else { return }
        if transfer.kind == "text", let text = String(data: data, encoding: .utf8) {
            applyRemoteText(text, hash: transfer.hash)
        } else if transfer.kind == "rtf" {
            applyRemoteRTF(data, hash: transfer.hash)
        } else if transfer.kind == "png" || transfer.kind == "jpeg" {
            applyRemoteImage(data, kind: transfer.kind, hash: transfer.hash)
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
        if let (imgKind, imgData) = readClipboardImage(pb) {
            if imgData.count > Self.maxPayloadBytes {
                onSyncNotice?(L10n.t("Clipboard image too large (>12 MB), skipped", "剪贴板图片超过 12 MB，已跳过同步"))
                return
            }
            let hash = sha256Hex(imgData)
            guard hash != lastAppliedHash, hash != lastSentHash else { return }
            lastSentHash = hash
            sendChunked(kind: imgKind, data: imgData, hash: hash)
            onSyncNotice?(L10n.t("Synced local clipboard image (\(formatBytes(imgData.count)))", "已同步本地图片剪贴板 (\(formatBytes(imgData.count)))"))
            return
        }

        // Sync rich text (RTF) when copied from Notes/Pages/Keynote/Mail if within limit
        if let rtf = pb.data(forType: .rtf), !rtf.isEmpty, rtf.count <= 2 * 1024 * 1024,
           let plain = pb.string(forType: .string), !plain.isEmpty {
            let hash = sha256Hex(rtf)
            guard hash != lastAppliedHash, hash != lastSentHash else { return }
            lastSentHash = hash
            sendChunked(kind: "rtf", data: rtf, hash: hash)
            onSyncNotice?(L10n.t("Synced local rich text (\(plain.count) chars)", "已同步本地富文本剪贴板 (\(plain.count) 字)"))
            return
        }

        if let text = pb.string(forType: .string), !text.isEmpty {
            let data = Data(text.utf8)
            if data.count > Self.maxPayloadBytes {
                onSyncNotice?(L10n.t("Clipboard text too large (>12 MB), skipped", "剪贴板文本超过 12 MB，已跳过同步"))
                return
            }
            let hash = sha256Hex(data)
            guard hash != lastAppliedHash, hash != lastSentHash else { return }
            lastSentHash = hash

            if data.count <= Self.inlineTextLimit {
                sendTask?.cancel()
                localRevision &+= 1
                emitJSON([
                    "revision": localRevision,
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

        localRevision &+= 1
        emitJSON([
            "type": "clipboard_begin",
            "revision": localRevision,
            "id": transferID,
            "kind": kind,
            "hash": hash,
            "total_chunks": totalChunks,
            "total_bytes": totalBytes,
        ])

        sendTask = Task { @MainActor [weak self] in
            for idx in 0..<totalChunks {
                guard !Task.isCancelled else { return }
                let offset = idx * chunkSize
                let end = min(totalBytes, offset + chunkSize)
                let b64 = data[offset..<end].base64EncodedString()
                self?.emitJSON([
                    "type": "clipboard_chunk",
                    "id": transferID,
                    "index": idx,
                    "data": b64,
                ])
                if totalChunks > 2 {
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

    private func applyRemoteRTF(_ data: Data, hash: String) {
        guard hash != lastAppliedHash else { return }
        lastAppliedHash = hash
        lastSentHash = hash

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setData(data, forType: .rtf)
        if let attr = NSAttributedString(rtf: data, documentAttributes: nil) {
            pb.setString(attr.string, forType: .string)
        }
        lastObservedChangeCount = pb.changeCount
        onSyncNotice?(L10n.t("Received remote rich text clipboard", "已接收远端富文本剪贴板"))
    }

    private func applyRemoteImage(_ data: Data, kind: String, hash: String) {
        guard hash != lastAppliedHash, let img = NSImage(data: data) else { return }
        lastAppliedHash = hash
        lastSentHash = hash

        let pb = NSPasteboard.general
        pb.clearContents()
        if kind == "png" {
            pb.setData(data, forType: .png)
        } else if let tiff = img.tiffRepresentation {
            pb.setData(tiff, forType: .tiff)
        }
        lastObservedChangeCount = pb.changeCount
        onSyncNotice?(L10n.t("Received remote clipboard image (\(formatBytes(data.count)))", "已接收远端图片剪贴板 (\(formatBytes(data.count)))"))
    }

    /// Reads PNG/TIFF image from pasteboard; automatically transcodes oversized (>12MB) PNGs to high-quality JPEG.
    private func readClipboardImage(_ pb: NSPasteboard) -> (kind: String, data: Data)? {
        let types = pb.types ?? []
        let hasImage = types.contains(.png) || types.contains(.tiff)
        if !hasImage { return nil }
        if types.contains(.string) && !types.contains(.png) {
            return nil
        }

        if let png = pb.data(forType: .png), !png.isEmpty {
            if png.count <= Self.maxPayloadBytes {
                return ("png", png)
            }
            if let rep = NSBitmapImageRep(data: png),
               let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]),
               jpg.count <= Self.maxPayloadBytes {
                return ("jpeg", jpg)
            }
            return ("png", png)
        }
        if let tiff = pb.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiff) {
            if let png = rep.representation(using: .png, properties: [:]), png.count <= Self.maxPayloadBytes {
                return ("png", png)
            }
            if let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) {
                return ("jpeg", jpg)
            }
        }
        return nil
    }

    private func currentClipboardHash() -> String? {
        let pb = NSPasteboard.general
        if let (_, imgData) = readClipboardImage(pb) {
            return sha256Hex(imgData)
        }
        if let rtf = pb.data(forType: .rtf), !rtf.isEmpty {
            return sha256Hex(rtf)
        }
        if let text = pb.string(forType: .string), !text.isEmpty {
            return sha256Hex(Data(text.utf8))
        }
        return nil
    }

    nonisolated private func sha256Hex(_ data: Data) -> String {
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
