import Darwin
import Foundation

struct TailLinkConnectRequest: Codable, Sendable {
    var protoVersion: Int = TailLinkSecurity.protocolVersion
    var clientID: String
    var clientName: String = ""
    var clientEdPub: String = ""
    var clientPubKey: String
    var clientNonce: String = ""
    var clientSig: String = ""
    var clientUDPPort: UInt16
    var encrypt: Bool = true
    var features: UInt32 = 0
    var forceTakeover: Bool = false
    var maxPayload: Int? = nil
    var initialQuality: QualityConfig? = nil
    var hideRemoteCursor: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case protoVersion = "proto_version"
        case clientID = "client_id"
        case clientName = "client_name"
        case clientEdPub = "client_ed_pub"
        case clientPubKey = "client_pubkey"
        case clientNonce = "client_nonce"
        case clientSig = "client_sig"
        case clientUDPPort = "client_udp_port"
        case encrypt
        case features
        case forceTakeover = "force_takeover"
        case maxPayload = "max_payload"
        case initialQuality = "initial_quality"
        case hideRemoteCursor = "hide_remote_cursor"
    }

    init(
        protoVersion: Int = TailLinkSecurity.protocolVersion,
        clientID: String,
        clientName: String = "",
        clientEdPub: String = "",
        clientPubKey: String,
        clientNonce: String = "",
        clientSig: String = "",
        clientUDPPort: UInt16,
        encrypt: Bool = true,
        features: UInt32 = 0,
        forceTakeover: Bool = false,
        maxPayload: Int? = nil,
        initialQuality: QualityConfig? = nil,
        hideRemoteCursor: Bool? = nil
    ) {
        self.protoVersion = protoVersion
        self.clientID = clientID
        self.clientName = clientName
        self.clientEdPub = clientEdPub
        self.clientPubKey = clientPubKey
        self.clientNonce = clientNonce
        self.clientSig = clientSig
        self.clientUDPPort = clientUDPPort
        self.encrypt = encrypt
        self.features = features
        self.forceTakeover = forceTakeover
        self.maxPayload = maxPayload
        self.initialQuality = initialQuality
        self.hideRemoteCursor = hideRemoteCursor
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        protoVersion = try c.decodeIfPresent(Int.self, forKey: .protoVersion) ?? 0
        clientID = try c.decodeIfPresent(String.self, forKey: .clientID) ?? ""
        clientName = try c.decodeIfPresent(String.self, forKey: .clientName) ?? ""
        clientEdPub = try c.decodeIfPresent(String.self, forKey: .clientEdPub) ?? ""
        clientPubKey = try c.decode(String.self, forKey: .clientPubKey)
        clientNonce = try c.decodeIfPresent(String.self, forKey: .clientNonce) ?? ""
        clientSig = try c.decodeIfPresent(String.self, forKey: .clientSig) ?? ""
        clientUDPPort = try c.decode(UInt16.self, forKey: .clientUDPPort)
        encrypt = try c.decodeIfPresent(Bool.self, forKey: .encrypt) ?? true
        features = try c.decodeIfPresent(UInt32.self, forKey: .features) ?? 0
        forceTakeover = try c.decodeIfPresent(Bool.self, forKey: .forceTakeover) ?? false
        maxPayload = try c.decodeIfPresent(Int.self, forKey: .maxPayload)
        initialQuality = try c.decodeIfPresent(QualityConfig.self, forKey: .initialQuality)
        hideRemoteCursor = try c.decodeIfPresent(Bool.self, forKey: .hideRemoteCursor)
    }
}

struct TailLinkConnectResponse: Codable, Sendable {
    var ok: Bool
    var protoVersion: Int = TailLinkSecurity.protocolVersion
    var pairingRequired: Bool = false
    var sessionID: String
    var hostName: String = ""
    var hostEdPub: String = ""
    var hostPubKey: String
    var hostNonce: String = ""
    var hostSig: String = ""
    var hostUDPPort: UInt16
    var maxPayload: Int
    var displays: [DisplayInfo]
    var encrypt: Bool
    var viaTailscale: Bool = false
    var features: UInt32 = 0
    var sessionBusy: Bool = false
    var activePeerName: String = ""
    var viewOnly: Bool = false
    var error: String?

