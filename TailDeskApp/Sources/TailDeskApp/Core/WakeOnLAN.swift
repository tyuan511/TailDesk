import Darwin
import Foundation

/// Pure-Swift Wake-on-LAN (Magic Packet) sender and LAN ARP MAC address lookup helper.
enum WakeOnLAN {
    /// Parses a MAC address string like `"AA:BB:CC:DD:EE:FF"` or `"aa-bb-cc-dd-ee-ff"` into 6 bytes.
    static func parseMAC(_ raw: String) -> [UInt8]? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: ":")
        let parts = cleaned.split(separator: ":")
        guard parts.count == 6 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(6)
        for p in parts {
            guard let b = UInt8(p, radix: 16) else { return nil }
            bytes.append(b)
        }
        return bytes
    }

    static func formatMAC(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// Sends 3 UDP Magic Packets (`6×0xFF + 16×MAC`) to `255.255.255.255:9` and subnet broadcast (if derivable from `targetIP`).
    @discardableResult
    static func wake(macAddress: String, targetIP: String? = nil) -> Result<Void, TailDeskError> {
        guard let mac = parseMAC(macAddress) else {
            return .failure(TailDeskError(message: L10n.t("Invalid MAC address format (expected AA:BB:CC:DD:EE:FF)", "MAC 地址格式无效（应为 AA:BB:CC:DD:EE:FF）")))
        }

        var packet = [UInt8](repeating: 0xFF, count: 6)
        packet.reserveCapacity(102)
        for _ in 0..<16 {
            packet.append(contentsOf: mac)
        }

        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            return .failure(TailDeskError(message: L10n.t("Failed to open UDP socket for Wake-on-LAN", "无法创建 Wake-on-LAN UDP 套接字")))
        }
        defer { Darwin.close(fd) }

        var broadcast: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &broadcast, socklen_t(MemoryLayout<Int32>.size))

        var destinations = ["255.255.255.255"]
        if let ip = targetIP {
            let octets = ip.split(separator: ".")
            if octets.count == 4 {
                destinations.append("\(octets[0]).\(octets[1]).\(octets[2]).255")
            }
        }

        var sentAny = false
        for dest in destinations {
            for port: UInt16 in [9, 7] {
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = port.bigEndian
                guard inet_pton(AF_INET, dest, &addr.sin_addr) == 1 else { continue }
                let rc = packet.withUnsafeBytes { rawBuf in
                    withUnsafePointer(to: &addr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            Darwin.sendto(fd, rawBuf.baseAddress, rawBuf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                if rc == packet.count {
                    sentAny = true
                }
            }
        }

        return sentAny
            ? .success(())
            : .failure(TailDeskError(message: L10n.t("Failed to broadcast Wake-on-LAN packet", "发送 Wake-on-LAN 唤醒包失败")))
    }

    /// Best-effort lookup of a LAN IP's MAC address from macOS's local ARP table (`arp -n <ip>`).
    static func lookupARP(ip: String) -> String? {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        var addr4 = in_addr()
        guard trimmed.withCString({ inet_pton(AF_INET, $0, &addr4) == 1 }) else {
            return nil
        }
        let hostOrder = UInt32(bigEndian: addr4.s_addr)
        let firstOctet = (hostOrder >> 24) & 0xFF
        // Skip loopback (127.0.0.0/8), CGNAT/Tailscale (100.64.0.0/10), unspecified (0/8), multicast/broadcast (>=224)
        if firstOctet == 0 || firstOctet == 127 || firstOctet >= 224 { return nil }
        if firstOctet == 100 && ((hostOrder >> 16) & 0xC0) == 64 { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/arp")
        proc.arguments = ["-n", trimmed]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0, let out = String(data: data, encoding: .utf8) else { return nil }
        // Format: "? (192.168.1.10) at aa:bb:cc:dd:ee:ff on en0 ifscope [ethernet]"
        guard let atRange = out.range(of: " at ") else { return nil }
        let rest = out[atRange.upperBound...]
        guard let token = rest.split(separator: " ").first else { return nil }
        let normalized = token.split(separator: ":").map { $0.count == 1 ? "0\($0)" : String($0) }.joined(separator: ":")
        guard let parsed = parseMAC(normalized) else { return nil }
        return formatMAC(parsed)
    }
}
