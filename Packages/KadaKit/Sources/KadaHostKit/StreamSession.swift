#if os(macOS)
import CoreMedia
import Foundation
import KadaCore

/// Numbers for the host's own status page and for `kadactl`.
public struct StreamStats: Sendable, Equatable {
    public var width = 0
    public var height = 0
    public var fps = 0
    public var kbps = 0
    public var targetKbps = 0
    public var lossPermille = 0
    public var rtt = 0
    public var redundancy = 0.0
    public var recoveries = 0
    public var keyframes = 0
}

/// The media half of one viewer's session. All state lives on `queue`.
final class StreamSession: @unchecked Sendable {
    let id: UInt32
    private let queue = DispatchQueue(label: "kada.stream", qos: .userInteractive)
    private let inputQueue = DispatchQueue(label: "kada.input", qos: .userInteractive)
    private let cipher: DatagramCipher
    private let socket: UDPSocket
    private let capture: ScreenCapture
    private let injector = InputInjector()
    private let audio = AudioEncoder()
    private let power = Power()

    /// Capture stopped and could not be restarted.
    var onFailure: (@Sendable (String) -> Void)?

    private var settings: StreamSettings
    private(set) var display: CGDirectDisplayID
    private var viewer: SocketAddress?
    private var lastHeard = MonoClock.micros()
    private var timer: (any DispatchSourceTimer)?
    private var pacer: (any DispatchSourceTimer)?
    private var pacing = false
    private var stopped = false
    /// A repair of the capture is under way.
    private var mending = false
    /// Changes to the capture take turns.
    private let capturing = Turns()

    private var encoder: VideoEncoder?
    private var rate: RateController
    private var latest: (pixels: CVPixelBuffer, time: UInt64)?
    private var dirty = false
    private var encoding = 0
    private var lastEncode: UInt64 = 0
    private var refinements = 0
    private var nextFrame: UInt32 = 1
    private var wantKeyframe = true
    private var wantRecovery = false
    private var lastRecovery: UInt64 = 0
    private var history: [PacketizedFrame] = []
    private var lastNackSend: [UInt64: UInt64] = [:]
    private var tokens: [UInt32: NSNumber] = [:]
    private var acknowledged: [NSNumber] = []
    private var hasReference = false
    private var outbox: [Data] = []
    private var outboxHead = 0
    private var rtt: UInt64 = 50_000

    private var input = InputReceiver()
    private var cursorSeq: UInt32 = 0
    private var cursor: UnitPoint2D?
    private var audioSeq: UInt32 = 0
    private var previousAudio = Data()

    private var frames = 0
    private var sentBytes = 0
    private var statsSince = MonoClock.micros()
    private var stats = StreamStats()

    init(id: UInt32, keys: SessionKeys, socket: UDPSocket, display: CGDirectDisplayID, settings: StreamSettings) {
        self.id = id
        self.socket = socket
        self.display = display
        self.settings = settings
        cipher = DatagramCipher(connectionID: id, sendKey: keys.mediaH2C, receiveKey: keys.mediaC2H)
        capture = ScreenCapture(queue: queue)
        rate = RateController(maxKbps: settings.maxKbps)
        injector.bounds = CGDisplayBounds(display)
    }

    func start() async throws {
        capture.onFrame = { [weak self] pixels, time in self?.captured(pixels, time) }
        capture.onAudio = { [weak self] sample in self?.sendAudio(sample) }
        capture.onStop = { [weak self] _ in self?.restartCapture() }
        capture.wanted = display
        try await capturing.run { [self] in try await capture.start(display: display, settings: settings) }
        queue.async { [self] in
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.activate()
            self.timer = timer
        }
    }

    func stop() async {
        queue.sync {
            stopped = true
            timer?.cancel()
            pacer?.cancel()
            encoder = nil
            latest = nil
        }
        inputQueue.sync { injector.releaseAll() }
        await capturing.run { [self] in await capture.stop() }
    }

    func update(settings new: StreamSettings) async throws {
        let display = queue.sync { () -> CGDirectDisplayID in
            settings = new
            rate.maxKbps = Double(new.maxKbps)
            return self.display
        }
        try await capturing.run { [self] in try await capture.update(display: display, settings: new) }
    }