    enum CodingKeys: String, CodingKey {
        case ok
        case protoVersion = "proto_version"
        case pairingRequired = "pairing_required"
        case sessionID = "session_id"
        case hostName = "host_name"
        case hostEdPub = "host_ed_pub"
        case hostPubKey = "host_pubkey"
        case hostNonce = "host_nonce"
        case hostSig = "host_sig"
        case hostUDPPort = "host_udp_port"
        case maxPayload = "max_payload"
        case displays, encrypt
        case viaTailscale = "via_tailscale"
        case features
        case sessionBusy = "session_busy"
        case activePeerName = "active_peer_name"
        case viewOnly = "view_only"
        case error
    }

    init(
        ok: Bool,
        protoVersion: Int = TailLinkSecurity.protocolVersion,
        pairingRequired: Bool = false,
        sessionID: String,
        hostName: String = "",
        hostEdPub: String = "",
        hostPubKey: String,
        hostNonce: String = "",
        hostSig: String = "",
        hostUDPPort: UInt16,
        maxPayload: Int,
        displays: [DisplayInfo],
        encrypt: Bool,
        viaTailscale: Bool = false,
        features: UInt32 = 0,
        sessionBusy: Bool = false,
        activePeerName: String = "",
        viewOnly: Bool = false,
        error: String?
    ) {
        self.ok = ok
        self.protoVersion = protoVersion
        self.pairingRequired = pairingRequired
        self.sessionID = sessionID
        self.hostName = hostName
        self.hostEdPub = hostEdPub
        self.hostPubKey = hostPubKey
        self.hostNonce = hostNonce
        self.hostSig = hostSig
        self.hostUDPPort = hostUDPPort
        self.maxPayload = maxPayload
        self.displays = displays
        self.encrypt = encrypt
        self.viaTailscale = viaTailscale
        self.features = features
        self.sessionBusy = sessionBusy
        self.activePeerName = activePeerName
        self.viewOnly = viewOnly
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decode(Bool.self, forKey: .ok)
        protoVersion = try c.decodeIfPresent(Int.self, forKey: .protoVersion) ?? 0
        pairingRequired = try c.decodeIfPresent(Bool.self, forKey: .pairingRequired) ?? false
        sessionID = try c.decodeIfPresent(String.self, forKey: .sessionID) ?? ""
        hostName = try c.decodeIfPresent(String.self, forKey: .hostName) ?? ""
        hostEdPub = try c.decodeIfPresent(String.self, forKey: .hostEdPub) ?? ""
        hostPubKey = try c.decodeIfPresent(String.self, forKey: .hostPubKey) ?? ""
        hostNonce = try c.decodeIfPresent(String.self, forKey: .hostNonce) ?? ""
        hostSig = try c.decodeIfPresent(String.self, forKey: .hostSig) ?? ""
        hostUDPPort = try c.decodeIfPresent(UInt16.self, forKey: .hostUDPPort) ?? 0
        maxPayload = try c.decodeIfPresent(Int.self, forKey: .maxPayload) ?? 1172
        displays = try c.decodeIfPresent([DisplayInfo].self, forKey: .displays) ?? []
        encrypt = try c.decodeIfPresent(Bool.self, forKey: .encrypt) ?? true
        viaTailscale = try c.decodeIfPresent(Bool.self, forKey: .viaTailscale) ?? false
        features = try c.decodeIfPresent(UInt32.self, forKey: .features) ?? 0
        sessionBusy = try c.decodeIfPresent(Bool.self, forKey: .sessionBusy) ?? false
        activePeerName = try c.decodeIfPresent(String.self, forKey: .activePeerName) ?? ""
        viewOnly = try c.decodeIfPresent(Bool.self, forKey: .viewOnly) ?? false
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

struct TailLinkPairInitRequest: Codable, Sendable {
    var protoVersion: Int = TailLinkSecurity.protocolVersion
    var mode: String          // "sas" (in-person 6-digit) or "code" (remote 8-char one-time code)
    var clientName: String
    var clientEdPub: String
    var clientNonce: String
    var clientSig: String

    enum CodingKeys: String, CodingKey {
        case protoVersion = "proto_version"
        case mode
        case clientName = "client_name"
        case clientEdPub = "client_ed_pub"
        case clientNonce = "client_nonce"
        case clientSig = "client_sig"
    }
}

struct TailLinkPairInitResponse: Codable, Sendable {
    var ok: Bool
    var requestID: String
    var hostName: String
    var hostEdPub: String
    var hostNonce: String
    var hostSig: String
    var sasCode: String
    var error: String?

    enum CodingKeys: String, CodingKey {
        case ok
        case requestID = "request_id"
        case hostName = "host_name"
        case hostEdPub = "host_ed_pub"
        case hostNonce = "host_nonce"
        case hostSig = "host_sig"
        case sasCode = "sas_code"
        case error
    }
}

struct TailLinkPairCompleteRequest: Codable, Sendable {
    var requestID: String
    var clientEdPub: String
    var codeProof: String?   // PBKDF2-HMAC proof when mode == "code"; nil when polling mode == "sas"

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case clientEdPub = "client_ed_pub"
        case codeProof = "code_proof"
    }
}

struct TailLinkPairCompleteResponse: Codable, Sendable {
    var ok: Bool
    var status: String       // "approved", "pending", "denied", "expired", "invalid_code"
    var hostProof: String?
    var hostName: String?
    var hostEdPub: String?
    var error: String?

