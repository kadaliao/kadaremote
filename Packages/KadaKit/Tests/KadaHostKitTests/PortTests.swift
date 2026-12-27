#if os(macOS)
import Darwin
import Foundation
import KadaClientKit
import KadaCore
import Testing
@testable import KadaHostKit

/// A small server on this Mac. It answers on whatever thread, one connection at a time each.
private final class Server: Sendable {
    let port: Int
    private let socket: Int32

    /// `any`: on all addresses, as many development servers do.
    init(v6: Bool = false, any: Bool = false, port wanted: Int = 0, _ serve: @escaping @Sendable (Int32) -> Void) throws {
        let family = v6 ? AF_INET6 : AF_INET
        socket = Darwin.socket(family, SOCK_STREAM, 0)
        var on: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_REUSEADDR, &on, 4)
        var storage = sockaddr_storage()
        var size: socklen_t
        if v6 {
            var a = sockaddr_in6()
            a.sin6_family = sa_family_t(AF_INET6); a.sin6_addr = any ? in6addr_any : in6addr_loopback; a.sin6_port = in_port_t(wanted).bigEndian
            size = socklen_t(MemoryLayout<sockaddr_in6>.size)
            withUnsafeMutableBytes(of: &storage) { $0.storeBytes(of: a, as: sockaddr_in6.self) }
        } else {
            var a = sockaddr_in()
            a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = (any ? INADDR_ANY : INADDR_LOOPBACK).bigEndian; a.sin_port = in_port_t(wanted).bigEndian
            size = socklen_t(MemoryLayout<sockaddr_in>.size)
            withUnsafeMutableBytes(of: &storage) { $0.storeBytes(of: a, as: sockaddr_in.self) }
        }
        let socket = socket
        let bound = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { a in
                bind(socket, a, size) == 0 && listen(socket, 64) == 0 && getsockname(socket, a, &size) == 0
            }
        }
        try #require(bound, "errno \(errno)")
        // Same place in both kinds of address.
        port = withUnsafeBytes(of: storage) { Int($0[2]) << 8 | Int($0[3]) }
        Thread.detachNewThread {
            while true {
                let c = accept(socket, nil, nil)
                guard c >= 0 else { return }
                var on: Int32 = 1
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
                Thread.detachNewThread { serve(c); close(c) }
            }
        }
    }

    func stop() { close(socket) }
}

private func readAll(_ s: Int32) -> Data? {
    var out = Data(), buffer = [UInt8](repeating: 0, count: 1 << 16)
    while true {
        let n = read(s, &buffer, buffer.count)
        if n == 0 { return out }
        guard n > 0 else { return nil }
        out.append(contentsOf: buffer[0..<n])
    }
}

@discardableResult private func writeAll(_ s: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { bytes in
        var done = 0
        while done < bytes.count {
            let n = write(s, bytes.baseAddress! + done, bytes.count - done)
            guard n > 0 else { return false }
            done += n
        }
        return true
    }
}

/// Connects the way a program on the viewer's side would.
private func dial(_ port: Int) -> Int32? {
    guard let s = Loopback.connect(to: port) else { return nil }
    _ = fcntl(s, F_SETFL, 0)
    return s
}

/// Sends, says that this is all, and returns what comes back. Nil if the connection breaks.
private func ask(_ port: Int, _ question: Data) async -> Data? {
    await withCheckedContinuation { done in
        Thread.detachNewThread {
            guard let s = dial(port) else { return done.resume(returning: nil) }
            defer { close(s) }
            Thread.detachNewThread { writeAll(s, question); shutdown(s, SHUT_WR) }
            done.resume(returning: readAll(s))
        }
    }
}

private func noise(_ count: Int) -> Data {
    var x: UInt64 = 88172645463325252
    var out = Data(capacity: count + 8)
    while out.count < count {
        x ^= x << 13; x ^= x >> 7; x ^= x << 17
        withUnsafeBytes(of: x) { out.append(contentsOf: $0) }
    }
    return out.prefix(count)
}

