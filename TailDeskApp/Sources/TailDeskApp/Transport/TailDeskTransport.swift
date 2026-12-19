import Foundation

enum TransportMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case tailLink = "taillink"
    case webrtc = "webrtc"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .tailLink: "TailLink (Swift UDP)"
        case .webrtc: "WebRTC (Rust str0m)"
        }
    }
}

/// Unified transport facade seamlessly hosting or connecting via either pure-Swift `TailLink`
/// (default: X25519 + AES-256-GCM, 0-RTT XOR FEC, Fast NACK, ABR, writev zero-copy)
/// or legacy Rust `str0m` WebRTC (with automatic client fallback for older hosts).
final class TailDeskTransport: @unchecked Sendable {
    var onState: ((String, String) -> Void)?
    var onVideoFrame: ((Data, Bool, UInt64) -> Void)?
    var onVideoFrameWithMeta: ((Data, Bool, UInt64, UInt32, FrameStageTimestamps?) -> Void)?
    var onKeyframeReq: (() -> Void)?
    var onLTRAck: ((UInt32) -> Void)?
    var onRefreshReq: (() -> Void)?
    var onFrameLost: (() -> Void)?
    var onBitrateUpdate: ((BitrateUpdate) -> Void)?
    var onControlJSON: ((String) -> Void)?
    var onInputJSON: ((String) -> Void)?
    var onFileEventJSON: ((String) -> Void)?
    var onStats: ((SessionStats) -> Void)?
    var onAudioFrame: ((Data) -> Void)?
    var onPairingRequest: ((PendingPairingRequest) -> Void)?
    var onTrustedPeersChanged: (() -> Void)?

    private let tailLink: TailLinkEngine
    private let webrtc = TailDeskBridge()
    private let lock = NSLock()
    private var preferredMode: TransportMode = .tailLink
    private var activeMode: TransportMode = .tailLink
    private var encryptTailLink: Bool = true

    init(identity: DeviceIdentityManager = .shared, trustStore: TrustedPeerStore = .shared) {
        self.tailLink = TailLinkEngine(identity: identity, trustStore: trustStore)
        wire(tailLink, isTailLink: true)
        wire(webrtc, isTailLink: false)
    }

    private func isActive(_ isTailLink: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return (activeMode == .tailLink) == isTailLink
    }

    private func wire(_ eng: TailLinkEngine, isTailLink: Bool) {
        eng.onState = { [weak self] s, m in
            guard let self, self.isActive(isTailLink) else { return }
            self.onState?(s, m)
        }
        eng.onVideoFrame = { [weak self] d, kf, pts in
            guard let self, self.isActive(isTailLink) else { return }
            self.onVideoFrame?(d, kf, pts)
        }
        eng.onVideoFrameWithMeta = { [weak self] d, kf, pts, ltr, timing in
            guard let self, self.isActive(isTailLink) else { return }
            if let cb = self.onVideoFrameWithMeta {
                cb(d, kf, pts, ltr, timing)
            } else {
                self.onVideoFrame?(d, kf, pts)
            }
        }
        eng.onKeyframeReq = { [weak self] in
            guard let self, self.isActive(isTailLink) else { return }
            self.onKeyframeReq?()
        }
        eng.onLTRAck = { [weak self] tok in
            guard let self, self.isActive(isTailLink) else { return }
            self.onLTRAck?(tok)
        }
        eng.onRefreshReq = { [weak self] in
            guard let self, self.isActive(isTailLink) else { return }
            self.onRefreshReq?()
        }
        eng.onFrameLost = { [weak self] in
            guard let self, self.isActive(isTailLink) else { return }
            self.onFrameLost?()
        }
        eng.onBitrateUpdate = { [weak self] u in
            guard let self, self.isActive(isTailLink) else { return }
            self.onBitrateUpdate?(u)
        }
        eng.onControlJSON = { [weak self] j in
            guard let self, self.isActive(isTailLink) else { return }
            self.onControlJSON?(j)
        }
        eng.onInputJSON = { [weak self] j in
            guard let self, self.isActive(isTailLink) else { return }
            self.onInputJSON?(j)
        }
        eng.onFileEventJSON = { [weak self] j in
            guard let self, self.isActive(isTailLink) else { return }
            self.onFileEventJSON?(j)
        }
        eng.onStats = { [weak self] st in
            guard let self, self.isActive(isTailLink) else { return }
            self.onStats?(st)
        }
        eng.onAudioFrame = { [weak self] d in
            guard let self, self.isActive(isTailLink) else { return }
            self.onAudioFrame?(d)
        }
        eng.onPairingRequest = { [weak self] req in
            self?.onPairingRequest?(req)
        }
        eng.onTrustedPeersChanged = { [weak self] in
            self?.onTrustedPeersChanged?()
        }
    }

