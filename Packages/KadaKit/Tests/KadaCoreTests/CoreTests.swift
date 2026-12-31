import CryptoKit
import Foundation
import Network
import Testing
@testable import KadaCore

@Suite struct FECAndFrames {
    func payload(_ n: Int, seed: UInt64) -> Data {
        var x = seed
        return Data((0..<n).map { _ in x = x &* 6364136223846793005 &+ 1442695040888963407; return UInt8(truncatingIfNeeded: x >> 33) })
    }

    @Test(arguments: [1, 900, 1200, 40_000, 400_000])
    func roundTripsWithoutLoss(size: Int) {
        let data = payload(size, seed: 7)
        let frame = PacketizedFrame(id: 5, data: data, flags: .key, captureTime: 9, redundancy: 0, now: 0)
        var a = FrameAssembler()
        let out = frame.packets.shuffled().flatMap { a.insert($0, now: 1) }
        #expect(out.count == 1)
        #expect(out.first?.data == data)
        #expect(frame.packets.allSatisfy { $0.count + DatagramCipher.overhead <= Wire.maxDatagram })
    }

    @Test func redundancyRepairsLossWithoutAsking() {
        var rng = SystemRandomNumberGenerator()
        for trial in 0..<60 {
            let data = payload(1 + Int.random(in: 0..<200_000, using: &rng), seed: UInt64(trial))
            let frame = PacketizedFrame(id: 1, data: data, flags: .key, captureTime: 0, redundancy: 0.25, now: 0)
            // Drop as many shards of each block as it has parity.
            var dropped: [UInt8: Int] = [:]
            var a = FrameAssembler()
            var out: [AssembledFrame] = []
            for p in frame.packets.shuffled() {
                var r = ByteReader(p)
                let h = try! ShardHeader(&r)
                if dropped[h.block, default: 0] < Int(h.parityCount) { dropped[h.block, default: 0] += 1; continue }
                out += a.insert(p, now: 1)
            }
            #expect(out.first?.data == data, "trial \(trial)")
        }
    }

    @Test func nackBringsBackMissingShards() {
        let frames = (1...3).map { PacketizedFrame(id: UInt32($0), data: payload(30_000, seed: UInt64($0)), flags: $0 == 1 ? .key : [], captureTime: 0, redundancy: 0, now: 0) }
        var a = FrameAssembler()
        var out: [AssembledFrame] = []
        for p in frames[0].packets { out += a.insert(p, now: 0) }
        // Frame 2 loses two shards, frame 3 is lost entirely but announced.
        for (i, p) in frames[1].packets.enumerated() where i != 3 && i != 11 { out += a.insert(p, now: 1000) }
        a.noteTail(3, now: 1000)
        #expect(out.map(\.id) == [1])
        let nacks = a.poll(now: 30_000, rtt: 10_000).nacks
        #expect(nacks.filter { $0.frame == 2 }.map(\.index).sorted() == [3, 11])
        #expect(nacks.contains(Nack(frame: 3, block: 255, index: 255)))
        // Not asked again within a round trip.
        #expect(a.poll(now: 31_000, rtt: 10_000).nacks.isEmpty)
        for n in nacks { for p in frames[Int(n.frame) - 1].packets(for: n) { out += a.insert(p, now: 40_000) } }
        #expect(out.map(\.id) == [1, 2, 3])
        #expect(out.map(\.data) == (1...3).map { payload(30_000, seed: UInt64($0)) })
    }

    @Test func recoveryFrameSkipsAGap() {
        var a = FrameAssembler()
        func deliver(_ id: UInt32, _ flags: FrameFlags, at now: UInt64) -> [UInt32] {
            PacketizedFrame(id: id, data: payload(100, seed: 1), flags: flags, captureTime: 0, redundancy: 0, now: 0)
                .packets.flatMap { a.insert($0, now: now) }.map(\.id)
        }
        #expect(deliver(10, [], at: 0) == [])
        #expect(a.poll(now: 1, rtt: 1000).need == .keyframe)
        #expect(deliver(11, .key, at: 1000) == [11])
        #expect(deliver(13, [], at: 2000) == [])
        #expect(a.poll(now: 3000, rtt: 1000).need == .none)
        #expect(a.poll(now: 200_000, rtt: 1000).need == .reference)
        #expect(deliver(14, .recovery, at: 210_000) == [14])
        #expect(deliver(15, [], at: 220_000) == [15])
        #expect(a.poll(now: 230_000, rtt: 1000).need == .none)
    }

