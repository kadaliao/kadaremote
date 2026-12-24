import CKadaFEC
import Foundation

public struct FrameFlags: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let key = FrameFlags(rawValue: 1)
    /// Refers only to a long-term reference the viewer confirmed, so it decodes after a loss.
    public static let recovery = FrameFlags(rawValue: 2)
    /// The viewer should confirm decoding this frame; it can serve as a long-term reference.
    public static let wantsAck = FrameFlags(rawValue: 4)
}

/// Header in front of every video shard.
struct ShardHeader {
    static let size = 25
    static let sendTimeOffset = 21
    static let maxShard = Wire.maxDatagram - DatagramCipher.overhead - size
    /// Data shards per FEC block.
    static let maxBlock = 64

    var frame: UInt32
    var flags: FrameFlags
    var block: UInt8
    var blocks: UInt8
    var index: UInt8
    var dataCount: UInt8
    var parityCount: UInt8
    /// Position of the block's first shard within the frame.
    var base: UInt16
    var frameSize: UInt32
    var captureTime: UInt32

    func write(_ w: inout ByteWriter) {
        w.u32(frame); w.u8(flags.rawValue); w.u8(block); w.u8(blocks); w.u8(index)
        w.u8(dataCount); w.u8(parityCount); w.u16(base); w.u8(0)
        w.u32(frameSize); w.u32(captureTime); w.u32(0)
    }

    init(frame: UInt32, flags: FrameFlags, block: UInt8, blocks: UInt8, index: UInt8, dataCount: UInt8,
         parityCount: UInt8, base: UInt16, frameSize: UInt32, captureTime: UInt32) {
        self.frame = frame; self.flags = flags; self.block = block; self.blocks = blocks; self.index = index
        self.dataCount = dataCount; self.parityCount = parityCount; self.base = base
        self.frameSize = frameSize; self.captureTime = captureTime
    }

    init(_ r: inout ByteReader) throws {
        frame = try r.u32(); flags = FrameFlags(rawValue: try r.u8()); block = try r.u8(); blocks = try r.u8(); index = try r.u8()
        dataCount = try r.u8(); parityCount = try r.u8(); base = try r.u16(); _ = try r.u8()
        frameSize = try r.u32(); captureTime = try r.u32(); _ = try r.u32()
    }
}

/// An encoded frame cut into datagram payloads, kept for retransmission.
public struct PacketizedFrame: Sendable {
    public let id: UInt32
    public let created: UInt64
    /// Data shards of every block first, then all parity shards.
    public fileprivate(set) var packets: [Data]
    fileprivate let dataShards: Int
    fileprivate let bases: [Int]

    public init(id: UInt32, data: Data, flags: FrameFlags, captureTime: UInt32, redundancy: Double, now: UInt64) {
        self.id = id
        created = now
        let total = max(1, (data.count + ShardHeader.maxShard - 1) / ShardHeader.maxShard)
        let shard = max(1, (data.count + total - 1) / total)
        let blocks = (total + ShardHeader.maxBlock - 1) / ShardHeader.maxBlock
        var padded = data
        padded.append(Data(count: shard * total - data.count))
        dataShards = total

        var packets: [Data] = [], parityPackets: [Data] = [], bases: [Int] = [], base = 0
        for b in 0..<blocks {
            let k = total / blocks + (b < total % blocks ? 1 : 0)
            let m = redundancy > 0 ? min(48, max(1, Int((Double(k) * redundancy).rounded(.up)))) : 0
            bases.append(base)
            func packet(_ index: Int, _ payload: Data) -> Data {
                var w = ByteWriter(capacity: ShardHeader.size + shard)
                ShardHeader(frame: id, flags: flags, block: UInt8(b), blocks: UInt8(blocks), index: UInt8(index),
                            dataCount: UInt8(k), parityCount: UInt8(m), base: UInt16(base),
                            frameSize: UInt32(data.count), captureTime: captureTime).write(&w)
                w.bytes(payload)
                return w.data
            }
            for i in 0..<k { packets.append(packet(i, padded.subdata(in: (base + i) * shard..<(base + i + 1) * shard))) }
            if m > 0 {
                var parity = Data(count: m * shard)
                parity.withUnsafeMutableBytes { out in
                    padded.withUnsafeBytes { src in
                        kada_fec_encode(src.baseAddress!.assumingMemoryBound(to: UInt8.self) + base * shard, Int32(k),
                                        out.baseAddress!.assumingMemoryBound(to: UInt8.self), Int32(m), shard)
                    }
                }
                for i in 0..<m { parityPackets.append(packet(k + i, parity.subdata(in: i * shard..<(i + 1) * shard))) }
            }
            base += k
        }
        self.bases = bases
        self.packets = packets + parityPackets
    }

