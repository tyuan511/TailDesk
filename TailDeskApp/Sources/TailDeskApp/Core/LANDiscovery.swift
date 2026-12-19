import Darwin
import Foundation

struct LANDiscoveredHost: Identifiable, Hashable, Sendable {
    var id: String { "\(host):\(port)" }
    let name: String
    let host: String
    let port: UInt16
    let deviceID: String
    let pinRequired: Bool
}

/// Zero-config LAN discovery using Bonjour/mDNS (`_taildesk._tcp.`).
/// Only Macs actively running TailDesk's host service advertise and appear here.
@MainActor
final class LANDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    static let serviceType = "_taildesk._tcp."

    var onHostsChanged: (([LANDiscoveredHost]) -> Void)?

    private var advertiser: NetService?
    private var browser: NetServiceBrowser?
    private var pendingServices: [NetService] = []
    private var resolvedHosts: [String: LANDiscoveredHost] = [:]
    private var ownDeviceID: String = ""

    func startAdvertising(name: String, port: UInt16, deviceID: String, pinRequired: Bool) {
        stopAdvertising()
        ownDeviceID = deviceID

        let svc = NetService(domain: "local.", type: Self.serviceType, name: name, port: Int32(port))
        let txt: [String: Data] = [
            "id": Data(deviceID.utf8),
            "name": Data(name.utf8),
            "os": Data("macos".utf8),
            "pin": Data((pinRequired ? "1" : "0").utf8),
        ]
        svc.setTXTRecord(NetService.data(fromTXTRecord: txt))
        svc.publish()
        advertiser = svc
    }

    func stopAdvertising() {
        advertiser?.stop()
        advertiser = nil
    }

    func startBrowsing(ownDeviceID: String) {
        self.ownDeviceID = ownDeviceID
        stopBrowsing()

        let b = NetServiceBrowser()
        b.delegate = self
        b.searchForServices(ofType: Self.serviceType, inDomain: "local.")
        browser = b
    }

    func stopBrowsing() {
        browser?.delegate = nil
        browser?.stop()
        browser = nil
        for svc in pendingServices {
            svc.delegate = nil
            svc.stop()
        }
        pendingServices.removeAll()
        resolvedHosts.removeAll()
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        let box = UncheckedService(service: service)
        MainActor.assumeIsolated {
            guard self.browser != nil else { return }
            let svc = box.service
            svc.delegate = self
            self.pendingServices.append(svc)
            svc.resolve(withTimeout: 3.0)
        }
    }

    private struct UncheckedService: @unchecked Sendable {
        let service: NetService
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        let key = service.name
        MainActor.assumeIsolated {
            for svc in self.pendingServices where svc.name == key {
                svc.delegate = nil
                svc.stop()
            }
            self.pendingServices.removeAll { $0.name == key }
            self.resolvedHosts.removeValue(forKey: key)
            self.emit()
        }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        let box = UncheckedService(service: sender)
        let key = sender.name
        MainActor.assumeIsolated {
            let svc = box.service
            svc.delegate = nil
            svc.stop()
            self.pendingServices.removeAll { $0 === svc || $0.name == key }
        }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let box = UncheckedService(service: sender)
        let svcName = sender.name
        let port = UInt16(max(1, min(65535, sender.port)))
        let addrs = sender.addresses ?? []
        let txtData = sender.txtRecordData()

        var ipv4: String?
        var ipv6: String?
        for data in addrs {
            if ipv4 == nil, let ip = Self.extractIPv4(from: data) {
                ipv4 = ip
            } else if ipv6 == nil, let ip6 = Self.extractIPv6(from: data) {
                ipv6 = ip6
            }
        }

        var deviceID = ""
        var displayName = svcName
        var pinReq = false
        var isMacOS = true
        if let txtData {
            let dict = NetService.dictionary(fromTXTRecord: txtData)
            if let d = dict["id"], let s = String(data: d, encoding: .utf8) { deviceID = s }
            if let d = dict["name"], let s = String(data: d, encoding: .utf8), !s.isEmpty { displayName = s }
            if let d = dict["pin"], let s = String(data: d, encoding: .utf8) { pinReq = (s == "1") }
            if let d = dict["os"], let s = String(data: d, encoding: .utf8), !s.lowercased().contains("mac") {
                isMacOS = false
            }
        }

        MainActor.assumeIsolated {
            let svc = box.service
            let stillTracked = self.pendingServices.contains { $0 === svc }
            svc.delegate = nil
            svc.stop()
            self.pendingServices.removeAll { $0 === svc }
            guard stillTracked, self.browser != nil, isMacOS, let hostIP = ipv4 ?? ipv6 else { return }
            if !deviceID.isEmpty && deviceID == self.ownDeviceID {
                return
            }
            self.resolvedHosts[svcName] = LANDiscoveredHost(
                name: displayName,
                host: hostIP,
                port: port,
                deviceID: deviceID,
                pinRequired: pinReq
            )
            self.emit()
        }
    }

    private func emit() {
        let sorted = resolvedHosts.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        onHostsChanged?(Array(sorted))
    }

    nonisolated private static func extractIPv4(from data: Data) -> String? {
        data.withUnsafeBytes { raw -> String? in
            guard raw.count >= MemoryLayout<sockaddr_in>.size,
                  let ptr = raw.baseAddress?.assumingMemoryBound(to: sockaddr.self) else { return nil }
            guard ptr.pointee.sa_family == sa_family_t(AF_INET) else { return nil }
            var sin = raw.loadUnaligned(as: sockaddr_in.self)
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
            let ip = String(decoding: buf.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
            return ip.hasPrefix("127.") ? nil : ip
        }
    }

    nonisolated private static func extractIPv6(from data: Data) -> String? {
        data.withUnsafeBytes { raw -> String? in
            guard raw.count >= MemoryLayout<sockaddr_in6>.size,
                  let ptr = raw.baseAddress?.assumingMemoryBound(to: sockaddr.self) else { return nil }
            guard ptr.pointee.sa_family == sa_family_t(AF_INET6) else { return nil }
            var sin6 = raw.loadUnaligned(as: sockaddr_in6.self)
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &sin6.sin6_addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
            let ip = String(decoding: buf.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
            if ip == "::1" || ip.lowercased().hasPrefix("fe80:") { return nil }
            return ip
        }
    }
}
