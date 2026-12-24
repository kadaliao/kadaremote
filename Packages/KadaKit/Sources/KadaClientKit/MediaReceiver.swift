import CoreVideo
import Foundation
import KadaCore

public struct SessionStats: Sendable, Equatable {
    public var rtt = 0
    /// From capture on the host to decoded here, in milliseconds.
    public var latency = 0
    public var fps = 0
    public var kbps = 0
    public var lossPermille = 0
    public var width = 0
    public var height = 0
    public init() {}
}

/// The media half of a session on the viewer: video, audio, cursor and input over UDP.
/// All state lives on `queue`.
public final class MediaReceiver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "kada.media", qos: .userInteractive)
    private let socket: UDPSocket
    private let cipher: DatagramCipher
    private let surface: VideoSurface
    private let audio: AudioPlayer
    private let decoder = VideoDecoder()

    var onStats: (@Sendable (SessionStats) -> Void)?
    var onCursor: (@Sendable (UnitPoint2D, Bool) -> Void)?
    var onFirstFrame: (@Sendable (CGSize) -> Void)?
    /// Nothing arrived for a while (true) or data flows again (false).
    var onStall: (@Sendable (Bool) -> Void)?

    private var timer: (any DispatchSourceTimer)?
    private var stopped = false
    private var assembler = FrameAssembler()
    private var meter = ReceiveMeter()
    private var input = InputSender()
    private var lastInputSend: UInt64 = 0
    private var rtt: UInt64 = 50_000
    private var clockOffset: Int32?
    private var bestRTT: UInt64 = 1 << 40
    private var lastPing: UInt64 = 0
    private var lastFeedback: UInt64 = 0
    private var need = RecoveryNeed.none
    private var decoded: [UInt32] = []
    private var cursorSeq: UInt32 = 0
    private var lastHeard = MonoClock.micros()
    private var stalled = false
    private var size = CGSize.zero

    private var frames = 0
    private var latencies: [Int] = []
    private var statsSince = MonoClock.micros()
    private var stats = SessionStats()
    private var kbpsSum = 0
    private var kbpsCount = 0

    /// Share of arriving datagrams to throw away, for testing bad networks.
    nonisolated(unsafe) public static var simulatedLoss = 0.0

    init(address: SocketAddress, connectionID: UInt32, keys: SessionKeys, surface: VideoSurface, audio: AudioPlayer) throws {
        socket = try UDPSocket(connectedTo: address)
        cipher = DatagramCipher(connectionID: connectionID, sendKey: keys.mediaC2H, receiveKey: keys.mediaH2C)
        self.surface = surface
        self.audio = audio
    }

    func start() {
        socket.start { [weak self] data, _ in
            guard let self else { return }
            queue.async { self.receive(data) }
        }
        queue.async { [self] in
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.activate()
            self.timer = timer
        }
    }

    func stop() {
        queue.async { [self] in
            guard !stopped else { return }
            // Keys and buttons must not stay down on the host.
            input.push(.releaseAll)
            flushInput(MonoClock.micros(), force: true)
            stopped = true
            timer?.cancel()
            timer = nil
            decoder.invalidate()
            socket.close()
        }
    }

    func send(_ events: [InputEvent]) {
        queue.async { [self] in
            guard !stopped else { return }
            for e in events { input.push(e) }
            flushInput(MonoClock.micros(), force: false)
        }
    }

    /// The system may have torn down the decoder while the app was in the background.
    func recoverDecoder() {
        queue.async { [self] in
            decoder.invalidate()
            assembler.reset()
        }
    }

    private func flushInput(_ now: UInt64, force: Bool) {
        // At most 250 packets a second; events in between collapse into the next one.
        guard force || now &- lastInputSend >= 4_000, let packet = input.packet(now: now, retransmitAfter: max(20_000, rtt * 5 / 4)) else { return }
        lastInputSend = now
        transmit(.input, packet)
    }

    private func transmit(_ type: DatagramType, _ payload: Data) {
        if let packet = try? cipher.seal(type, payload) { socket.send(packet) }
    }

    private func tick() {
        guard !stopped else { return }
        let now = MonoClock.micros()
        flushInput(now, force: false)

        let (nacks, need) = assembler.poll(now: now, rtt: rtt)
        self.need = need
        if !nacks.isEmpty { transmit(.nack, Nack.encode(nacks)) }

        // Until the first answer, pings also open the path.
        if now &- lastPing > (clockOffset == nil ? 50_000 : 500_000) {
            lastPing = now
            var w = ByteWriter()
            w.u32(UInt32(truncatingIfNeeded: now))
            transmit(.ping, w.data)
        }
        if now &- lastFeedback > (need == .none ? 100_000 : 30_000) { sendFeedback(now) }
        if now &- statsSince > 1_000_000 { publishStats(now) }

        let quiet = now &- lastHeard > 2_500_000
        if quiet != stalled { stalled = quiet; onStall?(quiet) }
    }

    private func sendFeedback(_ now: UInt64) {
        lastFeedback = now
        let report = meter.report(now: now)
        var f = Feedback()
        f.receivedKbps = report.kbps
        f.lossPermille = report.lossPermille
        f.queueDelay = report.queueDelay
        f.rtt = UInt16(clamping: rtt / 1000)
        f.need = need
        f.decoded = decoded
        transmit(.feedback, f.encode())
        stats.lossPermille = max(stats.lossPermille, Int(report.lossPermille))
        kbpsSum += Int(report.kbps)
        kbpsCount += 1
    }

    private func publishStats(_ now: UInt64) {
        let seconds = Double(now &- statsSince) / 1e6
        stats.fps = Int((Double(frames) / seconds).rounded())
        stats.kbps = kbpsCount > 0 ? kbpsSum / kbpsCount : 0
        stats.rtt = Int((rtt + 500) / 1000)
        latencies.sort()
        if !latencies.isEmpty { stats.latency = latencies[latencies.count / 2] }
        stats.width = Int(size.width)
        stats.height = Int(size.height)
        onStats?(stats)
        stats.lossPermille = 0
        frames = 0
        latencies = []
        kbpsSum = 0
        kbpsCount = 0
        statsSince = now
    }

    private func receive(_ datagram: Data) {
        guard !stopped else { return }
        if Self.simulatedLoss > 0, Double.random(in: 0..<1) < Self.simulatedLoss { return }
        guard let (type, number, payload) = try? cipher.open(datagram) else { return }
        let now = MonoClock.micros()
        lastHeard = now
        meter.received(number: number, size: datagram.count)
        var r = ByteReader(payload)
        switch type {
        case .video:
            meter.video(payload, now: now)
            for frame in assembler.insert(payload, now: now) { decode(frame) }
        case .videoTail:
            if let id = try? r.u32() { assembler.noteTail(id, now: now) }
        case .audio:
            audio.receive(payload)
        case .cursor:
            guard let seq = try? r.u32(), seqDiff(seq, cursorSeq) > 0, let x = try? r.u16(), let y = try? r.u16(), let visible = try? r.u8() else { return }
            cursorSeq = seq
            onCursor?(UnitPoint2D(x: Double(x) / 65535, y: Double(y) / 65535), visible == 1)
        case .inputAck:
            if let seq = try? r.u32() { input.acknowledge(seq) }
        case .pong:
            guard let sent = try? r.u32(), let host = try? r.u32() else { return }
            let local = UInt32(truncatingIfNeeded: now)
            let sample = UInt64(local &- sent)
            guard sample < 10_000_000 else { return }
            rtt = clockOffset == nil ? sample : (rtt * 7 + sample) / 8
            // The quickest round trip gives the most accurate clock offset. Let it age, since clocks drift.
            if sample <= bestRTT + bestRTT / 50 {
                bestRTT = sample
                clockOffset = Int32(bitPattern: host &- (sent &+ UInt32(sample / 2)))
            } else {
                bestRTT += bestRTT / 100 + 1
            }
        default: break
        }
    }

    private func decode(_ frame: AssembledFrame) {
        let ok = decoder.decode(frame) { [weak self] result in
            guard let self else { return }
            guard case .success(let image) = result else {
                queue.async { self.assembler.reset() }
                return
            }
            guard let pixels = image else { return }  // Decoded but dropped for being late.
            surface.show(pixels)
            let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
            queue.async { self.shown(frame, size) }
        }
        if !ok {
            decoder.invalidate()
            assembler.reset()
        }
    }

    private func shown(_ frame: AssembledFrame, _ size: CGSize) {
        frames += 1
        if frame.flags.contains(.wantsAck) {
            decoded.append(frame.id)
            if decoded.count > 6 { decoded.removeFirst() }
        }
        if let clockOffset {
            let hostNow = UInt32(truncatingIfNeeded: MonoClock.micros()) &+ UInt32(bitPattern: clockOffset)
            latencies.append(Int(Int32(bitPattern: hostNow &- frame.captureTime)) / 1000)
        }
        if size != self.size {
            self.size = size
            onFirstFrame?(size)
        }
    }
}