    /// Reads again which windows to leave out.
    func refilter() async throws { try await update(settings: queue.sync { settings }) }

    func show(display new: CGDirectDisplayID) async throws {
        let settings = queue.sync { () -> StreamSettings in
            display = new
            return self.settings
        }
        capture.wanted = new
        inputQueue.async { [injector] in injector.bounds = CGDisplayBounds(new) }
        try await capturing.run { [self] in try await capture.update(display: new, settings: settings) }
        queue.async { [self] in wantKeyframe = true }
    }

    func currentStats() -> StreamStats { queue.sync { stats } }

    /// Set before `start`. What a finger's tap or slide turned out to do.
    func watchTouch(focus: @escaping @Sendable (Bool) -> Void, grab: @escaping @Sendable () -> Void) {
        inputQueue.async { [injector] in injector.onTextFocus = focus; injector.onGrab = grab }
    }

    func inject(_ event: InputEvent) { inputQueue.async { [injector] in injector.handle(event) } }

    // MARK: Capture and encoding

    private func captured(_ pixels: CVPixelBuffer, _ time: UInt64) {
        latest = (pixels, time)
        dirty = true
        refinements = 0
        encodeIfReady()
    }

    /// Encodes the newest picture unless the encoder or the network is behind;
    /// then it stays marked and goes out as soon as they catch up.
    private func encodeIfReady() {
        guard !stopped, viewer != nil, dirty, encoding < 2, backlogMicros < 50_000, let latest else { return }
        dirty = false
        encode(latest.pixels, latest.time)
    }

    private func encode(_ pixels: CVPixelBuffer, _ time: UInt64) {
        let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
        if encoder?.size != size {
            do { encoder = try VideoEncoder(size: size, fps: settings.fps, kbps: Int(rate.kbps)) } catch {
                onFailure?(error.localizedDescription)
                return
            }
            wantKeyframe = true
            tokens = [:]
            acknowledged = []
            hasReference = false
        }
        guard let encoder else { return }
        encoder.setBitrate(Int(rate.kbps))
        let key = wantKeyframe || (wantRecovery && !(encoder.lowLatency && hasReference)), recovery = wantRecovery && !key
        if key || recovery { lastRecovery = MonoClock.micros() }
        if key { stats.keyframes += 1 } else if recovery { stats.recoveries += 1 }
        wantKeyframe = false
        wantRecovery = false
        encoding += 1
        lastEncode = MonoClock.micros()
        let acks = acknowledged
        acknowledged = []
        encoder.encode(pixels, time: lastEncode, keyframe: key, recovery: recovery, acknowledged: acks) { [weak self] frame in
            guard let self else { return }
            queue.async { self.encoded(frame, captured: time) }
        }
    }

    private func encoded(_ frame: EncodedFrame?, captured: UInt64) {
        encoding -= 1
        guard !stopped else { return }
        guard let frame else {
            wantKeyframe = true
            return
        }
        let now = MonoClock.micros(), id = nextFrame
        nextFrame &+= 1
        if let token = frame.ltrToken { tokens[id] = token }
        let packets = PacketizedFrame(id: id, data: frame.data, flags: frame.flags, captureTime: UInt32(truncatingIfNeeded: captured),
                                      redundancy: rate.redundancy, now: now)
        history.append(packets)
        while let first = history.first, history.count > 240 || now &- first.created > 1_500_000 { history.removeFirst() }
        frames += 1
        outbox.append(contentsOf: packets.packets)
        pump()
        encodeIfReady()
    }

