#if os(macOS)
import AppKit
import KadaCore

public enum Permissions {
    public static var screenRecording: Bool { CGPreflightScreenCaptureAccess() }
    public static var accessibility: Bool { AXIsProcessTrusted() }

    public static func requestScreenRecording() { CGRequestScreenCaptureAccess() }
    public static func requestAccessibility() {
        // The constant's global is not concurrency-safe; its value is documented.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }
}

public enum Machine {
    public static let model: String = {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buffer = [CChar](repeating: 0, count: max(1, size))
        sysctlbyname("hw.model", &buffer, &size, nil, 0)
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }()

    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.patchVersion > 0 ? "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)" : "\(v.majorVersion).\(v.minorVersion)"
    }

    private static func interfaces<T>(_ family: Int32, _ body: (String, UnsafeMutablePointer<sockaddr>) -> T?) -> [T] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        return sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap { item in
            guard let item, let address = item.pointee.ifa_addr, Int32(address.pointee.sa_family) == family,
                  item.pointee.ifa_flags & UInt32(IFF_UP) != 0 else { return nil }
            let name = String(cString: item.pointee.ifa_name)
            return name.hasPrefix("en") ? body(name, address) : nil
        }
    }

    static func lanAddresses() -> [String] {
        interfaces(AF_INET) { _, address in
            address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                var a = sin.pointee.sin_addr
                var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &a, &text, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
                let s = String(decoding: text.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
                return s.hasPrefix("169.254.") ? nil : s
            }
        }
    }

    static func macAddresses() -> [String] {
        interfaces(AF_LINK) { _, address in
            address.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { sdl in
                guard sdl.pointee.sdl_alen == 6 else { return nil }
                let start = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data)! + Int(sdl.pointee.sdl_nlen)
                let raw = UnsafeRawPointer(sdl)
                return (0..<6).map { String(format: "%02x", raw.load(fromByteOffset: start + $0, as: UInt8.self)) }.joined(separator: ":")
            }
        }
    }
}

public enum WakeOnLAN {
    /// Broadcasts a magic packet for each address on every LAN interface.
    public static func send(_ macs: [String]) {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, 4)
        for mac in macs.prefix(8) {
            let bytes = mac.split(separator: ":").compactMap { UInt8($0, radix: 16) }
            guard bytes.count == 6 else { continue }
            let packet = [UInt8](repeating: 0xff, count: 6) + (0..<16).flatMap { _ in bytes }
            var to = sockaddr_in()
            to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            to.sin_family = sa_family_t(AF_INET)
            to.sin_port = UInt16(9).bigEndian
            to.sin_addr.s_addr = INADDR_BROADCAST
            for _ in 0..<3 {
                _ = withUnsafePointer(to: &to) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, packet, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                }
            }
        }
    }
}
#endif
