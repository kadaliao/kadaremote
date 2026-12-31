import Foundation

/// Sent by the viewer several times a second.
public struct Feedback: Sendable, Equatable {
    public var receivedKbps: UInt32 = 0
    /// Packets that never arrived, per thousand.
    public var lossPermille: UInt16 = 0
    /// How much longer packets take than the best recent ones, in milliseconds.
    public var queueDelay: UInt16 = 0
    public var rtt: UInt16 = 0
    public var need: RecoveryNeed = .none
    /// Decoded frames that may serve as long-term references.
    public var decoded: [UInt32] = []

    public init() {}

    public func encode() -> Data {
        var w = ByteWriter()
        w.u32(receivedKbps); w.u16(lossPermille); w.u16(queueDelay); w.u16(rtt); w.u8(need.rawValue)
        w.u8(UInt8(min(decoded.count, 16)))
        for id in decoded.suffix(16) { w.u32(id) }
        return w.data
    }

    public init(_ data: Data) throws {
        var r = ByteReader(data)
        receivedKbps = try r.u32(); lossPermille = try r.u16(); queueDelay = try r.u16(); rtt = try r.u16()
        need = RecoveryNeed(rawValue: try r.u8()) ?? .none
        decoded = try (0..<(try r.u8())).map { _ in try r.u32() }
    }
}

/// Turns arriving video packets into loss, rate and delay figures.
public struct ReceiveMeter: Sendable {
    private var bytes = 0
    private var packets = 0
    private var firstNumber: UInt64?
    private var highestNumber: UInt64 = 0
    private var delays: [Int32] = []
    /// Expected and received counts of the last reports. One report alone may
    /// cover a handful of packets, where a single loss looks like a disaster.
    private var recent: [(expected: Int, received: Int)] = []
    private var windowStart: UInt64 = 0
    /// Lowest delay per second for the last ten seconds.
    private var floors: [Int32] = []
    private var floorSecond: UInt64 = 0

    public init() {}

    public mutating func received(number: UInt64, size: Int) {
        bytes += size
        packets += 1
        if firstNumber == nil { firstNumber = number }
        highestNumber = max(highestNumber, number)
    }

    public mutating func video(_ packet: Data, now: UInt64) {
        guard let sent = PacketizedFrame.sendTime(of: packet) else { return }
        delays.append(Int32(bitPattern: UInt32(truncatingIfNeeded: now) &- sent))
    }

    public mutating func report(now: UInt64) -> (kbps: UInt32, lossPermille: UInt16, queueDelay: UInt16) {
        let elapsed = max(1, now &- windowStart)
        defer { bytes = 0; packets = 0; firstNumber = highestNumber + 1; delays.removeAll(keepingCapacity: true); windowStart = now }
        let kbps = UInt32(clamping: UInt64(bytes) * 8000 / elapsed)
        if let firstNumber, highestNumber >= firstNumber {
            recent.append((Int(highestNumber - firstNumber + 1), packets))
            if recent.count > 10 { recent.removeFirst() }
        }
        let expected = recent.reduce(0) { $0 + $1.expected }, got = recent.reduce(0) { $0 + $1.received }
        let loss = expected >= 20 ? UInt16(clamping: max(0, expected - got) * 1000 / expected) : 0
        guard !delays.isEmpty else { return (kbps, loss, 0) }
        delays.sort()
        let low = delays[0], typical = delays[delays.count / 2]
        if floors.isEmpty || now &- floorSecond > 1_000_000 {
            floors.append(low)
            if floors.count > 10 { floors.removeFirst() }
            floorSecond = now
        } else {
            floors[floors.count - 1] = min(floors[floors.count - 1], low)
        }
        let base = floors.min() ?? low
        return (kbps, loss, UInt16(clamping: Int(typical &- base) / 1000))
    }
}

/// Picks the encoder bitrate: back off on queueing or loss, creep up otherwise.
public struct RateController: Sendable {
    public private(set) var kbps: Double
    /// Share of extra FEC packets.
    public private(set) var redundancy = 0.0
    public var maxKbps: Double { didSet { kbps = min(kbps, maxKbps) } }
    static let floorKbps = 600.0
    /// Everything passes through a server, which often has only a few Mbps to give.
    private var relayed: Bool

    private var lastCut: UInt64 = 0
    private var lastUpdate: UInt64 = 0
    private var smoothedLoss = 0.0
    /// Loss that sending less does not cure, as on bad Wi-Fi. FEC deals with it;
    /// giving up picture quality for it would gain nothing.
    private var ambientLoss = 0.0
    /// Loss and rate when a cut last helped, and the cuts made since.
    private var trial: (loss: Double, kbps: Double, cuts: Int)?
    /// What the path carried shortly before it was last found full.
    private var ceiling: Double?
    /// Kilobits received over the last second, and the best full seconds of late.
    private var arrivals: [(time: UInt64, kbits: Double)] = []
    private var carried: [(time: UInt64, kbps: Double)] = []
    /// What the path has carried without losing any of it. Fades, since paths change.
    private var proven = 0.0
    /// Since when packets have been arriving late without a break.
    private var queueingSince: UInt64?
    /// Since when too much has been missing. Packets that overtake others look like loss for one report.
    private var losingSince: UInt64?

    public init(maxKbps: Int, relayed: Bool = false) {
        self.maxKbps = Double(maxKbps)
        self.relayed = relayed
        kbps = Self.start(Double(maxKbps), relayed)
    }