    @Test func garbageIsIgnored() {
        var a = FrameAssembler()
        for n in 0..<400 { _ = a.insert(payload(n * 3, seed: UInt64(n)), now: 0) }
    }
}

@Suite struct InputChannel {
    @Test func fingersArriveAsSent() throws {
        var tx = InputSender(), rx = InputReceiver()
        let sent: [InputEvent] = [.tap(UnitPoint2D(x: 0, y: 1), clicks: 2, reach: 24), .slide(UnitPoint2D(x: 1, y: 0)), .scroll(dx: 1.5, dy: -20, phase: .changed), .releaseAll]
        sent.forEach { tx.push($0) }
        #expect(try rx.receive(tx.packet(now: 1, retransmitAfter: 10)!) == sent)
    }

    @Test func survivesLossAndDuplicationInOrder() throws {
        var tx = InputSender(), rx = InputReceiver()
        var sent: [InputEvent] = [], got: [InputEvent] = []
        var now: UInt64 = 0
        for i in 0..<600 {
            let e: InputEvent = i % 5 == 0 ? .key(usage: UInt16(i % 200), down: i % 2 == 0) : .scroll(dx: 0, dy: Double(i % 50), phase: .changed)
            tx.push(e); sent.append(e)
            now += 8_000
            if let p = tx.packet(now: now, retransmitAfter: 20_000), i % 3 != 0 {
                got += try rx.receive(p)
                got += try rx.receive(p)
                if i % 4 != 0 { tx.acknowledge(rx.acknowledged) }
            }
        }
        while !tx.isIdle {
            now += 50_000
            if let p = tx.packet(now: now, retransmitAfter: 20_000) { got += try rx.receive(p) }
            tx.acknowledge(rx.acknowledged)
        }
        #expect(got == sent)
    }

    @Test func unsentMovesCollapse() throws {
        var tx = InputSender(), rx = InputReceiver()
        for i in 0..<10 { tx.push(.move(UnitPoint2D(x: Double(i) / 10, y: 0))) }
        let packet = tx.packet(now: 1, retransmitAfter: 1)
        let events = try rx.receive(try #require(packet))
        #expect(events.count == 1)
    }

    @Test func longTextKeepsCharactersWhole() {
        let text = String(repeating: "远程👨‍👩‍👧桌面", count: 60)
        let parts = InputEvent.textEvents(text)
        #expect(parts.count > 1)
        #expect(parts.map { if case .text(let t) = $0 { t } else { "" } }.joined() == text)
    }
}

@Suite struct Crypto {
    /// Whatever the newest packet is, none that was taken before is taken again.
    @Test func replaysAreRejectedAtTheEdgeOfTheWindow() throws {
        let key = SymmetricKey(size: .bits256)
        let tx = DatagramCipher(connectionID: 1, sendKey: key, receiveKey: key), rx = DatagramCipher(connectionID: 1, sendKey: key, receiveKey: key)
        let packets = try (0..<2300).map { _ in try tx.seal(.audio, Data()) }
        for (i, packet) in packets.enumerated() {
            _ = try rx.open(packet)
            guard i >= 1900 else { continue }
            for old in max(0, i - 2120)...max(0, i - 1900) {
                #expect(throws: (any Error).self) { try rx.open(packets[old]) }
            }
        }
    }

