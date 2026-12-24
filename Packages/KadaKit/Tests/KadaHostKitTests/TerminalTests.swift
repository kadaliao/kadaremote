#if os(macOS)
import Foundation
import KadaClientKit
import KadaCore
import Testing
@testable import KadaHostKit

/// A host on this Mac and a viewer that is already paired with it.
@MainActor
private final class Pair {
    let host: HostService
    let store: DeviceStore
    let identity: DeviceIdentity
    let me = PeerDescription(name: "test", model: "test")
    let device: SavedDevice
    private let folder = URL.temporaryDirectory.appending(path: "kada-" + UUID().uuidString)

    init(allowed: Bool = true) async throws {
        // Dry runs use a plain shell instead of the user's own.
        DryRun.log = { _ in }
        var options = HostService.Options()
        options.port = UInt16.random(in: 20000...45000)
        options.allowLAN = false
        options.trustTailnetAccount = false
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        host = try HostService(options: options, directory: folder.appending(path: "host"))
        host.allowsTerminals = allowed
        host.start()
        #expect(host.state == .running)
        identity = try DeviceIdentity.loadOrCreate(in: folder.appending(path: "viewer"))
        store = DeviceStore(directory: folder.appending(path: "viewer"))
        let key = host.identity.publicKey
        device = store.add(SavedDevice(name: "host", addresses: ["127.0.0.1"], port: options.port))
        store.update(device.id) { $0.key = key }
        try await pair(identity)
    }

    func pair(_ identity: DeviceIdentity) async throws {
        let hit = try #require(await Prober.firstReachable(["127.0.0.1"], port: host.options.port))
        let code = host.pairingCode
        let link = try await ControlLink.connect(to: hit.endpoint, identity: identity, me: me, expectedKey: host.identity.publicKey) { _ in code }
        link.close()
    }

    func terminal(as other: DeviceIdentity? = nil) -> Screen { Screen(RemoteTerminal(deviceID: device.id, store: store, identity: other ?? identity, me: me)) }

    func close() {
        host.stop()
        try? FileManager.default.removeItem(at: folder)
    }
}

/// Collects what a terminal shows.
@MainActor
private final class Screen {
    let terminal: RemoteTerminal
    var shown = Data()
    var old = 0
    var resets = 0
    var text: String { String(decoding: shown, as: UTF8.self) }

    init(_ terminal: RemoteTerminal) {
        self.terminal = terminal
        terminal.onOutput = { [unowned self] data, old in shown.append(data); if old { self.old += data.count } }
        terminal.onReset = { [unowned self] in shown = Data(); resets += 1 }
    }

    var isOpen: Bool { terminal.state == .open }
    var isLocked: Bool { if case .locked = terminal.state { true } else { false } }
    var wrong: String? { if case .locked(let why) = terminal.state { why } else { nil } }

    func start() async throws {
        terminal.start(columns: 90, rows: 30)
        try await enter()
    }

    func enter(_ password: String = DryRun.password) async throws {
        try await until("lock") { self.isLocked }
        terminal.unlock(password)
        try await until("open") { self.isOpen }
    }

    func type(_ line: String) { terminal.send(Data((line + "\r").utf8)) }

    func until(_ what: String, seconds: Double = 10, _ done: () -> Bool) async throws {
        let limit = Date.now + seconds
        while !done() {
            guard Date.now < limit else { Issue.record("waited for \(what), state \(terminal.state), shown: \(text.suffix(300))"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(15))
        }
    }
}

@Suite(.serialized) @MainActor struct Terminals {
    @Test func runsCommandsAndFollowsTheSize() async throws {
        let pair = try await Pair()
        defer { pair.close() }
        let s = pair.terminal()
        try await s.start()
        // The sum only appears if a shell worked it out; what was typed is echoed as well.
        s.type("echo sum-$((40+2)); stty size; tty; echo 中文 $TERM")
        try await s.until("output") { s.text.contains("sum-42") && s.text.contains("30 90") && s.text.contains("/dev/ttys") && s.text.contains("中文 xterm-256color") }
        s.terminal.resize(columns: 50, rows: 20)
        s.type("stty size")
        try await s.until("new size") { s.text.contains("20 50") }
        #expect(pair.host.terminals.map(\.name) == ["test"])
        // ⌃C reaches the program in front, so the terminal really controls its jobs.
        // Not before it runs: the shell itself shrugs ⌃C off.
        s.type("sh -c 'echo asleep-$((4+4)); exec sleep 60' && echo rest-$((1+1))")
        try await s.until("command to start") { s.text.contains("asleep-8") }
        s.terminal.send(Data([3]))
        s.type("echo back-$((2+3))")
        try await s.until("interrupt") { s.text.contains("back-5") }
        #expect(!s.text.contains("rest-2"))
        s.type("exit")
        try await s.until("end") { if case .ended = s.terminal.state { true } else { false } }
        try await s.until("host to forget it") { pair.host.terminals.isEmpty }
        // And another one can be opened.
        s.terminal.restart()
        try await s.enter()
        try await s.until("an empty screen") { s.resets == 1 && s.text.hasSuffix("$ ") && !s.text.contains("back-5") }
        s.terminal.close()
    }

