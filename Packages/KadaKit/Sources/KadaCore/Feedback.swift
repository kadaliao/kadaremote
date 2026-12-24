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

    private var lastCut: UInt64 = 0
    private var lastUpdate: UInt64 = 0
    private var smoothedLoss = 0.0
    /// Loss that sending less does not cure, as on bad Wi-Fi. FEC deals with it;
    /// giving up picture quality for it would gain nothing.
    private var ambientLoss = 0.0
    /// Loss and rate when a cut last helped, and the cuts made since.
    private var trial: (loss: Double, kbps: Double, cuts: Int)?

    public init(maxKbps: Int) {
        self.maxKbps = Double(maxKbps)
        // Start in the middle: a tailnet path is usually direct and fast.
        kbps = min(Double(maxKbps), max(4000, Double(maxKbps) * 0.6))
    }

    public mutating func update(_ f: Feedback, now: UInt64) {
        let dt = lastUpdate == 0 ? 0 : min(1, Double(now &- lastUpdate) / 1e6)
        lastUpdate = now
        let loss = Double(f.lossPermille) / 1000
        smoothedLoss = max(loss, smoothedLoss * pow(0.75, dt))
        redundancy = smoothedLoss < 0.002 ? 0 : min(0.35, 0.04 + smoothedLoss * 1.8)

        if loss < ambientLoss { ambientLoss += (loss - ambientLoss) * dt }

        let sinceCut = now &- lastCut
        if f.queueDelay > 60 {
            // One cut per round trip, or a single burst would be punished several times.
            guard sinceCut > max(250_000, UInt64(f.rtt) * 1500) else { return }
            trial = nil
            cut(f, now)
        } else if loss > ambientLoss + 0.1 {
            // The meter looks back a second: wait that long to see what a cut did.
            guard trial == nil || sinceCut > 1_200_000 else { return }
            var t = trial ?? (loss, kbps, 0)
            if loss < t.loss * 0.7 { t = (loss, kbps, 0) }
            if t.cuts >= 2 {
                // Two cuts changed nothing, so take them back.
                ambientLoss = min(loss, 0.3)
                kbps = min(maxKbps, t.kbps * 0.9)
                trial = nil
                lastCut = now
                return
            }
            t.cuts += 1
            trial = t
            cut(f, now)
        } else if loss < ambientLoss + 0.05, f.queueDelay < 25, sinceCut > 1_000_000 {
            trial = nil
            kbps = min(maxKbps, kbps * (1 + 0.12 * dt) + 150 * dt)
        }
    }

    private mutating func cut(_ f: Feedback, _ now: UInt64) {
        let measured = f.receivedKbps > 0 ? Double(f.receivedKbps) : kbps
        kbps = max(Self.floorKbps, min(kbps * 0.8, max(measured * 0.9, kbps * 0.5)))
        lastCut = now
    }
}