    @Test func datagramsRejectReplayAndTampering() throws {
        let a = SymmetricKey(size: .bits256), b = SymmetricKey(size: .bits256)
        let tx = DatagramCipher(connectionID: 9, sendKey: a, receiveKey: b), rx = DatagramCipher(connectionID: 9, sendKey: b, receiveKey: a)
        let packets = try (0..<3000).map { try tx.seal(.video, Data([UInt8($0 & 255)])) }
        #expect(try rx.open(packets[10]).payload == Data([10]))
        #expect(throws: (any Error).self) { try rx.open(packets[10]) }
        #expect(try rx.open(packets[5]).payload == Data([5]))
        #expect(try rx.open(packets[2999]).number == 3000)
        #expect(throws: (any Error).self) { try rx.open(packets[6]) }  // Older than the window.
        #expect(try rx.open(packets[2500]).payload == Data([UInt8(2500 & 255)]))
        var bad = packets[2600]; bad[bad.count - 1] ^= 1
        #expect(throws: (any Error).self) { try rx.open(bad) }
        #expect(try rx.open(packets[2600]).payload.count == 1)
    }

    @Test func pairingCodeInput() {
        #expect(PairingCode.normalize(" k7pm-2qxr ") == "K7PM2QXR")
        #expect(PairingCode.random().count == 8)
        #expect(DeviceIdentity.fingerprint(DeviceIdentity().publicKey).count == 16)
    }

    @Test func pairingLinkRoundTrip() {
        let link = PairingLink(name: "书房 Mac", addresses: ["100.101.1.2", "mac.tail.ts.net"], port: 47820, fingerprint: "ABCD", code: "K7PM2QXR")
        #expect(PairingLink(url: link.url) == link)
        #expect(PairingLink(url: URL(string: "https://example.com")!) == nil)
    }
}

actor TestAuthority: LinkAuthority {
    var trusted: Set<Data> = []
    var code = "K7PM2QXR"
    var failures = 0
    func decide(key: Data, peer: PeerDescription, from endpoint: NWEndpoint?) -> TrustDecision { trusted.contains(key) ? .trusted : .needsCode }
    func pairingCode() -> String? { failures < 5 ? code : nil }
    func codeAccepted(key: Data, peer: PeerDescription) { trusted.insert(key) }
    func codeRejected() -> Int { failures += 1; return 5 - failures }
}

@Suite struct Links {
    func serve(_ authority: TestAuthority, _ identity: DeviceIdentity) async throws -> (NWListener, NWEndpoint) {
        let listener = try NWListener(using: FramedConnection.parameters, on: .any)
        listener.newConnectionHandler = { c in
            _ = Task {
                guard let link = try? await ControlLink.accept(c, identity: identity, me: .init(name: "host", model: "Mac"), authority: authority) else { return }
                for try await (m, blob) in link.messages { link.send(m, attachment: blob) }
            }
        }
        await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { if case .ready = $0 { k.resume() } }
            listener.start(queue: .global())
        }
        return (listener, .hostPort(host: "127.0.0.1", port: listener.port!))
    }

    @Test func pairsOnceThenReconnectsAndEchoes() async throws {
        let authority = TestAuthority(), host = DeviceIdentity(), viewer = DeviceIdentity()
        let (listener, endpoint) = try await serve(authority, host)
        defer { listener.cancel() }
        let asked = Counter()
        let first = try await ControlLink.connect(to: endpoint, identity: viewer, me: .init(name: "v", model: "i")) { left in
            let n = await asked.next()
            if n == 1 { #expect(left == nil); return "AAAA AAAA" }
            #expect(left == 4)
            return "k7pm 2qxr"
        }
        #expect(first.peerKey == host.publicKey)
        first.close()

        let again = try await ControlLink.connect(to: endpoint, identity: viewer, me: .init(name: "v", model: "i"), expectedKey: host.publicKey) { _ in
            Issue.record("asked for a code after pairing"); return nil
        }
        let blob = Data(repeating: 7, count: 300_000)
        again.send(.ping(1)); again.send(.clipboard(.png), attachment: blob)
        var it = again.messages.makeAsyncIterator()
        guard case .ping(1)? = try await it.next()?.message else { Issue.record("no echo"); return }
        #expect(try await it.next()?.attachment == blob)
        again.close()
    }

    @Test func changedHostKeyIsRefused() async throws {
        let (listener, endpoint) = try await serve(TestAuthority(), DeviceIdentity())
        defer { listener.cancel() }
        await #expect(throws: HandshakeError.identityChanged) {
            _ = try await ControlLink.connect(to: endpoint, identity: DeviceIdentity(), me: .init(name: "v", model: "i"),
                                              expectedKey: DeviceIdentity().publicKey) { _ in nil }
        }
    }

