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
    let queue = DispatchQueue(label: "kada.stream", qos: .userInteractive)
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
    /// Recent frames, numbered without gaps, and when their packets left for the first time.
    private var history: [(frame: PacketizedFrame, waiting: Int, began: UInt64, left: UInt64)] = []
    private var lastNackSend: [UInt64: UInt64] = [:]
    private var tokens: [UInt32: NSNumber] = [:]
    private var acknowledged: [NSNumber] = []
    private var hasReference = false
    private var outbox: [(frame: UInt32, packet: Data, again: Bool)] = []
    private var outboxHead = 0
    /// Packets that may leave now; grows with time.
    private var sendCredit = 0.0
    /// Packets that may be sent again now; grows with time.
    private var resendCredit = 0.0
    private var creditedAt: UInt64 = 0
    /// Recent bitrate of packets sent again.
    private var resendKbps = 0.0
    private var resentBytes = 0
    /// The last frame that decodes whatever was lost before it.
    private var lastEntry: UInt32 = 0
    /// When a frame that takes long to send was last on its way.
    private var lastSlowSend: UInt64 = 0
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

    init(id: UInt32, keys: SessionKeys, socket: UDPSocket, display: CGDirectDisplayID, settings: StreamSettings, relayed: Bool = false) {
        self.id = id
        self.socket = socket
        self.display = display
        self.settings = settings
        cipher = DatagramCipher(connectionID: id, sendKey: keys.mediaH2C, receiveKey: keys.mediaC2H)
        capture = ScreenCapture(queue: queue)
        rate = RateController(maxKbps: settings.maxKbps, relayed: relayed)
        injector.bounds = CGDisplayBounds(display)
    }

    func start() async throws {
        capture.onFrame = { [weak self] pixels, time in self?.captured(pixels, time) }
        capture.onAudio = { [weak self] sample in self?.sendAudio(sample) }
        capture.onStop = { [weak self] _ in self?.restartCapture() }
        capture.wanted = display
        try await capturing.run { [self] in try await capture.start(display: display, settings: settings) }
        begin()
    }

    /// Sends whatever reaches `captured`. Tests feed that themselves instead of capturing a screen.
    func begin() {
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

    /// Tailscale found a direct way or lost it.
    func pathChanged(relayed: Bool) { queue.async { [self] in rate.pathChanged(relayed: relayed) } }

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

    /// On `queue`.
    func captured(_ pixels: CVPixelBuffer, _ time: UInt64) {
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
            do { encoder = try VideoEncoder(size: size, fps: settings.fps, kbps: encoderKbps) } catch {
                onFailure?(error.localizedDescription)
                return
            }
            wantKeyframe = true
            tokens = [:]
            acknowledged = []
            hasReference = false
        }
        guard let encoder else { return }
        encoder.setBitrate(encoderKbps)
        let key = wantKeyframe || (wantRecovery && !(encoder.lowLatency && hasReference)), recovery = wantRecovery && !key
        if key || recovery { lastRecovery = MonoClock.micros() }
        if key { stats.keyframes += 1 } else if recovery { stats.recoveries += 1 }
        wantKeyframe = false
        wantRecovery = false
        encoding += 1
        lastEncode = MonoClock.micros()
        let acks = acknowledged
        acknowledged = []
        encoder.encode(pixels, time: lastEncode, keyframe: key, recovery: recovery, acknowledged: acks) { [weak self] result in
            guard let self else { return }
            queue.async {
                self.encoding -= 1
                guard !self.stopped else { return }
                switch result {
                case .frame(let frame): self.encoded(frame, captured: time)
                case .dropped: self.dropped(keyframe: key, recovery: recovery, acknowledged: acks)
                case .failed: self.wantKeyframe = true
                }
            }
        }
    }

    /// The bitrate had no room for this picture. A keyframe in its place would be many
    /// times larger and cost the next pictures too, so only what was asked for is asked again.
    private func dropped(keyframe: Bool, recovery: Bool, acknowledged acks: [NSNumber]) {
        if keyframe { wantKeyframe = true }
        if recovery { wantRecovery = true }
        acknowledged.insert(contentsOf: acks, at: 0)
        // A newer picture goes at once. Otherwise the timer tries this one again.
        if dirty { encodeIfReady() } else { dirty = true }
    }

    private func encoded(_ frame: EncodedFrame, captured: UInt64) {
        let now = MonoClock.micros(), id = nextFrame
        nextFrame &+= 1
        if let token = frame.ltrToken { tokens[id] = token }
        let packets = PacketizedFrame(id: id, data: frame.data, flags: frame.flags, captureTime: UInt32(truncatingIfNeeded: captured),
                                      redundancy: rate.redundancy, now: now)
        history.append((packets, packets.packets.count, 0, 0))
        while let first = history.first, history.count > 240 || now &- first.frame.created > 1_500_000 { history.removeFirst() }
        frames += 1
        if !frame.flags.isDisjoint(with: [.key, .recovery]) {
            // Whatever still waits belongs to frames that are no longer needed.
            clearOutbox()
            lastEntry = id
        }
        for p in packets.packets { outbox.append((id, p, false)) }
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
        resendKbps += (Double(resentBytes) * 8 / 20 - resendKbps) * 0.1
        resentBytes = 0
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
    /// A path without room to spare drops such bursts, so there it leaves evenly.
    private var packetsPerMilli: Double {
        let perMilli = 1 / 8 / Double(Wire.maxDatagram)
        return rate.isTight(now: MonoClock.micros()) ? rate.pathKbps * perMilli * 1.1 : max(16, rate.kbps * perMilli * 8)
    }

    private var backlogMicros: UInt64 { UInt64(max(0, Double(outbox.count - outboxHead) - sendCredit) * 1000 / packetsPerMilli) }

    /// Repairs share a tight path with the picture, so the picture makes room for them.
    private var encoderKbps: Int {
        guard rate.isTight(now: MonoClock.micros()) else { return Int(rate.kbps) }
        return Int((rate.kbps - min(resendKbps, rate.kbps / 2)) / (1 + rate.redundancy))
    }

    private func addCredit(_ now: UInt64) {
        let millis = min(1000, Double(now &- creditedAt) / 1000), pace = packetsPerMilli
        creditedAt = now
        let tight = rate.isTight(now: now)
        // Even a tight path takes a burst after a pause. That is what a new page needs.
        sendCredit = min(tight ? 100 : max(16, pace), sendCredit + millis * pace)
        // Without a limit, a viewer that asks for everything it lost on a full path keeps it full.
        let share = rate.kbps / 8 / Double(Wire.maxDatagram) * (tight ? 0.5 : 2)
        resendCredit = min(share * 250, resendCredit + millis * share)
    }

    private func clearOutbox() { outbox.removeAll(keepingCapacity: true); outboxHead = 0 }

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

    private func historyIndex(_ frame: UInt32) -> Int? {
        guard let first = history.first else { return nil }
        let i = Int(seqDiff(frame, first.frame.id))
        return history.indices.contains(i) ? i : nil
    }

    /// A viewer asks for packets it has not seen for a while. On a tight path they may not have left yet.
    private func isOnItsWay(_ i: Int, _ now: UInt64) -> Bool {
        let f = history[i]
        return f.waiting > 0 || f.left &- f.began > 20_000 && now &- f.left < rtt
    }

    private func burst() {
        let now = MonoClock.micros()
        addCredit(now)
        var left = max(16, Int(packetsPerMilli))
        while outboxHead < outbox.count, sendCredit >= 1, left > 0 {
            sendCredit -= 1
            left -= 1
            let (frame, packet, again) = outbox[outboxHead]
            // The answer to a request for recovery counts from when it has left.
            if frame == lastEntry { lastRecovery = now }
            if !again, let i = historyIndex(frame) {
                if history[i].began == 0 { history[i].began = now }
                history[i].waiting -= 1
                history[i].left = now
                if now &- history[i].began > 50_000 { lastSlowSend = now }
            }
            send(.video, PacketizedFrame.stamp(packet, micros: now))
            outboxHead += 1
        }
        if outboxHead >= outbox.count { clearOutbox() }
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
            // The answer to an earlier request may still be on its way, or a large frame it takes for lost.
            guard f.need != .none, now &- max(lastRecovery, lastSlowSend) > max(150_000, rtt * 3 / 2) else { return }
            if f.need == .keyframe { wantKeyframe = true } else { wantRecovery = true }
        case .nack:
            addCredit(now)
            for n in try Nack.decode(payload) where resendCredit >= 1 {
                // The viewer goes on from the newest entry and skips what came before.
                guard seqDiff(n.frame, lastEntry) >= 0, let i = historyIndex(n.frame), !isOnItsWay(i, now) else { continue }
                let key = UInt64(n.frame) << 16 | UInt64(n.block) << 8 | UInt64(n.index)
                if let last = lastNackSend[key], now &- last < rtt { continue }
                lastNackSend[key] = now
                // Ahead of newer frames: those are useless until this one is whole.
                let again = history[i].frame.packets(for: n).prefix(Int(resendCredit))
                resendCredit -= Double(again.count)
                resentBytes += again.reduce(0) { $0 + $1.count }
                outbox.insert(contentsOf: again.map { (n.frame, $0, true) }, at: outboxHead)
            }
            pump()
        default: break
        }
    }
}
#endif