    enum CodingKeys: String, CodingKey {
        case ok, status
        case hostProof = "host_proof"
        case hostName = "host_name"
        case hostEdPub = "host_ed_pub"
        case error
    }
}

/// Lightweight POSIX TCP HTTP/1.1 signaling server for TailLink.
/// Passes BOTH `peerIP` and `localIP` (from `getpeername` / `getsockname`) to handlers.
final class TailLinkSignalingServer: @unchecked Sendable {
    typealias ConnectHandler = (TailLinkConnectRequest, String, String) -> TailLinkConnectResponse
    typealias PairInitHandler = (TailLinkPairInitRequest, String, String) -> TailLinkPairInitResponse
    typealias PairCompleteHandler = (TailLinkPairCompleteRequest, String, String) -> TailLinkPairCompleteResponse
    typealias HealthProvider = () -> [String: Any]

    private var listenFD: Int32 = -1
    private let stopLock = NSLock()
    private var stopped = false
    private var acceptThread: Thread?
    let port: UInt16

    private let onHealth: HealthProvider
    private let onConnect: ConnectHandler
    private let onPairInit: PairInitHandler?
    private let onPairComplete: PairCompleteHandler?

    init(
        port: UInt16,
        onHealth: @escaping HealthProvider,
        onConnect: @escaping ConnectHandler,
        onPairInit: PairInitHandler? = nil,
        onPairComplete: PairCompleteHandler? = nil
    ) throws {
        self.onHealth = onHealth
        self.onConnect = onConnect
        self.onPairInit = onPairInit
        self.onPairComplete = onPairComplete

        var fd = Darwin.socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        var useIPv6 = false
        if fd >= 0 {
            var reuse: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            var noSigPipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var v6Only: Int32 = 0
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size))

            var addr6 = sockaddr_in6()
            addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_port = port.bigEndian
            addr6.sin6_addr = in6addr_any
            let bind6 = withUnsafePointer(to: &addr6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            if bind6 == 0 {
                useIPv6 = true
            } else {
                Darwin.close(fd)
                fd = -1
            }
        }

        if !useIPv6 {
            fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else {
                throw TailDeskError(message: L10n.t("Failed to create signaling socket", "无法创建信令 Socket"))
            }
            var reuse: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            var noSigPipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = INADDR_ANY

            let bindRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0 else {
                let err = String(cString: strerror(errno))
                Darwin.close(fd)
                throw TailDeskError(message: L10n.t("Failed to bind port \(port): \(err)", "监听端口 \(port) 失败: \(err)"))
            }
        }

        guard Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw TailDeskError(message: L10n.t("Failed to listen on port \(port)", "监听端口 \(port) 失败"))
        }

