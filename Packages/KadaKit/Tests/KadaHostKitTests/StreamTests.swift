#if os(macOS)
import CoreVideo
import CryptoKit
import Foundation
import Network
import Testing
@testable import KadaClientKit
@testable import KadaCore
@testable import KadaHostKit

/// Carries datagrams between a host and a viewer as a small rented server does:
/// bursts pass, and whatever exceeds the rate after that is dropped. Every now and then
/// everything is held back for a moment.
private final class Relay: @unchecked Sendable {
    let front: SocketAddress, back: SocketAddress
    private let viewerSide: UDPSocket, hostSide: UDPSocket
    private let queue = DispatchQueue(label: "test.relay", qos: .userInteractive)
    private var viewer: SocketAddress?
    private var tokens: Double, filled = MonoClock.micros()
    private let opened = MonoClock.micros()
    private var last = DispatchTime.now()
    private static let bucket = 256_000.0, delay = DispatchTimeInterval.milliseconds(18)
    /// What Tailscale adds to each packet.
    private static let overhead = 100

    init(kbps: Double, toHost: @escaping @Sendable (Data, SocketAddress) -> Void) throws {
        let port = UInt16.random(in: 50_000..<60_000)
        front = SocketAddress(ipv6: .loopback, port: port)
        back = SocketAddress(ipv6: .loopback, port: port + 1)
        viewerSide = try UDPSocket(port: port)
        hostSide = try UDPSocket(port: port + 1)
        tokens = Self.bucket
        let back = back
        viewerSide.start { [weak self] data, from in
            guard let self else { return }
            queue.async { self.viewer = from }
            queue.asyncAfter(deadline: .now() + Self.delay) { toHost(data, back) }
        }
        hostSide.start { [weak self] data, _ in
            guard let self else { return }
            queue.async { [self] in
                let now = MonoClock.micros(), size = Double(data.count + Self.overhead)
                tokens = min(Self.bucket, tokens + Double(now &- filled) * kbps / 8000)
                filled = now
                guard tokens >= size, let viewer else { return }
                tokens -= size
                let phase = Int((now &- opened) / 1000 % 1300), held = max(0, 120 - phase)
                // Later, but still in order.
                last = max(last + .microseconds(1), .now() + Self.delay + .milliseconds(held))
                queue.asyncAfter(deadline: last) { [self] in viewerSide.send(data, to: viewer) }
            }
        }
    }

    func close() { viewerSide.close(); hostSide.close() }
}

/// The same pictures every time, so that runs can be compared.
private struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Brightness with coarse and fine detail, as in a photo. Grain costs a lot of bitrate.
private func photo(_ side: Int, _ rng: inout Seeded) -> [UInt8] {
    var sum = [Float](repeating: 128, count: side * side)
    for (cell, strength) in [(128, 60), (32, 25), (8, 10), (2, 12)] as [(Int, Float)] {
        let n = side / cell + 2, grid = (0..<(n * n)).map { _ in Float.random(in: -1...1, using: &rng) * strength }
        for y in 0..<side {
            let gy = y / cell, fy = Float(y % cell) / Float(cell)
            for x in 0..<side {
                let gx = x / cell, fx = Float(x % cell) / Float(cell), i = gy * n + gx
                sum[y * side + x] += (grid[i] * (1 - fx) + grid[i + 1] * fx) * (1 - fy) + (grid[i + n] * (1 - fx) + grid[i + n + 1] * fx) * fy
            }
        }
    }
    return sum.map { UInt8(max(16, min(235, $0))) }
}

