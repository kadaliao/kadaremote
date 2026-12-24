import Darwin
import Foundation
import Network

/// An IPv4 or IPv6 address with port.
public struct SocketAddress: Hashable, Sendable {
    /// Raw sockaddr_in / sockaddr_in6 bytes.
    let raw: Data
    var family: Int32 { raw.count == MemoryLayout<sockaddr_in6>.size ? AF_INET6 : AF_INET }

    init(raw: Data) { self.raw = raw }

    public init(ipv4: IPv4Address, port: UInt16) {
        var sa = sockaddr_in()
        sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sa.sin_family = sa_family_t(AF_INET)
        sa.sin_port = port.bigEndian
        _ = withUnsafeMutableBytes(of: &sa.sin_addr) { ipv4.rawValue.copyBytes(to: $0) }
        raw = withUnsafeBytes(of: sa) { Data($0) }
    }

    public init(ipv6: IPv6Address, port: UInt16) {
        var sa = sockaddr_in6()
        sa.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        sa.sin6_family = sa_family_t(AF_INET6)
        sa.sin6_port = port.bigEndian
        sa.sin6_scope_id = UInt32(ipv6.interface?.index ?? 0)
        _ = withUnsafeMutableBytes(of: &sa.sin6_addr) { ipv6.rawValue.copyBytes(to: $0) }
        raw = withUnsafeBytes(of: sa) { Data($0) }
    }

    public init?(endpoint: NWEndpoint) {
        guard case .hostPort(let host, let port) = endpoint else { return nil }
        switch host {
        case .ipv4(let a): self.init(ipv4: a, port: port.rawValue)
        case .ipv6(let a): self.init(ipv6: a, port: port.rawValue)
        default: return nil
        }
    }

    public func withPort(_ port: UInt16) -> SocketAddress {
        var copy = raw
        // Same offset in both sockaddr layouts.
        copy[2] = UInt8(port >> 8)
        copy[3] = UInt8(port & 0xff)
        return SocketAddress(raw: copy)
    }

    /// Address bytes, with IPv4-mapped IPv6 reduced to four bytes.
    var bytes: [UInt8] {
        if family == AF_INET { return Array(raw[4..<8]) }
        let v6 = Array(raw[8..<24])
        return v6.prefix(10).allSatisfy { $0 == 0 } && v6[10] == 0xff && v6[11] == 0xff ? Array(v6[12...]) : v6
    }

    public var ip: String {
        let b = bytes
        if b.count == 4 { return b.map(String.init).joined(separator: ".") }
        return IPv6Address(Data(b)).map { "\($0)" } ?? ""
    }

    public var isLoopback: Bool {
        let b = bytes
        return b.count == 4 ? b[0] == 127 : b == [UInt8](repeating: 0, count: 15) + [1]
    }

    /// 100.64.0.0/10 or fd7a:115c:a1e0::/48.
    public var isTailnet: Bool {
        let b = bytes
        return b.count == 4 ? b[0] == 100 && b[1] & 0xc0 == 64 : b.starts(with: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0])
    }
}

/// Non-blocking UDP socket that hands every datagram to one callback on its own queue.
public final class UDPSocket: @unchecked Sendable {
    private let fd: Int32
    private let queue = DispatchQueue(label: "kada.udp", qos: .userInteractive)
    private var source: (any DispatchSourceRead)?
    private let connected: Bool

    /// Binds all interfaces, IPv4 and IPv6.
    public init(port: UInt16) throws {
        fd = try Self.open(AF_INET6)
        connected = false
        var off: Int32 = 0, on: Int32 = 1
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, 4)
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, 4)
        let any = SocketAddress(ipv6: .any, port: port)
        guard Self.with(any, { bind(fd, $0, $1) }) == 0 else { throw Self.failure(fd) }
    }

    public init(connectedTo address: SocketAddress) throws {
        fd = try Self.open(address.family)
        connected = true
        guard Self.with(address, { connect(fd, $0, $1) }) == 0 else { throw Self.failure(fd) }
    }

    private static func open(_ family: Int32) throws -> Int32 {
        let fd = socket(family, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw NWError.posix(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        var size: Int32 = 4 << 20
        while setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, 4) != 0, size > 65536 { size /= 2 }
        size = 4 << 20
        while setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, 4) != 0, size > 65536 { size /= 2 }
        var service = NET_SERVICE_TYPE_VI
        setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &service, 4)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        return fd
    }

    private static func failure(_ fd: Int32) -> Error {
        let code = POSIXErrorCode(rawValue: errno) ?? .EIO
        Darwin.close(fd)
        return NWError.posix(code)
    }

    private static func with<T>(_ address: SocketAddress, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        address.raw.withUnsafeBytes { body($0.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t($0.count)) }
    }

    public func start(_ onReceive: @escaping @Sendable (Data, SocketAddress?) -> Void) {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let fd = fd, connected = connected
        source.setEventHandler {
            var buffer = [UInt8](repeating: 0, count: 2048)
            var from = sockaddr_storage()
            while true {
                var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let n = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &length) }
                }
                if n < 0 { break }
                let data = Data(buffer[0..<n])
                onReceive(data, connected ? nil : withUnsafeBytes(of: &from) { SocketAddress(raw: Data($0.prefix(Int(length)))) })
            }
        }
        source.setCancelHandler { Darwin.close(fd) }
        source.activate()
        self.source = source
    }

    public func send(_ data: Data, to address: SocketAddress? = nil) {
        data.withUnsafeBytes { bytes in
            if let address {
                _ = Self.with(address) { sendto(fd, bytes.baseAddress, bytes.count, 0, $0, $1) }
            } else {
                _ = Darwin.send(fd, bytes.baseAddress, bytes.count, 0)
            }
        }
    }

    public func close() {
        source?.cancel()
        source = nil
    }

    deinit { close() }
}
