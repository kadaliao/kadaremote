import Darwin
import Foundation

/// TCP on this device's own addresses, out of reach for everything else on the network.
public enum Loopback {
    /// Servers that listen on `localhost` often take only one of the two.
    private static func addresses(_ port: UInt16) -> [SocketAddress] {
        [SocketAddress(ipv4: .loopback, port: port), SocketAddress(ipv6: .loopback, port: port)]
    }

    /// Connects to a program on this device. Blocks, though rarely for long: there is no network in between.
    public static func connect(to port: Int, timeout milliseconds: Int32 = 3000) -> Int32? {
        guard let port = UInt16(exactly: port), port > 0 else { return nil }
        for address in addresses(port) {
            guard let socket = socket(for: address) else { continue }
            if with(address, { Darwin.connect(socket, $0, $1) }) == 0 { return socket }
            if errno == EINPROGRESS {
                var wait = pollfd(fd: socket, events: Int16(POLLOUT), revents: 0)
                var error: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
                if poll(&wait, 1, milliseconds) == 1, getsockopt(socket, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 { return socket }
            }
            close(socket)
        }
        return nil
    }

    /// Whether another program listens on this port on all addresses. Listening on just this
    /// device's own would work all the same, and quietly take that program's connections away.
    public static func isTaken(_ port: Int) -> Bool {
        guard let port = UInt16(exactly: port) else { return true }
        return [SocketAddress(ipv4: .any, port: port), SocketAddress(ipv6: .any, port: port)].contains { address in
            guard let socket = socket(for: address) else { return false }
            defer { close(socket) }
            return with(address, { bind(socket, $0, $1) }) != 0 && errno == EADDRINUSE
        }
    }

    /// A socket bound to one of this device's own addresses. Nil with `errno` if that fails.
    fileprivate static func listen(on address: SocketAddress) -> Int32? {
        guard let socket = socket(for: address) else { return nil }
        guard with(address, { bind(socket, $0, $1) }) == 0, Darwin.listen(socket, 128) == 0 else {
            let why = errno
            close(socket)
            errno = why
            return nil
        }
        return socket
    }

    /// Both of this device's own addresses on one port, or none.
    fileprivate static func listen(on port: UInt16) -> (port: UInt16, sockets: [Int32])? {
        guard let first = listen(on: SocketAddress(ipv4: .loopback, port: port)) else { return nil }
        var port = port
        if port == 0 {
            var chosen = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &chosen) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(first, $0, &size) } }
            port = UInt16(bigEndian: chosen.sin_port)
        }
        if let second = listen(on: SocketAddress(ipv6: .loopback, port: port)) { return (port, [first, second]) }
        // Fine without IPv6, but not if someone else would answer there.
        guard errno != EADDRINUSE else { close(first); return nil }
        return (port, [first])
    }

    private static func socket(for address: SocketAddress) -> Int32? {
        let socket = Darwin.socket(address.family, SOCK_STREAM, 0)
        guard socket >= 0 else { return nil }
        prepare(socket)
        var on: Int32 = 1
        // Connections that ended a moment ago would otherwise keep the port.
        setsockopt(socket, SOL_SOCKET, SO_REUSEADDR, &on, 4)
        if address.family == AF_INET6 { setsockopt(socket, IPPROTO_IPV6, IPV6_V6ONLY, &on, 4) }
        return socket
    }

    fileprivate static func prepare(_ socket: Int32) {
        var on: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        setsockopt(socket, IPPROTO_TCP, TCP_NODELAY, &on, 4)
        _ = fcntl(socket, F_SETFL, O_NONBLOCK)
        // The shells this app starts outlive it and would hold on to the port.
        _ = fcntl(socket, F_SETFD, FD_CLOEXEC)
    }

    /// When it is closed, the program at the other end sees a broken connection, not a complete answer.
    static func breakOnClose(_ socket: Int32) {
        var now = linger(l_onoff: 1, l_linger: 0)
        setsockopt(socket, SOL_SOCKET, SO_LINGER, &now, socklen_t(MemoryLayout<linger>.size))
    }

    static func abort(_ socket: Int32) {
        breakOnClose(socket)
        close(socket)
    }

    private static func with<T>(_ address: SocketAddress, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        address.raw.withUnsafeBytes { body($0.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t($0.count)) }
    }

    /// Apps start out with 256 files; a few browser tabs would use that up.
    static let roomForSockets: Void = {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0, limit.rlim_cur < 4096 else { return }
        limit.rlim_cur = min(4096, limit.rlim_max)
        setrlimit(RLIMIT_NOFILE, &limit)
    }()
}

/// Takes connections from programs on this device.
public final class LoopbackListener: Sendable {
    public let port: Int
    private let sources: [any DispatchSourceRead]
    private let closing = DispatchGroup()

    /// On the same port if it is free, otherwise on one that is easy to guess: 5173 becomes 15173.
    public static func open(like port: Int, accept: @escaping @Sendable (Int32) -> Void) -> LoopbackListener? {
        for candidate in candidates(for: port) where !Loopback.isTaken(candidate) {
            if let found = UInt16(exactly: candidate).flatMap(Loopback.listen(on:)) { return LoopbackListener(found, accept) }
        }
        return Loopback.listen(on: 0).map { LoopbackListener($0, accept) }
    }

    /// Always in the same order, so that a port gets the same number again after an interruption.
    static func candidates(for port: Int) -> [Int] {
        // Apps may not listen below 1024: 80 becomes 8080, 443 becomes 8443.
        let first = port < 1024 ? port + 8000 : port
        return Array(stride(from: first, through: 65535, by: 10000)) + stride(from: first - 10000, through: 1024, by: -10000)
    }

    private init(_ found: (port: UInt16, sockets: [Int32]), _ accept: @escaping @Sendable (Int32) -> Void) {
        port = Int(found.port)
        let queue = DispatchQueue(label: "kada.listener", qos: .userInitiated)
        let closing = closing
        sources = found.sockets.map { socket in
            let source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue)
            source.setEventHandler {
                while true {
                    let new = Darwin.accept(socket, nil, nil)
                    guard new >= 0 else {
                        // Out of files: this would be called again at once.
                        if errno == EMFILE || errno == ENFILE { usleep(50_000) }
                        return
                    }
                    Loopback.prepare(new)
                    accept(new)
                }
            }
            closing.enter()
            source.setCancelHandler { Darwin.close(socket); closing.leave() }
            source.activate()
            return source
        }
    }

    /// The port is free again when this returns.
    public func close() {
        for source in sources { source.cancel() }
        closing.wait()
    }

    deinit { for source in sources { source.cancel() } }
}