    @Test func goesOnWithoutAViewer() async throws {
        let pair = try await Pair()
        defer { pair.close() }
        let first = pair.terminal()
        try await first.start()
        first.type("NAME=kept; (sleep 0.6; echo while-away-$((3*3))) &")
        try await Task.sleep(for: .milliseconds(200))
        first.terminal.close()
        #expect(!first.text.contains("while-away-9"))
        try await Task.sleep(for: .milliseconds(900))
        // The same screen gets exactly what it missed.
        let before = first.shown
        first.terminal.start(columns: 90, rows: 30)
        try await first.until("missed output") { first.text.contains("while-away-9") }
        #expect(first.resets == 0 && first.old > 0 && first.shown.starts(with: before))
        // A new screen gets everything, marked as old. The other one is let go.
        first.terminal.close()
        let second = pair.terminal()
        try await second.start()
        try await second.until("replay") { second.shown.count >= first.shown.count }
        #expect(second.shown == first.shown && second.old == second.shown.count)
        second.type("echo $NAME-$((5+5))")
        try await second.until("same shell") { second.text.contains("kept-10") }
        #expect(pair.host.terminals.count == 1)
        second.terminal.close()
    }

    @Test func floodsArriveWholeAndCanBeStopped() async throws {
        let pair = try await Pair()
        defer { pair.close() }
        let s = pair.terminal()
        try await s.start()
        s.type("stty -echo -onlcr; echo ready-$((1+1)); seq 1 200000; echo done-$((7*7))")
        try await s.until("flood", seconds: 30) { s.text.hasSuffix("done-49\n$ ") }
        let numbers = s.text.components(separatedBy: "ready-2\n").last!.components(separatedBy: "\n").compactMap(Int.init)
        #expect(numbers == Array(1...200_000))
        s.type("yes")
        try await Task.sleep(for: .milliseconds(400))
        s.terminal.send(Data([3]))
        s.type("echo stopped-$((8*8))")
        try await s.until("stop") { s.text.suffix(400).contains("stopped-64") }
        // Longer than what is kept: a new screen starts at a full line.
        s.terminal.close()
        let late = pair.terminal()
        try await late.start()
        try await late.until("replay") { late.text.contains("stopped-64") }
        #expect(late.shown.count <= TerminalShell.kept * 5 / 4 && late.text.hasPrefix("y\n"))
        late.terminal.close()
    }

    @Test func longPastesArriveWhole() async throws {
        let pair = try await Pair()
        defer { pair.close() }
        let s = pair.terminal()
        try await s.start()
        s.type("stty -echo; cat > pasted.$$; cksum < pasted.$$; rm pasted.$$; echo over-$((6*6))")
        try await Task.sleep(for: .milliseconds(300))
        let text = (1...6000).map { "line \($0) 中文 of something long enough\n" }.joined()
        s.terminal.send(Data(text.utf8))
        s.terminal.send(Data([4]))
        try await s.until("paste", seconds: 20) { s.text.contains("over-36") }
        #expect(s.text.contains(" \(text.utf8.count)"), "\(s.text.suffix(200))")
        s.terminal.close()
    }

    @Test func reconnectsByItself() async throws {
        let pair = try await Pair()
        defer { pair.close() }
        let s = pair.terminal()
        try await s.start()
        s.type("X=still-here")
        try await Task.sleep(for: .milliseconds(200))
        // Changing the port of entry restarts the listener but not the shells.
        pair.host.options.trustTailnetAccount = true
        s.terminal.resume()
        try await Task.sleep(for: .milliseconds(100))
        s.terminal.close()
        try await Task.sleep(for: .milliseconds(500))
        s.terminal.start(columns: 90, rows: 30)
        try await s.until("reconnection") { s.terminal.state == .open }
        s.type("echo $X-$((9*9))")
        try await s.until("same shell") { s.text.contains("still-here-81") }
        s.terminal.close()
    }