/// Pages of text and photos, each at ten scroll positions.
private func pages(_ count: Int, photos: Int, _ w: Int, _ h: Int) -> [[CVPixelBuffer]] {
    var rng = Seeded(state: 5)
    let glyphs = (0..<60).map { _ -> [Bool] in
        let c = Int.random(in: 1..<8, using: &rng), r = Int.random(in: 2..<14, using: &rng), d = Int.random(in: 1..<8, using: &rng)
        return (0..<180).map { let x = $0 % 10, y = $0 / 10; return y > 2 && y < 16 && (x == c || y == r && x < 8 || x == d && y > 8) }
    }
    let side = 640, photos = (0..<photos).map { _ in photo(side, &rng) }
    return (0..<count).map { _ in
        var page = [UInt8](repeating: 235, count: w * (h + 200))
        for (line, row) in stride(from: 0, to: h + 160, by: 40).enumerated() where line % 6 != 5 {
            for col in stride(from: w / 5, to: w * 4 / 5, by: 12) where Int.random(in: 0..<6, using: &rng) > 0 {
                let glyph = glyphs[Int.random(in: 0..<60, using: &rng)]
                for i in 0..<180 where glyph[i] { page[(row + i / 10) * w + col + i % 10] = 40 }
            }
        }
        for image in photos {
            let left = Int.random(in: 0..<(w - side), using: &rng), top = Int.random(in: 0..<(h + 200 - side), using: &rng)
            for y in 0..<side { page.replaceSubrange((top + y) * w + left..<(top + y) * w + left + side, with: image[y * side..<(y + 1) * side]) }
        }
        return (0..<10).map { i in
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
            let p = made!, offset = i * 20
            CVPixelBufferLockBaseAddress(p, [])
            let stride = CVPixelBufferGetBytesPerRowOfPlane(p, 0)
            page.withUnsafeBytes { for y in 0..<h { memcpy(CVPixelBufferGetBaseAddressOfPlane(p, 0)! + y * stride, $0.baseAddress! + (y + offset) * w, w) } }
            memset(CVPixelBufferGetBaseAddressOfPlane(p, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(p, 1) * CVPixelBufferGetHeightOfPlane(p, 1))
            CVPixelBufferUnlockBaseAddress(p, [])
            return p
        }
    }
}

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: [SessionStats] = []
    func add(_ s: SessionStats) { lock.withLock { seconds.append(s) } }
    var all: [SessionStats] { lock.withLock { seconds } }
}

@Suite(.serialized) struct Streams {
    /// 2K at 60 frames through a server that passes 5 Mbps, with pictures that at times need more than that.
    /// Fewer of them must arrive then, not none.
    /// The third case is a wide relay reached over bad Wi-Fi.
    @Test(arguments: [(true, 5_000.0, 0.0), (false, 5_000, 0), (true, 60_000, 0.05)])
    func keepsMovingOnARelay(known: Bool, kbps: Double, loss: Double) async throws {
        MediaReceiver.simulatedLoss = loss
        defer { MediaReceiver.simulatedLoss = 0 }
        let seconds = 10
        let a = Curve25519.KeyAgreement.PrivateKey(), b = Curve25519.KeyAgreement.PrivateKey(), hello = Data("hello".utf8)
        let hostKeys = try SessionKeys(ephemeral: a, remote: b.publicKey.rawRepresentation, clientHello: hello, serverHello: hello)
        let viewerKeys = try SessionKeys(ephemeral: b, remote: a.publicKey.rawRepresentation, clientHello: hello, serverHello: hello)
        let settings = StreamSettings(maxDimension: 2560, fps: 60, maxKbps: 25_000, audio: false, viewOnly: true)
        let session = StreamSession(id: 7, keys: hostKeys, socket: try UDPSocket(port: 0), display: CGMainDisplayID(), settings: settings, relayed: known)
        let relay = try Relay(kbps: kbps) { session.receive($0, from: $1) }
        let receiver = try await MediaReceiver(address: relay.front, connectionID: 7, keys: viewerKeys, surface: VideoSurface(), audio: AudioPlayer())
        let log = Log()
        receiver.onStats = { log.add($0) }
        nonisolated(unsafe) let pages = pages(3, photos: 3, 2560, 1654)
        session.begin()
        receiver.start()

        let began = ContinuousClock.now
        for i in 0..<(seconds * 60) {
            // Scrolls up and down, and turns the page every two seconds.
            let step = i % 18
            nonisolated(unsafe) let page = pages[i / 120 % 3]
            session.queue.async { session.captured(page[step < 10 ? step : 18 - step], MonoClock.micros()) }
            try await Task.sleep(until: began + .microseconds(16_667 * (i + 1)), tolerance: .zero)
        }
        let host = session.currentStats()
        receiver.stop()
        await session.stop()
        relay.close()

        for s in log.all { print("\(s.fps)fps \(s.kbps)kbps latency \(s.latency)ms loss \(Double(s.lossPermille) / 10)% \(s.width)x\(s.height)") }
        print("host target \(host.targetKbps)kbps keyframes \(host.keyframes) recoveries \(host.recoveries)")
        // The first seconds may go to finding the rate.
        let settled = log.all.dropFirst(3), n = max(1, settled.count)
        #expect(settled.count >= 5 && settled.map(\.fps).reduce(0, +) / n >= 20)
        #expect(settled.map(\.lossPermille).reduce(0, +) / n < 200)
        // Pictures left out to stay within the bitrate are no reason for keyframes.
        #expect(host.keyframes <= 3)
    }
}
#endif
