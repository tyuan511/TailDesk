import CTailDeskCore
import Foundation

struct TailDeskError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

final class TailDeskBridge: @unchecked Sendable {
    private var handle: OpaquePointer?

    var onState: ((String, String) -> Void)?
    var onVideoFrame: ((Data, Bool, UInt64) -> Void)?
    var onKeyframeReq: (() -> Void)?
    var onBitrateUpdate: ((BitrateUpdate) -> Void)?
    var onControlJSON: ((String) -> Void)?
    var onInputJSON: ((String) -> Void)?
    var onFileEventJSON: ((String) -> Void)?
    var onStats: ((SessionStats) -> Void)?
    var onAudioFrame: ((Data) -> Void)?

    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    init() {
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        var cbs = TDCallbacks()
        cbs.ctx = ctx
        cbs.on_state = { ptr, statePtr, msgPtr in
            guard let ptr, let statePtr, let msgPtr else { return }
            let me = Unmanaged<TailDeskBridge>.fromOpaque(ptr).takeUnretainedValue()
            me.onState?(String(cString: statePtr), String(cString: msgPtr))
        }
        cbs.on_video_frame = { ptr, dataPtr, len, isKF, ptsUs in
            guard let ptr, let dataPtr, len > 0 else { return }
            let me = Unmanaged<TailDeskBridge>.fromOpaque(ptr).takeUnretainedValue()
            let data = Data(bytes: dataPtr, count: len)
            me.onVideoFrame?(data, isKF, ptsUs)
        }
        cbs.on_keyframe_req = { ptr in
            guard let ptr else { return }
            let me = Unmanaged<TailDeskBridge>.fromOpaque(ptr).takeUnretainedValue()
            me.onKeyframeReq?()
        }
        cbs.on_bitrate_update = { ptr, jsonPtr in
            guard let ptr, let jsonPtr else { return }
            let me = Unmanaged<TailDeskBridge>.fromOpaque(ptr).takeUnretainedValue()
            if let data = String(cString: jsonPtr).data(using: .utf8),
               let update = try? me.decoder.decode(BitrateUpdate.self, from: data) {
                me.onBitrateUpdate?(update)
            }
        }
        cbs.on_control_json = { ptr, jsonPtr in
            guard let ptr, let jsonPtr else { return }
            let me = Unmanaged<TailDeskBridge>.fromOpaque(ptr).takeUnretainedValue()
            me.onControlJSON?(String(cString: jsonPtr))
        }
        cbs.on_input_json = { ptr, jsonPtr in
            guard let ptr, let jsonPtr else { return }
            let me = Unmanaged<TailDeskBridge>.fromOpaque(ptr).takeUnretainedValue()
            me.onInputJSON?(String(cString: jsonPtr))
        }
        cbs.on_file_event_json = { ptr, jsonPtr in
            guard let ptr, let jsonPtr else { return }
            let me = Unmanaged<TailDeskBridge>.fromOpaque(ptr).takeUnretainedValue()
            me.onFileEventJSON?(String(cString: jsonPtr))
        }
        cbs.on_stats_json = { ptr, jsonPtr in
            guard let ptr, let jsonPtr else { return }
            let me = Unmanaged<TailDeskBridge>.fromOpaque(ptr).takeUnretainedValue()
            if let data = String(cString: jsonPtr).data(using: .utf8),
               let stats = try? me.decoder.decode(SessionStats.self, from: data) {
                me.onStats?(stats)
            }
        }
        cbs.on_audio_frame = { ptr, dataPtr, len in
            guard let ptr, let dataPtr, len > 0 else { return }
            let me = Unmanaged<TailDeskBridge>.fromOpaque(ptr).takeUnretainedValue()
            me.onAudioFrame?(Data(bytes: dataPtr, count: len))
        }
        handle = td_engine_create(cbs)
    }

    deinit {
        if let h = handle {
            td_engine_destroy(h)
            handle = nil
        }
    }

    private func takeString(_ ptr: UnsafeMutablePointer<CChar>?) -> String {
        guard let ptr else { return "{}" }
        defer { td_free_string(ptr) }
        return String(cString: ptr)
    }