    /// Packets answering one NACK entry.
    public func packets(for nack: Nack) -> ArraySlice<Data> {
        if nack.block == .max { return packets[0..<dataShards] }
        guard Int(nack.block) < bases.count else { return [] }
        let i = bases[Int(nack.block)] + Int(nack.index)
        return i < dataShards ? packets[i...i] : []
    }

    /// Stamps the send time, which the viewer uses to measure queueing.
    public static func stamp(_ packet: Data, micros: UInt64) -> Data {
        var copy = packet
        let v = UInt32(truncatingIfNeeded: micros)
        for i in 0..<4 { copy[copy.startIndex + ShardHeader.sendTimeOffset + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt32(i))) }
        return copy
    }

    static func sendTime(of packet: Data) -> UInt32? {
        guard packet.count >= ShardHeader.size else { return nil }
        var r = ByteReader(packet.dropFirst(ShardHeader.sendTimeOffset))
        return try? r.u32()
    }
}

public struct Nack: Sendable, Equatable {
    public var frame: UInt32
    /// 255 asks for the whole frame.
    public var block: UInt8
    public var index: UInt8

    public static func encode(_ nacks: [Nack]) -> Data {
        var w = ByteWriter(capacity: 1 + nacks.count * 6)
        w.u8(UInt8(min(nacks.count, 190)))
        for n in nacks.prefix(190) { w.u32(n.frame); w.u8(n.block); w.u8(n.index) }
        return w.data
    }

    public static func decode(_ data: Data) throws -> [Nack] {
        var r = ByteReader(data)
        return try (0..<(try r.u8())).map { _ in Nack(frame: try r.u32(), block: try r.u8(), index: try r.u8()) }
    }
}

public struct AssembledFrame: Sendable {
    public let id: UInt32
    public let flags: FrameFlags
    public let captureTime: UInt32
    public let data: Data
}

/// What the viewer needs the host to do so decoding can go on.
public enum RecoveryNeed: UInt8, Sendable { case none = 0, reference = 1, keyframe = 2 }

/// Rebuilds frames from shards and releases them strictly in decodable order.
public struct FrameAssembler: Sendable {
    private struct Block: Sendable {
        var k = 0, m = 0, base = 0, received = 0
        var have: [UInt8] = []
        var parity = Data()
        var done = false
    }

    private struct Slot: Sendable {
        var flags: FrameFlags
        var size: Int
        var shard: Int
        var captureTime: UInt32
        var data: Data
        var blocks: [Block]
        var blocksDone = 0
        var firstSeen: UInt64
        var lastNack: UInt64 = 0
        var complete: Bool { blocksDone == blocks.count }
    }

    private var slots: [UInt32: Slot] = [:]
    private var next: UInt32?
    private var highest: UInt32?
    private var missingSince: [UInt32: UInt64] = [:]
    private var missingNack: [UInt32: UInt64] = [:]
    private var headBlockedSince: UInt64?
    private var forceKeyframe = false

    public private(set) var recovered = 0
    public private(set) var skipped = 0

    public init() {}