    @Test func pairingStopsAfterFiveWrongCodes() async throws {
        let (listener, endpoint) = try await serve(TestAuthority(), DeviceIdentity())
        defer { listener.cancel() }
        let asked = Counter()
        await #expect(throws: (any Error).self) {
            _ = try await ControlLink.connect(to: endpoint, identity: DeviceIdentity(), me: .init(name: "v", model: "i")) { _ in
                _ = await asked.next(); return "AAAAAAAA"
            }
        }
        #expect(await asked.value == 6)
    }
}

actor Counter {
    var value = 0
    func next() -> Int { value += 1; return value }
}

@Suite struct Rates {
    @Test func backsOffOnQueueingAndClimbsBack() {
        var rc = RateController(maxKbps: 20_000)
        var now: UInt64 = 1_000_000
        var f = Feedback(); f.rtt = 30; f.receivedKbps = 12_000; f.queueDelay = 90
        for _ in 0..<20 { now += 100_000; rc.update(f, now: now) }
        #expect(rc.kbps < 7_000)
        f.queueDelay = 2
        for _ in 0..<400 { now += 100_000; rc.update(f, now: now) }
        #expect(rc.kbps == 20_000)
        #expect(rc.redundancy == 0)
        f.lossPermille = 50
        now += 100_000; rc.update(f, now: now)
        #expect(rc.redundancy > 0.1)
    }

    /// A link that drops `random` of everything, and whatever exceeds `capacity`.
    private func settle(random: Double, capacity: Double, seconds: Int = 60) -> (average: Double, lowest: Double) {
        var rc = RateController(maxKbps: 25_000), now: UInt64 = 1_000_000, window: [Double] = [], tail: [Double] = []
        for step in 0..<(seconds * 10) {
            now += 100_000
            // Like the real meter: loss over the last second, with some noise.
            window.append(1 - (1 - random) * min(1, capacity / rc.kbps) + [0.015, -0.015, 0, 0.02, -0.02][step % 5] * (random > 0 ? 1 : 0))
            if window.count > 10 { window.removeFirst() }
            var f = Feedback(); f.rtt = 30; f.queueDelay = 2
            let loss = window.reduce(0, +) / Double(window.count)
            f.lossPermille = UInt16(max(0, loss) * 1000); f.receivedKbps = UInt32(rc.kbps * (1 - loss))
            rc.update(f, now: now)
            if step > seconds * 5 { tail.append(rc.kbps) }
        }
        return (tail.reduce(0, +) / Double(tail.count), tail.min()!)
    }

    @Test func keepsQualityOnALossyLinkButRespectsAFullOne() {
        #expect(settle(random: 0.15, capacity: .infinity).average > 20_000)
        #expect(settle(random: 0.25, capacity: .infinity).average > 15_000)
        let full = settle(random: 0, capacity: 5_000)
        #expect((3_000...6_500).contains(full.average))
        let both = settle(random: 0.12, capacity: 5_000)
        #expect((2_500...7_500).contains(both.average), "\(both)")
    }

    @Test func startsLowOnARelayAndCatchesUpOnADirectPath() {
        var rc = RateController(maxKbps: 25_000, relayed: true)
        #expect(rc.kbps == 3_000 && !rc.isTight(now: 0))
        rc.pathChanged(relayed: false)
        #expect(rc.kbps == 15_000 && !rc.isTight(now: 0))
        rc.pathChanged(relayed: true)
        #expect(rc.kbps == 3_000)
        #expect(RateController(maxKbps: 2_000, relayed: true).kbps == 2_000)
    }