    @Test func opensOnlyWithThePassword() async throws {
        let pair = try await Pair()
        defer { pair.close() }
        let s = pair.terminal()
        s.terminal.start(columns: 90, rows: 30)
        try await s.until("lock") { s.isLocked }
        #expect(s.wrong == nil && pair.host.terminals.isEmpty)
        // Typing before that goes nowhere.
        s.type("echo early-$((1+1))")
        s.terminal.unlock("something else")
        try await s.until("refusal") { s.wrong == "密码不对" }
        #expect(pair.host.terminals.isEmpty)
        try await s.enter()
        s.type("KEPT=yes; echo first-$((2+2))")
        try await s.until("output") { s.text.contains("first-4") }
        #expect(!s.text.contains("early-2"))

        // The same screen gets back in by itself, another one of the same device does not.
        s.terminal.resume()
        s.terminal.close()
        s.terminal.start(columns: 90, rows: 30)
        try await s.until("reconnection") { s.isOpen }
        s.terminal.close()
        let again = pair.terminal()
        again.terminal.start(columns: 90, rows: 30)
        try await again.until("lock") { again.isLocked }
        try await Task.sleep(for: .milliseconds(200))
        #expect(again.shown.isEmpty)
        try await again.enter()
        again.type("echo $KEPT-$((3+3))")
        try await again.until("same shell") { again.text.contains("yes-6") }
        // Which locks out the first.
        again.terminal.close()
        s.terminal.start(columns: 90, rows: 30)
        try await s.until("lock") { s.isLocked }
        s.terminal.close()
    }

    @Test func aRemovedDeviceIsOut() async throws {
        let pair = try await Pair()
        defer { pair.close() }
        let s = pair.terminal()
        s.terminal.start(columns: 90, rows: 30)
        try await s.until("lock") { s.isLocked }
        // Its connection is still there.
        pair.host.forget(try #require(pair.host.trusted.first))
        s.terminal.unlock(DryRun.password)
        try await s.until("refusal") { if case .failed(let why) = s.terminal.state { why.contains("已被移除") } else { false } }
        #expect(pair.host.terminals.isEmpty)
    }

    @Test func guessingGetsSlow() async throws {
        let gate = PasswordGate { $0 == "right" }
        for _ in 1..<PasswordGate.attempts { #expect(try await gate.refusal(of: "wrong") == "密码不对") }
        // The right one starts the count again.
        #expect(try await gate.refusal(of: "right") == nil)
        for _ in 1..<PasswordGate.attempts { #expect(try await gate.refusal(of: "wrong") == "密码不对") }
        #expect(gate.blocked == nil)
        #expect(try await gate.refusal(of: "wrong")?.contains("1 分钟") == true)
        #expect(gate.blocked != nil)
        #expect(try await gate.refusal(of: "right") != nil, "not even the right one for now")
        #expect(try await PasswordGate { _ in true }.refusal(of: "") != nil, "never without one")

        // Several at once don't get around the count.
        let slow = PasswordGate { _ in try await Task.sleep(for: .milliseconds(50)); return true }
        async let a = slow.refusal(of: "x"), b = slow.refusal(of: "x"), c = slow.refusal(of: "x")
        #expect(try await [a, b, c].filter { $0 == nil }.count == 1)
    }

    @Test func onlyWhereAllowedAndOnlyOnesOwn() async throws {
        let pair = try await Pair(allowed: false)
        defer { pair.close() }
        let s = pair.terminal()
        s.terminal.start(columns: 80, rows: 24)
        try await s.until("refusal") { if case .failed(let why) = s.terminal.state { why.contains("没有允许终端") } else { false } }
        #expect(pair.host.terminals.isEmpty && pair.host.info().terminal == false)

        pair.host.allowsTerminals = true
        s.terminal.restart()
        try await s.enter()
        s.type("echo mine-$((3+4))")
        try await s.until("output") { s.text.contains("mine-7") }

        // Another paired device gets a shell of its own.
        let folder = URL.temporaryDirectory.appending(path: "kada-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let other = try DeviceIdentity.loadOrCreate(in: folder)
        try await pair.pair(other)
        let o = pair.terminal(as: other)
        try await o.start()
        o.type("echo other-$((4+4))")
        try await o.until("output") { o.text.contains("other-8") }
        #expect(!o.text.contains("mine-7") && pair.host.terminals.count == 2)

        // One that isn't paired gets nothing.
        let stranger = try DeviceIdentity.loadOrCreate(in: folder.appending(path: "stranger"))
        let x = pair.terminal(as: stranger)
        x.terminal.start(columns: 80, rows: 24)
        try await x.until("refusal") { if case .failed = x.terminal.state { true } else { false } }

        // Turning it off ends them all.
        pair.host.allowsTerminals = false
        try await s.until("the end") { if case .failed = s.terminal.state { true } else { false } }
        try await s.until("no shells") { pair.host.terminals.isEmpty }
    }
}
#endif