    /// Drops everything and waits for a keyframe, after the decoder failed.
    public mutating func reset() {
        self = FrameAssembler()
        forceKeyframe = true
    }

    public mutating func insert(_ packet: Data, now: UInt64) -> [AssembledFrame] {
        var r = ByteReader(packet)
        guard let h = try? ShardHeader(&r) else { return [] }
        let payload = r.rest()
        let k = Int(h.dataCount), m = Int(h.parityCount), blocks = Int(h.blocks), index = Int(h.index), shard = payload.count
        guard k > 0, k <= 128, m <= 64, index < k + m, Int(h.block) < blocks, shard > 0, h.frameSize <= 16 << 20 else { return [] }
        let total = (Int(h.frameSize) + shard - 1) / shard
        guard h.frameSize > 0, Int(h.base) + k <= total else { return [] }
        if let next, seqDiff(h.frame, next) < 0 { return [] }
        note(h.frame, now)

        if slots[h.frame] == nil {
            slots[h.frame] = Slot(flags: h.flags, size: Int(h.frameSize), shard: shard, captureTime: h.captureTime,
                                  data: Data(count: total * shard), blocks: .init(repeating: Block(), count: blocks), firstSeen: now)
            missingSince[h.frame] = nil
            missingNack[h.frame] = nil
        }
        // Mutated in place so the frame buffer is never copied.
        let finished = { (slot: inout Slot) -> Bool in
            guard slot.shard == shard, slot.blocks.count == blocks, slot.size == Int(h.frameSize) else { return false }
            let b = Int(h.block)
            if slot.blocks[b].have.isEmpty {
                slot.blocks[b] = Block(k: k, m: m, base: Int(h.base), have: .init(repeating: 0, count: k + m), parity: Data(count: m * shard))
            }
            guard !slot.blocks[b].done, slot.blocks[b].k == k, slot.blocks[b].m == m, slot.blocks[b].base == Int(h.base),
                  slot.blocks[b].have[index] == 0 else { return false }
            slot.blocks[b].have[index] = 1
            slot.blocks[b].received += 1
            if index < k {
                let at = (slot.blocks[b].base + index) * shard
                slot.data.replaceSubrange(at..<at + shard, with: payload)
            } else {
                let at = (index - k) * shard
                slot.blocks[b].parity.replaceSubrange(at..<at + shard, with: payload)
            }
            guard slot.blocks[b].received >= k else { return false }
            if slot.blocks[b].have[0..<k].contains(0) {
                let base = slot.blocks[b].base, have = slot.blocks[b].have
                let status = slot.data.withUnsafeMutableBytes { data in
                    slot.blocks[b].parity.withUnsafeMutableBytes { parity in
                        kada_fec_decode(data.baseAddress!.assumingMemoryBound(to: UInt8.self) + base * shard, Int32(k),
                                        parity.baseAddress!.assumingMemoryBound(to: UInt8.self), Int32(m), shard, have)
                    }
                }
                guard status == 0 else { return false }
            }
            slot.blocks[b].done = true
            slot.blocks[b].parity = Data()
            slot.blocksDone += 1
            return slot.complete
        }(&slots[h.frame]!)
        if finished, slots[h.frame]!.blocks.contains(where: { $0.received < $0.k + $0.m && $0.have.prefix($0.k).contains(0) }) { recovered += 1 }
        return finished ? release(now) : []
    }

    /// The host says `frame` is the newest one it sent; reveals a loss at the end of a burst.
    public mutating func noteTail(_ frame: UInt32, now: UInt64) {
        guard next.map({ seqDiff(frame, $0) >= 0 }) ?? true else { return }
        note(frame, now)
    }

    private mutating func note(_ frame: UInt32, _ now: UInt64) {
        guard let top = highest else {
            highest = frame
            if slots[frame] == nil { missingSince[frame] = now }
            return
        }
        guard seqDiff(frame, top) > 0 else { return }
        // After a huge jump the frames in between are not worth asking for.
        if seqDiff(frame, top) < 90 {
            var id = top &+ 1
            while seqDiff(id, frame) <= 0 { if slots[id] == nil { missingSince[id] = now }; id &+= 1 }
        }
        highest = frame
    }