    /// Climbing back to where it went wrong would lose pictures every few seconds.
    @Test func remembersWhereAPathWasFull() {
        var rc = RateController(maxKbps: 25_000, relayed: true), now: UInt64 = 1_000_000, cuts = 0
        for _ in 0..<600 {
            now += 100_000
            var f = Feedback(); f.rtt = 30; f.receivedKbps = UInt32(min(4_600, rc.kbps))
            f.lossPermille = UInt16(max(0, 1 - 4_600 / rc.kbps) * 1000)
            let before = rc.kbps
            rc.update(f, now: now)
            if rc.kbps < before { cuts += 1 }
        }
        #expect(cuts <= 6 && rc.kbps > 3_500, "\(cuts) \(rc.kbps)")
    }

    /// A path that carried 4 Mbps starts to lose a sixth of everything, now and then a bit less.
    @Test func bouncingLossDoesNotEatUpTheRate() {
        var rc = RateController(maxKbps: 25_000, relayed: true), now: UInt64 = 1_000_000, lowest = Double.infinity
        for i in 0..<300 {
            now += 100_000
            var f = Feedback(); f.rtt = 30
            f.lossPermille = i < 100 ? 0 : i / 15 % 2 == 0 ? 170 : 60
            f.receivedKbps = UInt32(min(4_000, rc.kbps) * (1 - Double(f.lossPermille) / 1000))
            rc.update(f, now: now)
            lowest = min(lowest, rc.kbps)
        }
        #expect(lowest > 1_800, "\(lowest)")
    }

    /// Held back for a moment every second, on a path with room to spare.
    @Test func aHiccupIsNoQueue() {
        var rc = RateController(maxKbps: 20_000, relayed: true), now: UInt64 = 1_000_000
        for i in 0..<300 {
            now += 100_000
            var f = Feedback(); f.rtt = 30; f.receivedKbps = 2_000; f.queueDelay = i % 10 < 2 ? 90 : 3
            rc.update(f, now: now)
        }
        #expect(rc.kbps > 15_000, "\(rc.kbps)")
    }

    @Test func meterSeesLossAndDelay() {
        var m = ReceiveMeter()
        let p = PacketizedFrame(id: 1, data: Data(count: 100), flags: [], captureTime: 0, redundancy: 0, now: 0).packets[0]
        _ = m.report(now: 0)
        for i in 1...100 where i % 10 != 0 { m.received(number: UInt64(i), size: 1000); m.video(PacketizedFrame.stamp(p, micros: UInt64(i) * 1000), now: UInt64(i) * 1000 + 5000) }
        var r = m.report(now: 100_000)
        #expect((80...120).contains(r.lossPermille) && r.queueDelay == 0)
        for i in 101...200 { m.received(number: UInt64(i), size: 1000); m.video(PacketizedFrame.stamp(p, micros: UInt64(i) * 1000), now: UInt64(i) * 1000 + 45_000) }
        r = m.report(now: 200_000)
        // Eleven lost out of 200 over both windows.
        #expect(r.lossPermille == 50 && r.queueDelay == 40)
    }
}

@Suite struct TailscaleParsing {
    @Test func tellsDirectFromRelayed() throws {
        let s = try TailscaleStatus(json: Data("""
        {"BackendState":"Running","Peer":{
          "a":{"TailscaleIPs":["100.64.0.2","fd7a:115c:a1e0::2"],"Active":true,"CurAddr":"203.0.113.7:4547","Relay":"tok"},
          "b":{"TailscaleIPs":["100.64.0.3"],"Active":true,"CurAddr":"","Relay":"tok","PeerRelay":""},
          "c":{"TailscaleIPs":["100.64.0.4"],"Active":true,"CurAddr":"","Relay":"tok","PeerRelay":"198.51.100.9:40000:vni:1"},
          "d":{"TailscaleIPs":["100.64.0.5"],"Active":false,"CurAddr":"","Relay":"tok"}}}
        """.utf8))
        #expect(s.routes["100.64.0.2"] == Route(.direct) && s.routes["fd7a:115c:a1e0::2"] == Route(.direct))
        #expect(s.routes["100.64.0.3"] == Route(.relay, via: "tok"))
        #expect(s.routes["100.64.0.4"]?.kind == .relay)
        #expect(s.routes["100.64.0.5"] == nil)
    }