    private static func start(_ maxKbps: Double, _ relayed: Bool) -> Double {
        // In the middle otherwise: a direct tailnet path is usually fast.
        min(maxKbps, relayed ? 3000 : max(4000, maxKbps * 0.6))
    }

    /// What was learnt about the old path says little about the new one.
    public mutating func pathChanged(relayed new: Bool) {
        guard new != relayed else { return }
        relayed = new
        let start = Self.start(maxKbps, new)
        kbps = new ? min(kbps, start) : max(kbps, start)
        lastCut = 0
        trial = nil
        ceiling = nil
        carried = []
        proven = 0
        ambientLoss = 0
    }

    /// The path was found full a moment ago: what is sent on top of the bitrate gets lost.
    /// Being relayed alone does not count. Some servers have plenty, and small ones take bursts too.
    public func isTight(now: UInt64) -> Bool { lastCut != 0 && now &- lastCut < 10_000_000 }

    /// What the path is thought to carry. The picture may need less, so the bitrate can be far below.
    public var pathKbps: Double { max(kbps, ceiling ?? 0) }

    /// A single report says little: it covers a tenth of a second, which may have been a quiet one.
    private mutating func measure(_ f: Feedback, _ dt: Double, _ now: UInt64) {
        arrivals.append((now, Double(f.receivedKbps) * dt))
        arrivals.removeAll { now &- $0.time > 1_000_000 }
        carried.append((now, arrivals.reduce(0) { $0 + $1.kbits }))
        carried.removeAll { now &- $0.time > 3_000_000 }
        proven *= pow(0.99, dt)
        if f.lossPermille < 30, let latest = carried.last { proven = max(proven, latest.kbps) }
    }

    public mutating func update(_ f: Feedback, now: UInt64) {
        let dt = lastUpdate == 0 ? 0 : min(1, Double(now &- lastUpdate) / 1e6)
        lastUpdate = now
        measure(f, dt, now)
        let loss = Double(f.lossPermille) / 1000
        smoothedLoss = max(loss, smoothedLoss * pow(0.75, dt))
        redundancy = smoothedLoss < 0.002 ? 0 : min(0.35, 0.04 + smoothedLoss * 1.8)

        if loss < ambientLoss { ambientLoss += (loss - ambientLoss) * dt }

        let sinceCut = now &- lastCut
        // Every path holds packets back for a moment now and then. A queue stays.
        queueingSince = f.queueDelay > 60 ? queueingSince ?? now : nil
        losingSince = loss > ambientLoss + 0.1 ? losingSince ?? now : nil
        if let since = queueingSince {
            guard now &- since >= 250_000 else { return }
            // One cut per round trip, or a single burst would be punished several times.
            guard sinceCut > max(250_000, UInt64(f.rtt) * 1500) else { return }
            trial = nil
            // Away from a relay, queueing is mostly a passing hiccup of the Wi-Fi.
            cut(f, now, full: relayed)
        } else if let since = losingSince {
            guard now &- since >= 80_000 else { return }
            // The meter looks back a second: wait that long to see what a cut did.
            guard trial == nil || sinceCut > 1_200_000 else { return }
            var t = trial ?? (loss, kbps, 0)
            if loss < t.loss * 0.7 { t = (loss, kbps, 0) }
            if t.cuts >= 2 {
                // Two cuts changed nothing, so take them back.
                ambientLoss = min(loss, 0.3)
                kbps = min(maxKbps, t.kbps * 0.9)
                trial = nil
                ceiling = nil
                lastCut = now
                return
            }
            t.cuts += 1
            trial = t
            cut(f, now, full: true)
        } else if loss < ambientLoss + 0.08, f.queueDelay < 25, sinceCut > 1_000_000 {
            trial = nil
            // Slowly for a while near the point where it went wrong, or every other second would bring another loss.
            if sinceCut > 8_000_000 { ceiling = nil }
            let near = ceiling.map { kbps > $0 * 0.85 } ?? false
            kbps = min(maxKbps, near ? kbps * (1 + 0.015 * dt) : kbps * (1 + 0.12 * dt) + 150 * dt)
        }
    }

    private mutating func cut(_ f: Feedback, _ now: UInt64, full: Bool) {
        let loss = min(0.95, Double(f.lossPermille) / 1000)
        let latest = carried.last?.kbps ?? 0, best = carried.map(\.kbps).max() ?? 0, sent = latest / (1 - loss)
        // Sending at full rate, what arrives now is what the path carries. A picture that needs
        // little says nothing about that, so then the best of the last seconds counts.
        let seen = sent > kbps * 0.8 ? latest : best, measured = seen > 0 ? seen : kbps
        ceiling = full ? max(min(kbps, measured), proven * 0.8) : nil
        // With much of it lost, one step has to be enough. It starts from what was sent, not from what was allowed.
        let base = loss > 0.3 ? min(kbps, max(sent, measured)) : kbps
        var next = max(Self.floorKbps, min(base * 0.8, max(measured * 0.9, base * 0.5)))
        if loss > ambientLoss + 0.1, loss <= 0.3 {
            // Some loss far below what the path has carried is not for lack of room. Sending ever less would not end it.
            next = max(next, min(kbps, proven * 0.6))
        }
        kbps = next
        lastCut = now
    }
}
