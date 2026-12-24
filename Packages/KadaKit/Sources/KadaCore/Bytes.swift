import Foundation

/// Little-endian binary writer for media packets.
public struct ByteWriter {
    public private(set) var data: Data

    public init(capacity: Int = 64) { data = Data(capacity: capacity) }

    public mutating func u8(_ v: UInt8) { data.append(v) }
    public mutating func u16(_ v: UInt16) { append(v) }
    public mutating func u32(_ v: UInt32) { append(v) }
    public mutating func u64(_ v: UInt64) { append(v) }
    public mutating func i16(_ v: Int16) { append(UInt16(bitPattern: v)) }
    public mutating func bytes(_ v: Data) { data.append(v) }

    private mutating func append<T: FixedWidthInteger>(_ v: T) {
        withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
    }
}

public struct ShortPacket: Error {}

/// Little-endian reader; throws instead of trapping, since input is remote.
public struct ByteReader {
    private let data: Data
    private var offset: Int

    public init(_ data: Data) {
        self.data = data
        offset = data.startIndex
    }

    public var remaining: Int { data.endIndex - offset }

    public mutating func u8() throws -> UInt8 { try read() }
    public mutating func u16() throws -> UInt16 { try read() }
    public mutating func u32() throws -> UInt32 { try read() }
    public mutating func u64() throws -> UInt64 { try read() }
    public mutating func i16() throws -> Int16 { Int16(bitPattern: try read()) }

    public mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, remaining >= count else { throw ShortPacket() }
        defer { offset += count }
        return data.subdata(in: offset..<(offset + count))
    }

    public mutating func rest() -> Data {
        defer { offset = data.endIndex }
        return data.subdata(in: offset..<data.endIndex)
    }

    private mutating func read<T: FixedWidthInteger>() throws -> T {
        let size = MemoryLayout<T>.size
        guard remaining >= size else { throw ShortPacket() }
        defer { offset += size }
        let start = offset - data.startIndex
        return data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: start, as: T.self)) }
    }
}

public enum MonoClock {
    /// Microseconds on the clock that ScreenCaptureKit and CoreAnimation use.
    public static func micros() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000 }
}

/// Signed distance `a - b` on a wrapping 32-bit counter.
@inlinable public func seqDiff(_ a: UInt32, _ b: UInt32) -> Int32 { Int32(bitPattern: a &- b) }

extension NSLock {
    @discardableResult
    public func sync<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
