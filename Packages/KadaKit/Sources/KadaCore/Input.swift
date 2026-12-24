import Foundation

public enum MouseButton: UInt8, Sendable { case left = 0, right = 1, middle = 2 }

public enum ScrollPhase: UInt8, Sendable {
    case none = 0, began, changed, ended, momentumBegan, momentumChanged, momentumEnded
}

/// Position on the shared display, 0…1 on both axes.
public struct UnitPoint2D: Sendable, Equatable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) { self.x = min(max(x, 0), 1); self.y = min(max(y, 0), 1) }
}

public enum InputEvent: Sendable, Equatable {
    case move(UnitPoint2D)
    case button(MouseButton, down: Bool, clicks: UInt8, at: UnitPoint2D)
    /// Points, positive y scrolls content down (finger moves down).
    case scroll(dx: Double, dy: Double, phase: ScrollPhase)
    /// USB HID keyboard usage.
    case key(usage: UInt16, down: Bool)
    case text(String)
    /// For games that read mouse deltas.
    case moveRelative(dx: Int16, dy: Int16)
    case releaseAll
    /// A finger tapped here. The host picks the control that was meant within `reach` points.
    case tap(UnitPoint2D, clicks: UInt8, reach: UInt8)
    /// A finger starts to slide here; `scroll` events follow. The host scrolls, or drags
    /// when the finger is on something that is made to be moved.
    case slide(UnitPoint2D)

    static let maxTextBytes = 240

    func encode(into w: inout ByteWriter) {
        func point(_ p: UnitPoint2D) {
            w.u16(UInt16((p.x * 65535).rounded()))
            w.u16(UInt16((p.y * 65535).rounded()))
        }
        switch self {
        case .move(let p):
            w.u8(1); point(p)
        case .button(let button, let down, let clicks, let p):
            w.u8(2); w.u8(button.rawValue); w.u8(down ? 1 : 0); w.u8(clicks); point(p)
        case .scroll(let dx, let dy, let phase):
            // Tenths of a point.
            w.u8(3); w.i16(Int16(clamping: Int((dx * 10).rounded()))); w.i16(Int16(clamping: Int((dy * 10).rounded()))); w.u8(phase.rawValue)
        case .key(let usage, let down):
            w.u8(4); w.u16(usage); w.u8(down ? 1 : 0)
        case .text(let text):
            let utf8 = Data(text.utf8.prefix(Self.maxTextBytes))
            w.u8(5); w.u8(UInt8(utf8.count)); w.bytes(utf8)
        case .moveRelative(let dx, let dy):
            w.u8(6); w.i16(dx); w.i16(dy)
        case .releaseAll:
            w.u8(7)
        case .tap(let p, let clicks, let reach):
            w.u8(8); point(p); w.u8(clicks); w.u8(reach)
        case .slide(let p):
            w.u8(9); point(p)
        }
    }

    static func decode(_ r: inout ByteReader) throws -> InputEvent {
        func point(_ r: inout ByteReader) throws -> UnitPoint2D {
            UnitPoint2D(x: Double(try r.u16()) / 65535, y: Double(try r.u16()) / 65535)
        }
        switch try r.u8() {
        case 1: return .move(try point(&r))
        case 2:
            guard let button = MouseButton(rawValue: try r.u8()) else { throw ShortPacket() }
            let down = try r.u8() == 1, clicks = try r.u8()
            return .button(button, down: down, clicks: clicks, at: try point(&r))
        case 3:
            let dx = Double(try r.i16()) / 10, dy = Double(try r.i16()) / 10
            return .scroll(dx: dx, dy: dy, phase: ScrollPhase(rawValue: try r.u8()) ?? .none)
        case 4: return .key(usage: try r.u16(), down: try r.u8() == 1)
        case 5: return .text(String(decoding: try r.bytes(Int(try r.u8())), as: UTF8.self))
        case 6: return .moveRelative(dx: try r.i16(), dy: try r.i16())
        case 7: return .releaseAll
        case 8:
            let p = try point(&r)
            return .tap(p, clicks: try r.u8(), reach: try r.u8())
        case 9: return .slide(try point(&r))
        default: throw ShortPacket()
        }
    }

    /// Splits long text at character boundaries so each piece fits one event.
    public static func textEvents(_ text: String) -> [InputEvent] {
        var out: [InputEvent] = [], piece = ""
        for c in text {
            if piece.utf8.count + c.utf8.count > maxTextBytes { out.append(.text(piece)); piece = "" }
            piece.append(c)
        }
        if !piece.isEmpty { out.append(.text(piece)) }
        return out
    }
}

/// Makes input reliable and ordered over datagrams: each packet repeats every
/// event the host has not acknowledged, so the next packet repairs a lost one.
public struct InputSender: Sendable {
    private var pending: [(seq: UInt32, event: InputEvent)] = []
    private var nextSeq: UInt32 = 1
    private var sentUpTo: UInt32 = 0
    private var lastSend: UInt64 = 0

    public init() {}

    public var isIdle: Bool { pending.isEmpty }
    public var hasUnsent: Bool { pending.last.map { seqDiff($0.seq, sentUpTo) > 0 } ?? false }

    public mutating func push(_ event: InputEvent) {
        // A move that has not left yet is replaced by a newer one.
        if case .move = event, let last = pending.last, case .move = last.event, seqDiff(last.seq, sentUpTo) > 0 {
            pending[pending.count - 1].event = event
            return
        }
        pending.append((nextSeq, event))
        nextSeq &+= 1
    }

    public mutating func acknowledge(_ seq: UInt32) {
        while let first = pending.first, seqDiff(seq, first.seq) >= 0 { pending.removeFirst() }
    }

    /// Payload to send now, or nil when nothing is new and the last send may still be answered.
    public mutating func packet(now: UInt64, retransmitAfter: UInt64) -> Data? {
        guard let first = pending.first, hasUnsent || now &- lastSend >= retransmitAfter else { return nil }
        var body = ByteWriter(capacity: 256)
        var count: UInt8 = 0
        for (seq, event) in pending {
            guard count < 255, body.data.count < Wire.maxDatagram - 300 else { break }
            event.encode(into: &body)
            count += 1
            if seqDiff(seq, sentUpTo) > 0 { sentUpTo = seq }
        }
        lastSend = now
        var w = ByteWriter(capacity: body.data.count + 5)
        w.u32(first.seq)
        w.u8(count)
        w.bytes(body.data)
        return w.data
    }
}

public struct InputReceiver: Sendable {
    private var expected: UInt32 = 1
    public init() {}

    /// Last event delivered in order.
    public var acknowledged: UInt32 { expected &- 1 }

    /// New events, in order, each exactly once.
    public mutating func receive(_ payload: Data) throws -> [InputEvent] {
        var r = ByteReader(payload)
        var seq = try r.u32()
        let count = try r.u8()
        guard seqDiff(seq, expected) <= 0 else { return [] }
        var out: [InputEvent] = []
        for _ in 0..<count {
            let event = try InputEvent.decode(&r)
            if seq == expected { out.append(event); expected &+= 1 }
            seq &+= 1
        }
        return out
    }
}