    func startHost(bindAddr: String = "0.0.0.0", port: UInt16 = 7788, pin: String = "") -> Result<UInt16, TailDeskError> {
        guard let h = handle else { return .failure(TailDeskError(message: L10n.t("Engine not initialized", "引擎未初始化"))) }
        let json = bindAddr.withCString { bPtr in
            pin.withCString { pPtr in
                takeString(td_host_start(h, bPtr, port, pPtr))
            }
        }
        if let data = json.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if (obj["ok"] as? Bool) == true, let p = obj["port"] as? Int {
                return .success(UInt16(p))
            }
            return .failure(TailDeskError(message: (obj["error"] as? String) ?? L10n.t("Failed to start", "启动失败")))
        }
        return .failure(TailDeskError(message: json))
    }

    func stopHost() {
        guard let h = handle else { return }
        td_host_stop(h)
    }

    func connectClient(host: String, port: UInt16, pin: String) -> Result<Void, TailDeskError> {
        guard let h = handle else { return .failure(TailDeskError(message: L10n.t("Engine not initialized", "引擎未初始化"))) }
        let json = host.withCString { hPtr in
            pin.withCString { pPtr in
                takeString(td_client_connect(h, hPtr, port, pPtr))
            }
        }
        if let data = json.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if (obj["ok"] as? Bool) == true {
                return .success(())
            }
            return .failure(TailDeskError(message: (obj["error"] as? String) ?? L10n.t("Connection failed", "连接失败")))
        }
        return .failure(TailDeskError(message: json))
    }

    func disconnect() {
        guard let h = handle else { return }
        td_client_disconnect(h)
    }

    func sendHEVCFrame(_ data: Data, ptsUs: UInt64, isKeyframe: Bool) {
        guard let h = handle else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            td_send_hevc_frame(h, base, data.count, ptsUs, isKeyframe)
        }
    }

    func sendAudio(_ data: Data) {
        guard let h = handle else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            td_send_audio(h, base, data.count)
        }
    }

    func requestKeyframe() {
        guard let h = handle else { return }
        td_request_keyframe(h)
    }

    func setDisplays(_ displays: [DisplayInfo]) {
        guard let h = handle,
              let data = try? encoder.encode(displays),
              let str = String(data: data, encoding: .utf8) else { return }
        str.withCString { td_set_displays_json(h, $0) }
    }

    func setQuality(_ cfg: QualityConfig) {
        guard let h = handle,
              let data = try? encoder.encode(cfg),
              let str = String(data: data, encoding: .utf8) else { return }
        str.withCString { td_set_quality_json(h, $0) }
    }

    func setDeviceID(_ id: String) {
        guard let h = handle else { return }
        id.withCString { td_set_device_id(h, $0) }
    }

    func setTrustedIDs(_ ids: [String]) {
        guard let h = handle,
              let data = try? encoder.encode(ids),
              let str = String(data: data, encoding: .utf8) else { return }
        str.withCString { td_set_trusted_ids_json(h, $0) }
    }

    func sendControlJSON(_ json: String) {
        guard let h = handle else { return }
        json.withCString { td_send_control_json(h, $0) }
    }

    func sendInput(_ event: RemoteInputEvent) {
        guard let h = handle,
              let data = try? encoder.encode(event),
              let str = String(data: data, encoding: .utf8) else { return }
        str.withCString { td_send_input_json(h, $0) }
    }

    func sendFile(path: String) {
        guard let h = handle else { return }
        path.withCString { td_send_file(h, $0) }
    }

    func cancelFile(transferID: UInt64) {
        guard let h = handle else { return }
        td_cancel_file(h, transferID)
    }

    func setDownloadDir(path: String) {
        guard let h = handle else { return }
        path.withCString { td_set_download_dir(h, $0) }
    }

    // Static helpers (independent of active engine)
    static func listTailscalePeers() -> [TailscalePeer] {
        guard let ptr = td_list_tailscale_peers_json() else { return [] }
        defer { td_free_string(ptr) }
        guard let data = String(cString: ptr).data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([TailscalePeer].self, from: data)) ?? []
    }

    static func localInfo() -> LocalHostInfo {
        guard let ptr = td_local_info_json() else {
            return LocalHostInfo(hostname: Host.current().localizedName ?? "Mac", ips: [], version: "0.1.0", arch: "arm64")
        }
        defer { td_free_string(ptr) }
        guard let data = String(cString: ptr).data(using: .utf8),
              let info = try? JSONDecoder().decode(LocalHostInfo.self, from: data) else {
            return LocalHostInfo(hostname: Host.current().localizedName ?? "Mac", ips: [], version: "0.1.0", arch: "arm64")
        }
        return info
    }

    static func loadMachines() -> [MachineRecord] {
        guard let ptr = td_load_machines_json() else { return [] }
        defer { td_free_string(ptr) }
        guard let data = String(cString: ptr).data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([MachineRecord].self, from: data)) ?? []
    }

    @discardableResult
    static func saveMachines(_ list: [MachineRecord]) -> Bool {
        guard let data = try? JSONEncoder().encode(list),
              let str = String(data: data, encoding: .utf8) else { return false }
        return str.withCString { td_save_machines_json($0) }
    }

    static func probeHost(host: String, port: UInt16, clientID: String = "") -> ProbeResult {
        let json: String = host.withCString { hPtr in
            clientID.withCString { cPtr in
                guard let ptr = td_probe_host_for_client_json(hPtr, port, cPtr) else { return "{}" }
                defer { td_free_string(ptr) }
                return String(cString: ptr)
            }
        }
        guard let data = json.data(using: .utf8),
              let res = try? JSONDecoder().decode(ProbeResult.self, from: data) else {
            return ProbeResult(ok: false, rttMs: nil, error: L10n.t("Probe failed", "探测失败"), health: nil)
        }
        return res
    }
}