    private func wire(_ eng: TailDeskBridge, isTailLink: Bool) {
        eng.onState = { [weak self] s, m in
            guard let self, self.isActive(isTailLink) else { return }
            self.onState?(s, m)
        }
        eng.onVideoFrame = { [weak self] d, kf, pts in
            guard let self, self.isActive(isTailLink) else { return }
            self.onVideoFrame?(d, kf, pts)
        }
        eng.onKeyframeReq = { [weak self] in
            guard let self, self.isActive(isTailLink) else { return }
            self.onKeyframeReq?()
        }
        eng.onBitrateUpdate = { [weak self] u in
            guard let self, self.isActive(isTailLink) else { return }
            self.onBitrateUpdate?(u)
        }
        eng.onControlJSON = { [weak self] j in
            guard let self, self.isActive(isTailLink) else { return }
            self.onControlJSON?(j)
        }
        eng.onInputJSON = { [weak self] j in
            guard let self, self.isActive(isTailLink) else { return }
            self.onInputJSON?(j)
        }
        eng.onFileEventJSON = { [weak self] j in
            guard let self, self.isActive(isTailLink) else { return }
            self.onFileEventJSON?(j)
        }
        eng.onStats = { [weak self] st in
            guard let self, self.isActive(isTailLink) else { return }
            self.onStats?(st)
        }
        eng.onAudioFrame = { [weak self] d in
            guard let self, self.isActive(isTailLink) else { return }
            self.onAudioFrame?(d)
        }
    }

    var currentActiveMode: TransportMode {
        lock.lock()
        defer { lock.unlock() }
        return activeMode
    }

    func setPreferredMode(_ mode: TransportMode) {
        lock.lock()
        preferredMode = mode
        lock.unlock()
    }

    func setEncryptionEnabled(_ enabled: Bool) {
        lock.lock()
        encryptTailLink = enabled
        lock.unlock()
        tailLink.setEncryptionEnabled(enabled)
    }

    func setDeviceID(_ id: String) {
        tailLink.setDeviceID(id)
        webrtc.setDeviceID(id)
    }

    func setDownloadDir(path: String) {
        tailLink.setDownloadDir(path: path)
        webrtc.setDownloadDir(path: path)
    }

    func setDisplays(_ list: [DisplayInfo]) {
        tailLink.setDisplays(list)
        webrtc.setDisplays(list)
    }

    func setQuality(_ cfg: QualityConfig) {
        tailLink.setQuality(cfg)
        webrtc.setQuality(cfg)
    }

    func startHost(bindAddr: String = "0.0.0.0", port: UInt16 = 7788, pin: String = "") -> Result<UInt16, TailDeskError> {
        lock.lock()
        let mode = preferredMode
        activeMode = mode
        lock.unlock()
        if mode == .tailLink {
            webrtc.stopHost()
            return tailLink.startHost(port: port, pin: pin)
        } else {
            tailLink.stopHost()
            return webrtc.startHost(bindAddr: bindAddr, port: port, pin: pin)
        }
    }

    func stopHost() {
        tailLink.stopHost()
        webrtc.stopHost()
    }

