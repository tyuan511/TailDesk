import Foundation

struct TailLinkConnectOutcome: Sendable {
    let viewOnly: Bool
    let displays: [DisplayInfo]
}

/// Pure-Swift `TailLink` transport facade (X25519 + AES-256-GCM, GF(2^8) Cauchy RS FEC,
/// Fast NACK, separate motion/input/clipboard/bulk lanes, and adaptive bitrate pacing).
final class TailDeskTransport: @unchecked Sendable {
    var onState: ((String, String) -> Void)?
    var onPeerBye: (() -> Void)?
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
    var onPairingResolved: ((String) -> Void)?
    var onTrustedPeersChanged: (() -> Void)?
    var onHostPeerConnected: ((String, String, Bool) -> Void)?
    var onHostInitialOptions: ((QualityConfig?, Bool?) -> Void)?
    var onSessionApprovalRequest: ((String, String, String, Bool, @escaping @Sendable (String) -> Void) -> Void)?
    var onSessionApprovalTimeout: ((String) -> Void)?

    private let tailLink: TailLinkEngine
    var sessionTraffic: BenchTraffic? { tailLink.sessionTraffic }

    init(identity: DeviceIdentityManager = .shared, trustStore: TrustedPeerStore = .shared) {
        self.tailLink = TailLinkEngine(identity: identity, trustStore: trustStore)
        wire(tailLink)
    }

    private func wire(_ eng: TailLinkEngine) {
        eng.onState = { [weak self] s, m in
            self?.onState?(s, m)
        }
        eng.onPeerBye = { [weak self] in
            self?.onPeerBye?()
        }
        eng.onVideoFrame = { [weak self] d, kf, pts in
            self?.onVideoFrame?(d, kf, pts)
        }
        eng.onVideoFrameWithMeta = { [weak self] d, kf, pts, ltr, timing in
            guard let self else { return }
            if let cb = self.onVideoFrameWithMeta {
                cb(d, kf, pts, ltr, timing)
            } else {
                self.onVideoFrame?(d, kf, pts)
            }
        }
        eng.onKeyframeReq = { [weak self] in
            self?.onKeyframeReq?()
        }
        eng.onLTRAck = { [weak self] tok in
            self?.onLTRAck?(tok)
        }
        eng.onRefreshReq = { [weak self] in
            self?.onRefreshReq?()
        }
        eng.onFrameLost = { [weak self] in
            self?.onFrameLost?()
        }
        eng.onBitrateUpdate = { [weak self] u in
            self?.onBitrateUpdate?(u)
        }
        eng.onControlJSON = { [weak self] j in
            self?.onControlJSON?(j)
        }
        eng.onInputJSON = { [weak self] j in
            self?.onInputJSON?(j)
        }
        eng.onFileEventJSON = { [weak self] j in
            self?.onFileEventJSON?(j)
        }
        eng.onStats = { [weak self] st in
            self?.onStats?(st)
        }
        eng.onAudioFrame = { [weak self] d in
            self?.onAudioFrame?(d)
        }
        eng.onPairingRequest = { [weak self] req in
            self?.onPairingRequest?(req)
        }
        eng.onPairingResolved = { [weak self] clientEdPub in
            self?.onPairingResolved?(clientEdPub)
        }
        eng.onTrustedPeersChanged = { [weak self] in
            self?.onTrustedPeersChanged?()
        }
        eng.onHostPeerConnected = { [weak self] name, devID, viewOnly in
            self?.onHostPeerConnected?(name, devID, viewOnly)
        }
        eng.onHostInitialOptions = { [weak self] quality, hideCursor in
            self?.onHostInitialOptions?(quality, hideCursor)
        }
        eng.onSessionApprovalRequest = { [weak self] reqID, name, devID, viaTS, reply in
            self?.onSessionApprovalRequest?(reqID, name, devID, viaTS, reply)
        }
        eng.onSessionApprovalTimeout = { [weak self] reqID in
            self?.onSessionApprovalTimeout?(reqID)
        }
    }

    func setDeviceID(_ id: String) {
        tailLink.setDeviceID(id)
    }

    func setDownloadDir(path: String) {
        tailLink.setDownloadDir(path: path)
    }

    func setDisplays(_ list: [DisplayInfo]) {
        tailLink.setDisplays(list)
    }

    func setQuality(_ cfg: QualityConfig) {
        tailLink.setQuality(cfg)
    }

    func startHost(port: UInt16 = 7788, udpPort: UInt16 = 7789, pin: String = "") -> Result<UInt16, TailDeskError> {
        tailLink.startHost(port: port, udpPort: udpPort, pin: pin)
    }

    func stopHost() {
        tailLink.stopHost()
    }

    func setHostGovernance(accessPolicy: HostAccessPolicy, confirmTakeover: Bool) {
        tailLink.setHostGovernance(accessPolicyRaw: accessPolicy.rawValue, confirmTakeover: confirmTakeover)
    }

    func connectClient(
        host: String,
        port: UInt16,
        pin: String,
        forceTakeover: Bool = false,
        initialQuality: QualityConfig? = nil,
        hideRemoteCursor: Bool? = nil
    ) -> Result<TailLinkConnectOutcome, TailDeskError> {
        tailLink.connectClient(
            host: host,
            port: port,
            pin: pin,
            encrypt: true,
            forceTakeover: forceTakeover,
            initialQuality: initialQuality,
            hideRemoteCursor: hideRemoteCursor
        ).map { TailLinkConnectOutcome(viewOnly: $0.viewOnly, displays: $0.displays) }
    }

    func disconnect() {
        tailLink.disconnect()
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

    func isPairingPending(requestID: String) -> Bool {
        tailLink.isPairingPending(requestID: requestID)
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
        tailLink.sendHEVCFrame(data: data, ptsUs: ptsUs, isKeyframe: isKeyframe, isDroppable: isDroppable, ltrToken: ltrToken, timing: timing)
    }

    func sendControlJSON(_ json: String) {
        tailLink.sendControlJSON(json)
    }

    func sendInput(_ event: RemoteInputEvent) {
        guard let data = try? JSONEncoder().encode(event) else { return }
        if case .mouseMove = event {
            tailLink.sendInputPayload(data, motion: true)
        } else {
            tailLink.sendInputPayload(data, motion: false)
        }
    }

    func sendAudio(_ pcmData: Data) {
        tailLink.sendAudio(pcmData)
    }

    var allowFileReceive: (@Sendable () -> Bool)? {
        get { tailLink.allowFileReceive }
        set { tailLink.allowFileReceive = newValue }
    }

    @discardableResult
    func sendFile(path: String, retryPeer: String? = nil) -> Bool {
        tailLink.sendFile(path: path, retryPeer: retryPeer) != nil
    }

    func cancelFile(transferID: UInt64, receiving: Bool) {
        tailLink.cancelFile(transferID: transferID, receiving: receiving)
    }

    func requestKeyframe() {
        tailLink.requestKeyframe()
    }

    func sendLTRAck(token: UInt32) {
        tailLink.sendLTRAck(token: token)
    }

    func requestRefresh() {
        tailLink.requestRefresh()
    }
}