    @Test func readsStatusAndWhois() throws {
        let json = Data("""
        {"BackendState":"Running","Self":{"ID":"n1","HostName":"bogon","DNSName":"mbp.tail1.ts.net.","UserID":42,"TailscaleIPs":["100.64.0.1"]},
         "Peer":{"k1":{"ID":"n2","HostName":"bogon","DNSName":"mini.tail1.ts.net.","OS":"macOS","UserID":42,"TailscaleIPs":["100.64.0.2","fd7a:115c:a1e0::2"],"Online":true},
                 "k2":{"ID":"n3","HostName":"x","DNSName":"shared.other.ts.net.","OS":"linux","UserID":7,"TailscaleIPs":["100.64.0.3"],"Online":true,"ShareeNode":true}}}
        """.utf8)
        let s = try TailscaleStatus(json: json)
        #expect(s.running && s.selfUserID == 42)
        #expect(s.peers.map(\.name) == ["mini"])
        let w = try TailscaleWhois(json: Data(#"{"Node":{"User":42,"Tags":null},"UserProfile":{"ID":42,"LoginName":"a@b"}}"#.utf8))
        #expect(w.userID == 42 && !w.tagged)
    }

    @Test func recognisesTailnetAddresses() {
        #expect(SocketAddress(ipv4: IPv4Address("100.100.1.1")!, port: 1).isTailnet)
        #expect(!SocketAddress(ipv4: IPv4Address("100.1.1.1")!, port: 1).isTailnet)
        #expect(SocketAddress(ipv6: IPv6Address("::ffff:100.64.0.9")!, port: 1).isTailnet)
        #expect(SocketAddress(ipv6: IPv6Address("fd7a:115c:a1e0::9")!, port: 1).isTailnet)
        #expect(SocketAddress(ipv4: IPv4Address("127.0.0.1")!, port: 80).withPort(443) == SocketAddress(ipv4: IPv4Address("127.0.0.1")!, port: 443))
    }
}

@Test func keyMapIsConsistent() {
    #expect(KeyMap.macKeyCode(usage: KeyMap.leftCommand) == 0x37)
    #expect(KeyMap.usage(macKeyCode: 0x24) == KeyMap.returnKey)
    for c in "abcXYZ019!@{}|~?" { #expect(KeyMap.stroke(for: c).flatMap { KeyMap.macKeyCode(usage: $0.usage) } != nil) }
}

@Suite struct LocalPorts {
    @Test func numbersAreEasyToGuess() {
        #expect(LoopbackListener.candidates(for: 5173).prefix(3) == [5173, 15173, 25173])
        #expect(LoopbackListener.candidates(for: 80).first == 8080 && LoopbackListener.candidates(for: 443).first == 8443)
        // Near the end there is only the way down.
        #expect(LoopbackListener.candidates(for: 60000) == [60000, 50000, 40000, 30000, 20000, 10000])
        #expect((1...65535).allSatisfy { LoopbackListener.candidates(for: $0).allSatisfy { (1024...65535).contains($0) } })
    }

    @Test func aPortIsFreeAgainAtOnce() throws {
        let first = try #require(LoopbackListener.open(like: 38211) { Darwin.close($0) })
        let second = try #require(LoopbackListener.open(like: first.port) { Darwin.close($0) })
        #expect(second.port != first.port)
        first.close()
        let third = try #require(LoopbackListener.open(like: first.port) { Darwin.close($0) })
        #expect(third.port == first.port)
        second.close()
        third.close()
    }
}