    private mutating func release(_ now: UInt64) -> [AssembledFrame] {
        var out: [AssembledFrame] = []
        while true {
            if let id = next, let slot = slots[id], slot.complete {
                out.append(take(id, slot))
                continue
            }
            // Jump over a gap to the first frame that decodes without it.
            let entry = slots.filter { id, slot in
                slot.complete && (slot.flags.contains(.key) || (next != nil && slot.flags.contains(.recovery)))
            }.min { seqDiff($0.key, $1.key) < 0 }
            guard let entry else { break }
            if let next { skipped += Int(max(0, seqDiff(entry.key, next))) }
            out.append(take(entry.key, entry.value))
        }
        if !out.isEmpty { headBlockedSince = nil }
        return out
    }

    private mutating func take(_ id: UInt32, _ slot: Slot) -> AssembledFrame {
        next = id &+ 1
        if slot.flags.contains(.key) { forceKeyframe = false }
        for old in slots.keys where seqDiff(old, id) <= 0 { slots[old] = nil }
        for old in missingSince.keys where seqDiff(old, id) <= 0 { missingSince[old] = nil; missingNack[old] = nil }
        return AssembledFrame(id: id, flags: slot.flags, captureTime: slot.captureTime, data: slot.data.prefix(slot.size))
    }

    /// Call every few milliseconds. Returns shards to ask for again and whether to give up on the gap.
    public mutating func poll(now: UInt64, rtt: UInt64) -> (nacks: [Nack], need: RecoveryNeed) {
        let retry = max(8_000, rtt + rtt / 4), giveUp = max(100_000, rtt * 3)
        guard let highest else { return ([], forceKeyframe ? .keyframe : .none) }
        guard let next else {
            // Nothing decodable yet: repair a keyframe in flight, otherwise ask for one.
            return (repair(now, retry, before: highest), slots.values.contains { $0.flags.contains(.key) } ? .none : .keyframe)
        }
        guard seqDiff(highest, next) >= 0 else { headBlockedSince = nil; return ([], .none) }
        if headBlockedSince == nil { headBlockedSince = now }
        let stuck = now &- (headBlockedSince ?? now) > giveUp
        if slots.count > 180 {
            // Hopelessly behind; keep only what a recovery frame could still use.
            for id in slots.keys where seqDiff(highest, id) > 60 { slots[id] = nil }
        }
        return (repair(now, retry, before: highest), forceKeyframe ? .keyframe : stuck ? .reference : .none)
    }

    private mutating func repair(_ now: UInt64, _ retry: UInt64, before highest: UInt32) -> [Nack] {
        var out: [Nack] = []
        // Reordering within a few milliseconds is normal, so wait before asking.
        let settle: UInt64 = 4_000
        for (id, since) in missingSince where now &- since > settle && now &- (missingNack[id] ?? 0) > retry {
            missingNack[id] = now
            out.append(Nack(frame: id, block: .max, index: .max))
        }
        for id in slots.keys.sorted(by: { seqDiff($0, $1) < 0 }) where out.count < 150 {
            guard let slot = slots[id], !slot.complete, now &- slot.firstSeen > settle, now &- slot.lastNack > retry else { continue }
            // The newest frame may simply still be arriving.
            if id == highest, now &- slot.firstSeen < 25_000 { continue }
            slots[id]!.lastNack = now
            for (b, block) in slot.blocks.enumerated() where !block.done {
                if block.have.isEmpty {
                    out.append(Nack(frame: id, block: .max, index: .max))
                    break
                }
                for i in 0..<block.k where block.have[i] == 0 { out.append(Nack(frame: id, block: UInt8(b), index: UInt8(i))) }
            }
        }
        return out
    }
}