/// Answers with everything it was sent, once the other side is done.
private let echo: @Sendable (Int32) -> Void = { s in if let all = readAll(s) { writeAll(s, all) } }

@Suite(.serialized) @MainActor struct Ports {
    private func until(_ what: String, seconds: Double = 10, _ done: () -> Bool) async throws {
        let limit = Date.now + seconds
        while !done() {
            guard Date.now < limit else { Issue.record("waited for \(what)"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    private func mapper(_ pair: Pair) -> PortMapper { PortMapper(deviceID: pair.device.id, store: pair.store, identity: pair.identity, me: pair.me) }

    /// Everything here is one Mac, so the number itself is always taken by the server.
    private func map(_ port: Int, _ m: PortMapper) async throws -> Int {
        m.setWanted(port, true)
        try await until("port \(port), state \(m.state)") { m.entries.first { $0.port == port }?.local != nil }
        let local = m.entries.first { $0.port == port }!.local!
        #expect(local != port)
        return local
    }

    @Test func carriesConnectionsBothWays() async throws {
        let pair = try await Pair()
        defer { pair.close() }
        pair.host.allowsPorts = true
        let server = try Server(echo), six = try Server(v6: true, echo)
        defer { server.stop(); six.stop() }
        let m = mapper(pair)
        defer { m.close() }
        let a = try await map(server.port, m), b = try await map(six.port, m)
        #expect(await ask(a, Data("hello".utf8)) == Data("hello".utf8))
        // Vite and others listen on ::1 alone.
        #expect(await ask(b, Data("six".utf8)) == Data("six".utf8))
        #expect(await ask(a, Data()) == Data())
        #expect(pair.host.mappings.map(\.name) == ["test"])
        // More than any window, and several at once.
        let big = noise(12_000_000)
        let answers = await withTaskGroup(of: Bool.self) { group in
            for i in 0..<4 { group.addTask { await ask(i % 2 == 0 ? a : b, big) == big } }
            var all: [Bool] = []
            for await right in group { all.append(right) }
            return all
        }
        #expect(answers == [true, true, true, true])
        // Hundreds of short ones leave nothing behind.
        let wrong = await withTaskGroup(of: Bool.self) { group in
            var wrong = 0
            for i in 0..<300 {
                if i >= 40, await group.next() == false { wrong += 1 }
                group.addTask { await ask(a, Data("n\(i)".utf8)) == Data("n\(i)".utf8) }
            }
            for await right in group where !right { wrong += 1 }
            return wrong
        }
        #expect(wrong == 0)
    }

    @Test func oneThatNobodyReadsHoldsUpNothing() async throws {
        let pair = try await Pair()
        defer { pair.close() }
        pair.host.allowsPorts = true
        let sent = Counter()
        let flood = try Server { s in
            let block = noise(1 << 16)
            while writeAll(s, block) { sent.add(block.count) }
        }
        let server = try Server(echo)
        defer { flood.stop(); server.stop() }
        let m = mapper(pair)
        defer { m.close() }
        let a = try await map(flood.port, m), b = try await map(server.port, m)
        let lazy = try #require(dial(a))
        try await Task.sleep(for: .milliseconds(700))
        let before = sent.value
        try await Task.sleep(for: .milliseconds(300))
        // It has come to a stop, with little more than the window and the sockets' own buffers full.
        #expect(sent.value == before && before < 4_000_000, "\(before) then \(sent.value)")
        #expect(await ask(b, noise(3_000_000)) == noise(3_000_000))
        // Leaving ends the program at the other end as well.
        close(lazy)
        try await Task.sleep(for: .milliseconds(300))
        let after = sent.value
        try await Task.sleep(for: .milliseconds(200))
        #expect(sent.value == after)
    }

    @Test func brokenConnectionsLookBroken() async throws {
        let pair = try await Pair()
        defer { pair.close() }
        pair.host.allowsPorts = true
        let server = try Server { s in writeAll(s, Data("half".utf8)); sleep(20) }
        defer { server.stop() }
        let m = mapper(pair)
        defer { m.close() }
        let a = try await map(server.port, m)
        // Nothing listens there: broken off, not an empty answer.
        let nothing = try await map(1, m)
        #expect(await ask(nothing, Data("x".utf8)) == nil)
        // The host itself can't be reached from inside.
        let own = try await map(Int(pair.host.options.port), m)
        #expect(await ask(own, Data("x".utf8)) == nil)
        let waiting = Task { await ask(a, Data("x".utf8)) }
        try await Task.sleep(for: .milliseconds(400))
        pair.host.allowsPorts = false
        #expect(await waiting.value == nil)
        try await until("refusal") { if case .refused = m.state { true } else { false } }
        #expect(m.entries.allSatisfy { $0.local == nil } && dial(a) == nil)
        // Goes on by itself, under the same number.
        pair.host.allowsPorts = true
        try await until("permission") { m.entries.first { $0.port == server.port }?.local == a }
    }

    @Test func refusesUnlessAllowed() async throws {
        let pair = try await Pair()
        defer { pair.close() }
        let server = try Server(echo)
        defer { server.stop() }
        let m = mapper(pair)
        m.setWanted(server.port, true)
        try await until("refusal") { if case .refused = m.state { true } else { false } }
        m.close()
        // A viewer that doesn't care what it was told gets nowhere either.
        let hit = try #require(await Prober.firstReachable(["127.0.0.1"], port: pair.host.options.port))
        let link = try await ControlLink.connect(to: hit.endpoint, identity: pair.identity, me: pair.me, purpose: .ports, expectedKey: pair.host.identity.publicKey) { _ in nil }
        link.send(.tunnelOpen(id: 7, port: server.port))
        link.send(.tunnelData(id: 7), attachment: Data("x".utf8))
        // Nonsense does no harm.
        link.send(.tunnelTaken(id: 7, count: .max))
        link.send(.tunnelTaken(id: 9, count: .min))
        link.send(.tunnelEnd(id: -1))
        var closed = false
        for try await (message, _) in link.messages {
            if case .tunnelData = message { Issue.record("got through") }
            if case .tunnelClosed(7) = message { closed = true; break }
        }
        #expect(closed)
        link.close()
    }

    @Test func removedDevicesAreCutOff() async throws {
        let pair = try await Pair()
        defer { pair.close() }
        pair.host.allowsPorts = true
        let server = try Server(echo)
        defer { server.stop() }
        let m = mapper(pair)
        defer { m.close() }
        let a = try await map(server.port, m)
        pair.host.forget(try #require(pair.host.trusted.first))
        try await until("end") { if case .failed = m.state { true } else { false } }
        #expect(dial(a) == nil && pair.host.mappings.isEmpty)
    }

    @Test func followsProgramsByItself() async throws {
        let pair = try await Pair()
        defer { pair.close() }
        pair.host.allowsPorts = true
        let m = mapper(pair)
        defer { m.close() }
        m.setAutomatic(true)
        try await until("connection") { m.state == .open }
        // Not a server of this process: those are never offered.
        let port = Int.random(in: 20000...45000), folder = URL.temporaryDirectory.resolvingSymlinksInPath()
        func serve() throws -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
            p.arguments = ["-lk", "127.0.0.1", "\(port)"]
            p.currentDirectoryURL = folder
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            try p.run()
            return p
        }
        func entry() -> PortMapper.Entry? { m.entries.first { $0.port == port } }
        // The next number that is easy to guess; another run of these tests may have the first.
        func isMapped(_ m: PortMapper) -> Bool { m.entries.first { $0.port == port }?.local.map { $0 != port && $0 % 10000 == port % 10000 } ?? false }
        let first = try serve()
        defer { first.terminate() }
        try await until("the program") { entry()?.local != nil }
        #expect(entry()?.listening?.program == "nc" && entry()?.listening?.usual == true && isMapped(m))
        let local = try #require(entry()?.local)
        // Gone with the program, back with it.
        first.terminate()
        try await until("its end") { entry() == nil }
        #expect(m.entries.allSatisfy { $0.local != local })
        let second = try serve()
        defer { second.terminate() }
        try await until("its return") { isMapped(m) }
        // Switched off by hand it stays off, and the choice is kept.
        m.setWanted(port, false)
        #expect(entry()?.local == nil && pair.store.device(pair.device.id)?.ports?.single == [port: false])
        m.setWanted(port, true)
        #expect(entry()?.local != nil && pair.store.device(pair.device.id)?.ports?.single == [:])
        // Another mapper on this device, as after a restart of the app, knows what to do.
        m.close()
        let later = mapper(pair)
        defer { later.close() }
        later.start()
        try await until("the same again") { isMapped(later) }
    }

    @Test func programsOnThisDeviceComeFirst() async throws {
        let pair = try await Pair()
        defer { pair.close() }
        pair.host.allowsPorts = true
        let server = try Server(echo)
        defer { server.stop() }
        let m = mapper(pair)
        defer { m.close() }
        let local = try await map(server.port, m)
        // On all addresses, which works although the mapper already has localhost.
        let mine = try Server(any: true, port: local) { s in _ = readAll(s); writeAll(s, Data("mine".utf8)) }
        defer { mine.stop() }
        try await until("the mapper to move") { m.entries.first { $0.port == server.port }?.local.map { $0 != local } ?? false }
        #expect(await ask(local, Data()) == Data("mine".utf8))
        let moved = m.entries.first { $0.port == server.port }!.local!
        #expect(await ask(moved, Data("still".utf8)) == Data("still".utf8))
    }

    @Test func surviveARestartOfTheHost() async throws {
        let pair = try await Pair()
        defer { pair.close() }
        pair.host.allowsPorts = true
        let server = try Server(echo)
        defer { server.stop() }
        let m = mapper(pair)
        defer { m.close() }
        let a = try await map(server.port, m)
        try await pair.restart { $0.allowsPorts = true }
        try await until("the way back", seconds: 20) { m.state == .open && m.entries.first { $0.port == server.port }?.local == a }
        #expect(await ask(a, Data("again".utf8)) == Data("again".utf8))
    }

    @Test func tellsProjectsFromTheRest() {
        func usual(_ port: Int, _ path: String, _ folder: String?) -> Bool { PortScanner.describe(port: port, path: path, folder: folder, home: "/Users/me").usual }
        #expect(usual(5173, "/opt/homebrew/bin/node", "/Users/me/work/shop"))
        #expect(usual(8000, "/opt/homebrew/Cellar/python@3.14/3.14.0/Frameworks/Python.framework/Versions/3.14/Resources/Python.app/Contents/MacOS/Python", "/Users/me/work"))
        #expect(usual(8080, "/Applications/Docker.app/Contents/MacOS/com.docker.backend", "/"))
        #expect(usual(8080, "/Applications/OrbStack.app/Contents/Frameworks/OrbStack Helper.app/Contents/MacOS/OrbStack Helper", "/"))
        #expect(!usual(32222, "/Applications/OrbStack.app/Contents/Frameworks/OrbStack Helper.app/Contents/MacOS/OrbStack Helper", "/"))
        // Services that macOS starts, apps and their debugging ports, helpers with random ports.
        #expect(!usual(5244, "/opt/homebrew/bin/openlist", "/"))
        #expect(!usual(9222, "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "/Users/me/work"))
        #expect(!usual(5000, "/System/Library/CoreServices/ControlCenter.app/Contents/MacOS/ControlCenter", "/"))
        #expect(!usual(5037, "/Users/me/Library/Android/sdk/platform-tools/adb", "/Users/me/work"))
        #expect(!usual(17179, "/opt/homebrew/bin/java", "/Users/me/Library/Application Support/kotlin/daemon"))
        #expect(!usual(57576, "/opt/homebrew/bin/node", "/Users/me/work"))
        #expect(PortScanner.describe(port: 1, path: "/bin/x", folder: "/Users/me/work/shop", home: "/Users/me").folder == "~/work/shop")
        #expect(PortScanner.describe(port: 1, path: "/bin/x", folder: "/Users/melissa", home: "/Users/me").folder == "/Users/melissa")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.sync { n } }
    func add(_ k: Int) { lock.sync { n += k } }
}
#endif