    func connectClient(host: String, port: UInt16, pin: String) -> Result<Void, TailDeskError> {
        lock.lock()
        let mode = preferredMode
        let wantEnc = encryptTailLink
        lock.unlock()

        if mode == .tailLink {
            lock.lock(); activeMode = .tailLink; lock.unlock()
            switch tailLink.connectClient(host: host, port: port, pin: pin, encrypt: wantEnc) {
            case .success:
                return .success(())
            case .failure(let err) where err.message == "TAILLINK_UNSUPPORTED":
                // Automatic backwards-compatible fallback for older WebRTC-only hosts.
                lock.lock(); activeMode = .webrtc; lock.unlock()
                return webrtc.connectClient(host: host, port: port, pin: pin)
            case .failure(let err):
                return .failure(err)
            }
        } else {
            lock.lock(); activeMode = .webrtc; lock.unlock()
            return webrtc.connectClient(host: host, port: port, pin: pin)
        }
    }

    func disconnect() {
        tailLink.disconnect()
        webrtc.disconnect()
    }

    func setFeatureToggles(_ t: TLFeatureToggles) {
        tailLink.setFeatureToggles(t)
    }

    func setAllowLoopbackAutoPair(_ allow: Bool) {
        tailLink.setAllowLoopbackAutoPair(allow)
    }

    func generatePairingCode() -> ActivePairingCode {
        tailLink.generatePairingCode()
    }

    func currentPairingCode() -> ActivePairingCode? {
        tailLink.currentPairingCode()
    }

    func clearPairingCode() {
        tailLink.clearPairingCode()
    }

    func approvePairing(requestID: String, allow: Bool) {
        tailLink.approvePairing(requestID: requestID, allow: allow)
    }

    func startPairing(host: String, port: UInt16, mode: String) -> Result<(requestID: String, sasCode: String, hostName: String, hostEdPub: String, clientNonce: String, hostNonce: String, transcript: Data), TailDeskError> {
        tailLink.startPairing(host: host, port: port, mode: mode)
    }

    func completePairing(
        host: String,
        port: UInt16,
        requestID: String,
        hostName: String,
        hostEdPub: String,
        clientNonce: String,
        hostNonce: String,
        transcript: Data,
        pairingCode: String?
    ) -> Result<String, TailDeskError> {
        tailLink.completePairing(
            host: host, port: port, requestID: requestID, hostName: hostName,
            hostEdPub: hostEdPub, clientNonce: clientNonce, hostNonce: hostNonce,
            transcript: transcript, pairingCode: pairingCode
        )
    }

    func sendHEVCFrame(_ data: Data, ptsUs: UInt64, isKeyframe: Bool, isDroppable: Bool = false, ltrToken: UInt32 = 0, timing: FrameStageTimestamps? = nil) {
        if isActive(true) {
            tailLink.sendHEVCFrame(data: data, ptsUs: ptsUs, isKeyframe: isKeyframe, isDroppable: isDroppable, ltrToken: ltrToken, timing: timing)
        } else {
            webrtc.sendHEVCFrame(data, ptsUs: ptsUs, isKeyframe: isKeyframe)
        }
    }

    func sendControlJSON(_ json: String) {
        if isActive(true) {
            tailLink.sendControlJSON(json)
        } else {
            webrtc.sendControlJSON(json)
        }
    }

    func sendInput(_ event: RemoteInputEvent) {
        guard let data = try? JSONEncoder().encode(event),
              let json = String(data: data, encoding: .utf8) else { return }
        if isActive(true) {
            tailLink.sendInputJSON(json)
        } else {
            webrtc.sendInput(event)
        }
    }

    func sendAudio(_ pcmData: Data) {
        if isActive(true) {
            tailLink.sendAudio(pcmData)
        } else {
            webrtc.sendAudio(pcmData)
        }
    }

    func sendFile(path: String) {
        if isActive(true) {
            tailLink.sendFile(path: path)
        } else {
            webrtc.sendFile(path: path)
        }
    }

    func cancelFile(transferID: UInt64) {
        if isActive(true) {
            tailLink.cancelFile(transferID: transferID)
        } else {
            webrtc.cancelFile(transferID: transferID)
        }
    }

    func requestKeyframe() {
        if isActive(true) {
            tailLink.requestKeyframe()
        } else {
            webrtc.requestKeyframe()
        }
    }

    func sendLTRAck(token: UInt32) {
        if isActive(true) {
            tailLink.sendLTRAck(token: token)
        }
    }

    func requestRefresh() {
        if isActive(true) {
            tailLink.requestRefresh()
        } else {
            webrtc.requestKeyframe()
        }
    }
}