        var boundPort: UInt16 = port
        if useIPv6 {
            var a6 = sockaddr_in6()
            var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
            _ = withUnsafeMutablePointer(to: &a6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &len)
                }
            }
            boundPort = UInt16(bigEndian: a6.sin6_port)
        } else {
            var a4 = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &a4) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &len)
                }
            }
            boundPort = UInt16(bigEndian: a4.sin_port)
        }
        self.listenFD = fd
        self.port = boundPort

        let t = Thread { [weak self] in
            self?.acceptLoop()
        }
        t.name = "com.taildesk.taillink.sig"
        t.start()
        self.acceptThread = t
    }

    deinit {
        stop()
    }

    func stop() {
        stopLock.lock()
        if stopped {
            stopLock.unlock()
            return
        }
        stopped = true
        let fd = listenFD
        listenFD = -1
        stopLock.unlock()
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    private func activeListenFD() -> Int32 {
        stopLock.lock()
        defer { stopLock.unlock() }
        return stopped ? -1 : listenFD
    }

    static func ipString(from storage: inout sockaddr_storage) -> String {
        let len: socklen_t
        if storage.ss_family == sa_family_t(AF_INET) {
            len = socklen_t(MemoryLayout<sockaddr_in>.size)
        } else if storage.ss_family == sa_family_t(AF_INET6) {
            len = socklen_t(MemoryLayout<sockaddr_in6>.size)
        } else {
            return ""
        }
        var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let rc = withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getnameinfo(sa, len, &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST)
            }
        }
        guard rc == 0 else { return "" }
        let s = String(decoding: hostBuf.prefix(while: { $0 != 0 }).map(UInt8.init), as: UTF8.self)
        if s.lowercased().hasPrefix("::ffff:") {
            return String(s.dropFirst(7))
        }
        return s
    }

    private func acceptLoop() {
        while true {
            let lfd = activeListenFD()
            guard lfd >= 0 else { break }
            var pfd = pollfd(fd: lfd, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, 200)
            if pr <= 0 { continue }

            var peerAddr = sockaddr_storage()
            var peerLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFD = withUnsafeMutablePointer(to: &peerAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(lfd, $0, &peerLen)
                }
            }
            if clientFD < 0 { continue }

            var localAddr = sockaddr_storage()
            var localLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            _ = withUnsafeMutablePointer(to: &localAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(clientFD, $0, &localLen)
                }
            }
            let peerIP = Self.ipString(from: &peerAddr)
            let localIP = Self.ipString(from: &localAddr)

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(fd: clientFD, peerIP: peerIP, localIP: localIP)
            }
        }
    }

    private func handleClient(fd: Int32, peerIP: String, localIP: String) {
        defer { Darwin.close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 4, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var raw = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var headerEnd: Range<Data.Index>?
        var contentLen = 0
        let maxServerBodyBytes = 65536
        var invalidContentLength = false

        while raw.count < maxServerBodyBytes + 8192 {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { break }
            raw.append(contentsOf: chunk[0..<n])
            if headerEnd == nil, let r = raw.range(of: Data("\r\n\r\n".utf8)) {
                headerEnd = r
                let hdrStr = String(decoding: raw[..<r.lowerBound], as: UTF8.self)
                for line in hdrStr.split(separator: "\r\n") {
                    if line.lowercased().hasPrefix("content-length:") {
                        let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                        guard let parsed = Int(val), parsed >= 0, parsed <= maxServerBodyBytes else {
                            invalidContentLength = true
                            break
                        }
                        contentLen = parsed
                    }
                }
                if invalidContentLength { break }
            }
            if let r = headerEnd, raw.count - r.upperBound >= contentLen {
                break
            }
        }

        if invalidContentLength {
            sendHTTP(fd: fd, status: "400 Bad Request", body: Data(#"{"ok":false,"error":"Invalid Content-Length"}"#.utf8))
            return
        }
        guard let r = headerEnd else { return }
        let hdrStr = String(decoding: raw[..<r.lowerBound], as: UTF8.self)
        let firstLine = hdrStr.split(separator: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let method = String(parts[0])
        let target = String(parts[1])
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        let availBody = max(0, raw.count - r.upperBound)
        let bodyLen = min(availBody, contentLen)
        let bodyData = Data(raw[r.upperBound..<(r.upperBound + bodyLen)])

        if method == "GET" && path == "/health" {
            let payload = onHealth()
            if let json = try? JSONSerialization.data(withJSONObject: payload) {
                sendHTTP(fd: fd, status: "200 OK", body: json)
            } else {
                sendHTTP(fd: fd, status: "500 Internal Server Error", body: Data("{}".utf8))
            }
            return
        }

        if method == "POST" && path == "/taillink/connect" {
            guard let req = try? JSONDecoder().decode(TailLinkConnectRequest.self, from: bodyData) else {
                sendHTTP(fd: fd, status: "400 Bad Request", body: Data(#"{"ok":false,"error":"Invalid JSON"}"#.utf8))
                return
            }
            let resp = onConnect(req, peerIP, localIP)
            let code = resp.ok ? "200 OK" : (resp.pairingRequired ? "401 Unauthorized" : "400 Bad Request")
            let json = (try? JSONEncoder().encode(resp)) ?? Data(#"{"ok":false,"error":"Encode failed"}"#.utf8)
            sendHTTP(fd: fd, status: code, body: json)
            return
        }

        if method == "POST" && path == "/taillink/pair/init", let handler = onPairInit {
            guard let req = try? JSONDecoder().decode(TailLinkPairInitRequest.self, from: bodyData) else {
                sendHTTP(fd: fd, status: "400 Bad Request", body: Data(#"{"ok":false,"error":"Invalid JSON"}"#.utf8))
                return
            }
            let resp = handler(req, peerIP, localIP)
            let json = (try? JSONEncoder().encode(resp)) ?? Data(#"{"ok":false,"error":"Encode failed"}"#.utf8)
            sendHTTP(fd: fd, status: resp.ok ? "200 OK" : "400 Bad Request", body: json)
            return
        }

        if method == "POST" && path == "/taillink/pair/complete", let handler = onPairComplete {
            guard let req = try? JSONDecoder().decode(TailLinkPairCompleteRequest.self, from: bodyData) else {
                sendHTTP(fd: fd, status: "400 Bad Request", body: Data(#"{"ok":false,"error":"Invalid JSON"}"#.utf8))
                return
            }
            let resp = handler(req, peerIP, localIP)
            let json = (try? JSONEncoder().encode(resp)) ?? Data(#"{"ok":false,"error":"Encode failed"}"#.utf8)
            sendHTTP(fd: fd, status: resp.ok ? "200 OK" : "403 Forbidden", body: json)
            return
        }

        sendHTTP(fd: fd, status: "404 Not Found", body: Data(#"{"ok":false,"error":"Not found"}"#.utf8))
    }

    private func sendHTTP(fd: Int32, status: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var full = Data(header.utf8)
        full.append(body)
        full.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}

struct TailLinkSignalingEndpoint: Sendable {
    let peerIP: String
    let localIP: String
    let isIPv6: Bool
}

enum TailLinkSignalingClient {
    /// Direct POSIX TCP HTTP/1.1 request with `TCP_NODELAY` and `AI_NUMERICHOST` fast path.
    /// Avoids `URLSession` ATS blocks on non-LAN HTTP (e.g. Tailscale 100.64.0.0/10), system HTTP proxy
    /// interference, and cold CFNetwork/XPC bootstrap overhead (~50-80ms).
    private static func requestHTTP(
        method: String,
        host: String,
        port: UInt16,
        path: String,
        body: Data?,
        timeout: TimeInterval
    ) -> Result<(Data, Int, TailLinkSignalingEndpoint), TailDeskError> {
        var trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedHost.hasPrefix("["), trimmedHost.hasSuffix("]") {
            trimmedHost = String(trimmedHost.dropFirst().dropLast())
        }
        guard !trimmedHost.isEmpty else {
            return .failure(TailDeskError(message: L10n.t("Invalid signaling request", "无效的信令请求")))
        }

        // Fast-path numeric IPv4 avoids getaddrinfo/mDNSResponder completely.
        var fd: Int32 = -1
        var sin4 = sockaddr_in()
        sin4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin4.sin_family = sa_family_t(AF_INET)
        sin4.sin_port = port.bigEndian
        let isIPv4 = trimmedHost.withCString { inet_pton(AF_INET, $0, &sin4.sin_addr) == 1 }

        let timeoutMs = Int32(max(500, min(15_000, Int(timeout * 1000.0))))
        if isIPv4 {
            fd = connectNonBlocking(family: AF_INET, addrPtr: &sin4, addrLen: socklen_t(MemoryLayout<sockaddr_in>.size), timeoutMs: timeoutMs)
        } else {
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM
            var res: UnsafeMutablePointer<addrinfo>?
            let rc = trimmedHost.withCString { hPtr in
                String(port).withCString { pPtr in
                    getaddrinfo(hPtr, pPtr, &hints, &res)
                }
            }
            if rc == 0, let head = res {
                defer { freeaddrinfo(head) }
                var cur: UnsafeMutablePointer<addrinfo>? = head
                while let ai = cur {
                    if let sa = ai.pointee.ai_addr {
                        fd = connectNonBlocking(family: ai.pointee.ai_family, addrPtr: sa, addrLen: ai.pointee.ai_addrlen, timeoutMs: timeoutMs)
                        if fd >= 0 { break }
                    }
                    cur = ai.pointee.ai_next
                }
            }
        }

        guard fd >= 0 else {
            return .failure(TailDeskError(message: L10n.t("Unable to connect to \(trimmedHost):\(port)", "无法连接到 \(trimmedHost):\(port)")))
        }
        defer { Darwin.close(fd) }

        var peerAddr = sockaddr_storage()
        var peerLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &peerAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getpeername(fd, $0, &peerLen)
            }
        }
        var localAddr = sockaddr_storage()
        var localLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &localAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &localLen)
            }
        }
        let resolvedPeerIP = TailLinkSignalingServer.ipString(from: &peerAddr)
        let resolvedLocalIP = TailLinkSignalingServer.ipString(from: &localAddr)
        let endpoint = TailLinkSignalingEndpoint(
            peerIP: resolvedPeerIP.isEmpty ? trimmedHost : resolvedPeerIP,
            localIP: resolvedLocalIP,
            isIPv6: resolvedPeerIP.contains(":")
        )

        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let hostHeader = trimmedHost.contains(":") ? "[\(trimmedHost)]:\(port)" : "\(trimmedHost):\(port)"
        var reqBytes: Data
        if let body {
            let header = "\(method) \(path) HTTP/1.1\r\nHost: \(hostHeader)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            reqBytes = Data(header.utf8)
            reqBytes.append(body)
        } else {
            let header = "\(method) \(path) HTTP/1.1\r\nHost: \(hostHeader)\r\nConnection: close\r\n\r\n"
            reqBytes = Data(header.utf8)
        }

        let sendOK = reqBytes.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
        guard sendOK else {
            return .failure(TailDeskError(message: L10n.t("Failed to send signaling request", "信令请求发送失败")))
        }

        var respBuf = Data()
        respBuf.reserveCapacity(4096)
        var tmp = [UInt8](repeating: 0, count: 4096)
        var headerEnd: Int? = nil
        var contentLength: Int? = nil
        let maxClientBodyBytes = 512 * 1024

        while respBuf.count < maxClientBodyBytes + 8192 {
            let n = Darwin.recv(fd, &tmp, tmp.count, 0)
            if n > 0 {
                respBuf.append(contentsOf: tmp[0..<n])
                if headerEnd == nil, let range = respBuf.range(of: Data("\r\n\r\n".utf8)) {
                    headerEnd = range.upperBound
                    if let hdrStr = String(data: respBuf.subdata(in: 0..<range.lowerBound), encoding: .utf8) {
                        for line in hdrStr.split(separator: "\r\n") {
                            if line.lowercased().hasPrefix("content-length:") {
                                let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                                guard let parsed = Int(val), parsed >= 0, parsed <= maxClientBodyBytes else {
                                    return .failure(TailDeskError(message: L10n.t("Invalid signaling response header", "信令响应头无效")))
                                }
                                contentLength = parsed
                            }
                        }
                    }
                }
                if let he = headerEnd, let cl = contentLength, respBuf.count - he >= cl {
                    break
                }
            } else if n == 0 {
                break
            } else {
                if errno == EINTR { continue }
                break
            }
        }

        guard let he = headerEnd,
              let hdrStr = String(data: respBuf.subdata(in: 0..<(he - 4)), encoding: .utf8),
              let statusLine = hdrStr.split(separator: "\r\n").first else {
            return .failure(TailDeskError(message: L10n.t("No response from host", "被控端无响应")))
        }

        let statusParts = statusLine.split(separator: " ")
        let statusCode = statusParts.count >= 2 ? (Int(statusParts[1]) ?? 0) : 0
        let availBody = max(0, respBuf.count - he)
        let bodyLen = contentLength.map { min(availBody, $0) } ?? availBody
        let data = respBuf.subdata(in: he..<(he + bodyLen))
        return .success((data, statusCode, endpoint))
    }

    static func getRaw(
        host: String,
        port: UInt16,
        path: String,
        timeout: TimeInterval = 2.0
    ) -> Result<(Data, Int), TailDeskError> {
        requestHTTP(method: "GET", host: host, port: port, path: path, body: nil, timeout: timeout)
            .map { ($0.0, $0.1) }
    }

    private static func postJSON<Req: Encodable, Resp: Decodable>(
        host: String,
        port: UInt16,
        path: String,
        request: Req,
        timeout: TimeInterval = 5.0
    ) -> Result<(Resp, Int, TailLinkSignalingEndpoint), TailDeskError> {
        guard let bodyData = try? JSONEncoder().encode(request) else {
            return .failure(TailDeskError(message: L10n.t("Invalid signaling request", "无效的信令请求")))
        }
        switch requestHTTP(method: "POST", host: host, port: port, path: path, body: bodyData, timeout: timeout) {
        case .failure(let err):
            return .failure(err)
        case .success(let (data, statusCode, endpoint)):
            if let decoded = try? JSONDecoder().decode(Resp.self, from: data) {
                return .success((decoded, statusCode, endpoint))
            }
            if statusCode == 404 {
                return .failure(TailDeskError(message: "TAILLINK_UNSUPPORTED"))
            }
            return .failure(TailDeskError(message: L10n.t("Invalid signaling response (\(statusCode))", "信令响应无效 (\(statusCode))")))
        }
    }

    private static func connectNonBlocking(family: Int32, addrPtr: UnsafeRawPointer, addrLen: socklen_t, timeoutMs: Int32) -> Int32 {
        let fd = Darwin.socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        let origFlags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)

        let sa = addrPtr.assumingMemoryBound(to: sockaddr.self)
        let rc = Darwin.connect(fd, sa, addrLen)
        if rc != 0 {
            if errno != EINPROGRESS {
                Darwin.close(fd)
                return -1
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let prc = Darwin.poll(&pfd, 1, timeoutMs)
            if prc <= 0 {
                Darwin.close(fd)
                return -1
            }
            var soErr: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) != 0 || soErr != 0 {
                Darwin.close(fd)
                return -1
            }
        }
        _ = fcntl(fd, F_SETFL, origFlags)
        return fd
    }

    static func connectWithEndpoint(host: String, port: UInt16, request: TailLinkConnectRequest) -> Result<(TailLinkConnectResponse, TailLinkSignalingEndpoint), TailDeskError> {
        switch postJSON(host: host, port: port, path: "/taillink/connect", request: request, timeout: 28.0) as Result<(TailLinkConnectResponse, Int, TailLinkSignalingEndpoint), TailDeskError> {
        case .success(let (decoded, _, ep)):
            if decoded.ok {
                return .success((decoded, ep))
            }
            if decoded.pairingRequired {
                return .failure(TailDeskError(message: "PAIRING_REQUIRED"))
            }
            if decoded.sessionBusy {
                return .failure(TailDeskError(message: "SESSION_BUSY:\(decoded.activePeerName)"))
            }
            return .failure(TailDeskError(message: decoded.error ?? L10n.t("Connection rejected", "连接被拒绝")))
        case .failure(let err):
            return .failure(err)
        }
    }

    static func connect(host: String, port: UInt16, request: TailLinkConnectRequest) -> Result<TailLinkConnectResponse, TailDeskError> {
        connectWithEndpoint(host: host, port: port, request: request).map { $0.0 }
    }

    static func pairInit(host: String, port: UInt16, request: TailLinkPairInitRequest) -> Result<TailLinkPairInitResponse, TailDeskError> {
        switch postJSON(host: host, port: port, path: "/taillink/pair/init", request: request) as Result<(TailLinkPairInitResponse, Int, TailLinkSignalingEndpoint), TailDeskError> {
        case .success(let (decoded, _, _)):
            return decoded.ok ? .success(decoded) : .failure(TailDeskError(message: decoded.error ?? L10n.t("Pairing init failed", "配对初始化失败")))
        case .failure(let err):
            return .failure(err)
        }
    }

    static func pairComplete(host: String, port: UInt16, request: TailLinkPairCompleteRequest) -> Result<TailLinkPairCompleteResponse, TailDeskError> {
        switch postJSON(host: host, port: port, path: "/taillink/pair/complete", request: request, timeout: 8.0) as Result<(TailLinkPairCompleteResponse, Int, TailLinkSignalingEndpoint), TailDeskError> {
        case .success(let (decoded, _, _)):
            return .success(decoded)
        case .failure(let err):
            return .failure(err)
        }
    }
}