    /// The system ended the capture: displays come and go when a lid closes, a cable
    /// is pulled, or a fitted display replaces the real one. On `queue`.
    private func restartCapture() {
        guard !stopped, !mending else { return }
        mending = true
        Task { [weak self] in
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                if await resumed() { queue.async { self.mending = false }; return }
            }
            guard let self else { return }
            queue.async { self.mending = false }
            onFailure?("屏幕采集中断，请确认屏幕录制权限还开着")
        }
    }

    /// True once capture runs again or there is no session left to resume.
    private func resumed() async -> Bool {
        await capturing.run { [self] in
            // A display change that was already under way has brought it back.
            if capture.isRunning { return true }
            let (over, target, settings) = queue.sync { () -> (Bool, CGDirectDisplayID, StreamSettings) in
                if CGDisplayIsActive(display) == 0 { display = CGMainDisplayID() }
                return (stopped, display, self.settings)
            }
            if over { return true }
            capture.wanted = target
            inputQueue.async { [injector] in injector.bounds = CGDisplayBounds(target) }
            return (try? await capture.start(display: target, settings: settings)) != nil
        }
    }

    /// The display changed its resolution by itself. On `queue`.
    private func followResolution() {
        guard !mending else { return }
        mending = true
        Task { [self] in
            await capturing.run { [self] in
                let (over, target, settings) = queue.sync { (stopped, display, self.settings) }
                if !over, capture.isRunning { try? await capture.update(display: target, settings: settings) }
            }
            queue.async { self.mending = false }
        }
    }

    private func tick() {
        guard !stopped else { return }
        let now = MonoClock.micros()
        guard viewer != nil else { return }
        // Nothing heard for a while: the phone is asleep or offline. Stop spending battery.
        if now &- lastHeard > 8_000_000 { viewer = nil; return }

        if !dirty, encoding == 0, let latest {
            let idle = now &- lastEncode
            // The picture stopped moving: spend the bitrate on sharpening it.
            if wantKeyframe || wantRecovery || (refinements < 6 && idle > 90_000) {
                refinements += 1
                encode(latest.pixels, latest.time)
            }
        } else {
            encodeIfReady()
        }
        let idle = now &- lastEncode
        if nextFrame > 1, idle < 400_000 || now / 20_000 % 25 == 0 {
            var w = ByteWriter()
            w.u32(nextFrame &- 1)
            send(.videoTail, w.data)
        }
        if now &- statsSince >= 1_000_000 {
            let seconds = Double(now &- statsSince) / 1e6
            stats.fps = Int((Double(frames) / seconds).rounded())
            stats.kbps = Int(Double(sentBytes) * 8 / 1000 / seconds)
            stats.targetKbps = Int(rate.kbps)
            stats.redundancy = rate.redundancy
            stats.width = Int(encoder?.size.width ?? 0)
            stats.height = Int(encoder?.size.height ?? 0)
            frames = 0
            sentBytes = 0
            statsSince = now
            lastNackSend = lastNackSend.filter { now &- $0.value < 1_000_000 }
            followDisplaySize()
        }
    }

    /// The user may change the resolution while being watched.
    private func followDisplaySize() {
        let expected = ScreenCapture.encodedSize(of: display, maxDimension: settings.maxDimension)
        guard capture.pixelSize != .zero, expected != capture.pixelSize, CGDisplayIsActive(display) != 0 else { return }
        inputQueue.async { [injector, display] in injector.bounds = CGDisplayBounds(display) }
        followResolution()
    }

    // MARK: Sending

    /// Video leaves in small bursts every millisecond at several times the
    /// bitrate: fast enough not to add delay, slow enough not to overflow queues.
    private var packetsPerMilli: Int { max(16, Int(rate.kbps * 8 / 8 / Double(Wire.maxDatagram))) }

    private var backlogMicros: UInt64 { UInt64((outbox.count - outboxHead) * 1000 / packetsPerMilli) }

    private func pump() {
        guard !pacing else { return }
        burst()
        guard outboxHead < outbox.count else { return }
        pacing = true
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(1), repeating: .milliseconds(1), leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            burst()
            if outboxHead >= outbox.count {
                pacer?.cancel()
                pacer = nil
                pacing = false
                encodeIfReady()
            }
        }
        pacer = timer
        timer.activate()
    }

    private func burst() {
        let end = min(outbox.count, outboxHead + packetsPerMilli), now = MonoClock.micros()
        while outboxHead < end {
            send(.video, PacketizedFrame.stamp(outbox[outboxHead], micros: now))
            outboxHead += 1
        }
        if outboxHead >= outbox.count { outbox.removeAll(keepingCapacity: true); outboxHead = 0 }
    }

    private func send(_ type: DatagramType, _ payload: Data) {
        guard let viewer, let packet = try? cipher.seal(type, payload) else { return }
        sentBytes += packet.count
        socket.send(packet, to: viewer)
    }

    private func sendAudio(_ sample: CMSampleBuffer) {
        guard !stopped, viewer != nil, settings.audio else { return }
        for packet in audio.encode(sample) where packet.count < 500 {
            audioSeq &+= 1
            // Each datagram repeats the previous packet, which hides single losses.
            var w = ByteWriter(capacity: packet.count + previousAudio.count + 8)
            w.u32(audioSeq)
            w.u16(UInt16(packet.count))
            w.bytes(packet)
            w.bytes(previousAudio)
            send(.audio, w.data)
            previousAudio = packet
        }
    }

    func cursorMoved(to p: CGPoint) {
        queue.async { [self] in
            let b = CGDisplayBounds(display)
            guard b.width > 0 else { return }
            let inside = b.insetBy(dx: -1, dy: -1).contains(p)
            cursorSeq &+= 1
            let at = UnitPoint2D(x: (p.x - b.minX) / b.width, y: (p.y - b.minY) / b.height)
            cursor = at
            var w = ByteWriter()
            w.u32(cursorSeq)
            w.u16(UInt16(at.x * 65535))
            w.u16(UInt16(at.y * 65535))
            w.u8(inside ? 1 : 0)
            send(.cursor, w.data)
        }
    }

    // MARK: Receiving

    func receive(_ datagram: Data, from address: SocketAddress) {
        guard let (type, _, payload) = try? cipher.open(datagram) else { return }
        queue.async { [self] in
            guard !stopped else { return }
            lastHeard = MonoClock.micros()
            if viewer == nil {
                // First contact, or back after a break: whatever it had is gone.
                wantKeyframe = true
                refinements = 0
            }
            // Authenticated, so a new address is the same phone on another network.
            viewer = address
            do { try handle(type, payload) } catch {}
        }
    }

    private func handle(_ type: DatagramType, _ payload: Data) throws {
        var r = ByteReader(payload)
        let now = MonoClock.micros()
        switch type {
        case .ping:
            var w = ByteWriter()
            w.u32(try r.u32())
            w.u32(UInt32(truncatingIfNeeded: now))
            send(.pong, w.data)
        case .input:
            let events = try input.receive(payload)
            var w = ByteWriter()
            w.u32(input.acknowledged)
            send(.inputAck, w.data)
            guard !settings.viewOnly, !events.isEmpty else { return }
            inputQueue.async { [injector] in for e in events { injector.handle(e) } }
        case .feedback:
            let f = try Feedback(payload)
            rtt = UInt64(f.rtt) * 1000
            stats.lossPermille = Int(f.lossPermille)
            stats.rtt = Int(f.rtt)
            rate.update(f, now: now)
            for id in f.decoded {
                guard let token = tokens.removeValue(forKey: id) else { continue }
                acknowledged.append(token)
                hasReference = true
            }
            if tokens.count > 64 { tokens = tokens.filter { seqDiff(nextFrame, $0.key) < 300 } }
            // The answer to an earlier request may still be on its way.
            guard f.need != .none, now &- lastRecovery > max(150_000, rtt * 3 / 2) else { return }
            if f.need == .keyframe { wantKeyframe = true } else { wantRecovery = true }
        case .nack:
            for n in try Nack.decode(payload) {
                guard let frame = history.first(where: { $0.id == n.frame }) else { continue }
                let key = UInt64(n.frame) << 16 | UInt64(n.block) << 8 | UInt64(n.index)
                if let last = lastNackSend[key], now &- last < rtt { continue }
                lastNackSend[key] = now
                // Ahead of newer frames: those are useless until this one is whole.
                outbox.insert(contentsOf: frame.packets(for: n), at: outboxHead)
            }
            pump()
        default: break
        }
    }
}
#endif
