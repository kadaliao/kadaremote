import Darwin
import Foundation

/// Carries TCP connections over one control link. The viewer takes them from programs on its
/// side, the computer makes the matching ones to its own ports. Each may only have so much on
/// its way, so one that nobody reads from does not hold up the others.
public final class Tunnels: @unchecked Sendable {
    static let window = 512 << 10
    static let chunk = 32 << 10
    static let most = 500

    private let link: ControlLink
    private let dial: (@Sendable (Int) -> Int32?)?
    /// Everything about the tunnels happens here.
    private let queue = DispatchQueue(label: "kada.tunnels", qos: .userInitiated)
    private var tunnels: [Int: Tunnel] = [:]
    private var last = 0
    private var isOpen = true
    private let lock = NSLock()
    private var heard = MonoClock.micros()

    /// The computer's side passes `dial`, which connects to one of its ports or refuses.
    public init(link: ControlLink, dial: (@Sendable (Int) -> Int32?)? = nil) {
        self.link = link
        self.dial = dial
        Loopback.roomForSockets
    }

    /// Reads the link until it ends, which ends all tunnels. Messages about other things go to `other`.
    public func run(other: @escaping @Sendable (ControlMessage) async -> Void) async throws {
        defer { setOpen(false) }
        for try await (message, attachment) in link.messages {
            lock.sync { heard = MonoClock.micros() }
            switch message {
            case .tunnelOpen(let id, let port): queue.async { self.connect(id, to: port) }
            case .tunnelData(let id): queue.async { self.tunnels[id]?.arrived(attachment) }
            case .tunnelTaken(let id, let count): queue.async { self.tunnels[id]?.taken(count) }
            case .tunnelEnd(let id): queue.async { self.tunnels[id]?.ended() }
            case .tunnelClosed(let id): queue.async { self.tunnels[id]?.breakOff(telling: false) }
            case .ping(let n): link.send(.pong(n))
            default: await other(message)
            }
        }
    }

    /// Microseconds since anything came from the other side.
    public var silence: UInt64 { lock.sync { MonoClock.micros() - heard } }

    /// While not open, tunnels are broken off and new ones refused.
    public func setOpen(_ open: Bool) {
        queue.async {
            self.isOpen = open
            if !open { for t in self.tunnels.values { t.breakOff(telling: true) } }
        }
    }

    /// Viewer: a program has connected to a mapped port.
    public func carry(_ socket: Int32, to port: Int) {
        queue.async {
            guard self.isOpen, self.tunnels.count < Self.most else { return Loopback.abort(socket) }
            self.last += 1
            self.link.send(.tunnelOpen(id: self.last, port: port))
            // Not waiting for an answer saves a round trip.
            self.add(self.last).start(socket)
        }
    }

    /// Computer: what arrives while this is connecting waits in the tunnel.
    private func connect(_ id: Int, to port: Int) {
        guard let dial, isOpen, tunnels[id] == nil, tunnels.count < Self.most else { return link.send(.tunnelClosed(id: id)) }
        let tunnel = add(id)
        DispatchQueue.global(qos: .userInitiated).async { [queue] in
            let socket = dial(port)
            queue.async {
                if let socket { tunnel.start(socket) } else { tunnel.breakOff(telling: true) }
            }
        }
    }

    private func add(_ id: Int) -> Tunnel {
        let tunnel = Tunnel(id: id, link: link, queue: queue) { [weak self] in self?.tunnels[id] = nil }
        tunnels[id] = tunnel
        return tunnel
    }
}

/// One connection, used only on the queue of its `Tunnels`.
private final class Tunnel: @unchecked Sendable {
    private let id: Int
    private let link: ControlLink
    private let queue: DispatchQueue
    private let onOver: () -> Void
    private var socket: Int32?
    private var reading: Watch?
    private var writing: Watch?
    /// How much more the other side takes at the moment.
    private var credit = Tunnels.window
    /// What the program here has not taken yet, from `head` on.
    private var waiting = Data()
    private var head = 0
    /// Passed on here without the other side knowing.
    private var unreported = 0
    private var saidEnd = false
    private var heardEnd = false
    private var isOver = false

    init(id: Int, link: ControlLink, queue: DispatchQueue, onOver: @escaping () -> Void) {
        self.id = id
        self.link = link
        self.queue = queue
        self.onOver = onOver
    }

    func start(_ socket: Int32) {
        guard !isOver else { return Loopback.abort(socket) }
        self.socket = socket
        let done = DispatchGroup()
        reading = Watch(DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue), done) { [weak self] in self?.read() }
        writing = Watch(DispatchSource.makeWriteSource(fileDescriptor: socket, queue: queue), done) { [weak self] in self?.write() }
        // The number may be used again only when nothing watches it any more.
        done.notify(queue: queue) { close(socket) }
        reading?.isOn = true
        write()
    }

    // MARK: From the program here to the other side

    private func read() {
        guard let socket, !saidEnd, credit > 0 else { return }
        var data = Data(count: min(Tunnels.chunk, credit))
        let count = data.withUnsafeMutableBytes { Darwin.read(socket, $0.baseAddress, $0.count) }
        if count > 0 {
            credit -= count
            link.send(.tunnelData(id: id), attachment: data.prefix(count))
            if credit == 0 { reading?.isOn = false }
        } else if count == 0 {
            saidEnd = true
            reading?.isOn = false
            link.send(.tunnelEnd(id: id))
            finish()
        } else if errno != EAGAIN, errno != EINTR {
            breakOff(telling: true)
        }
    }

    func taken(_ count: Int) {
        // Comes from outside: whatever it says, there is never more than one window.
        credit = min(credit + min(max(count, 0), Tunnels.window), Tunnels.window)
        if credit > 0, !saidEnd { reading?.isOn = true }
    }

    // MARK: From the other side to the program here

    func arrived(_ data: Data) {
        guard !heardEnd, waiting.count - head + data.count <= Tunnels.window else { return breakOff(telling: true) }
        waiting.append(data)
        write()
    }

    func ended() {
        heardEnd = true
        write()
    }

    private func write() {
        guard let socket, !isOver else { return }
        var blocked = false
        while head < waiting.count, !blocked {
            let count = waiting.withUnsafeBytes { Darwin.write(socket, $0.baseAddress! + head, $0.count - head) }
            if count >= 0 {
                head += count
                unreported += count
            } else if errno == EAGAIN {
                blocked = true
            } else if errno != EINTR {
                return breakOff(telling: true)
            }
        }
        if head == waiting.count { waiting.removeAll(keepingCapacity: true); head = 0 }
        else if head >= Tunnels.window / 2 { waiting = Data(waiting.dropFirst(head)); head = 0 }
        writing?.isOn = blocked
        if unreported >= Tunnels.window / 4 {
            link.send(.tunnelTaken(id: id, count: unreported))
            unreported = 0
        }
        if heardEnd, waiting.isEmpty {
            shutdown(socket, SHUT_WR)
            finish()
        }
    }

    // MARK: The end

    /// Over once both programs have said all they had to say.
    private func finish() {
        if saidEnd, heardEnd, waiting.isEmpty { stop() }
    }

    func breakOff(telling: Bool) {
        guard !isOver else { return }
        if telling { link.send(.tunnelClosed(id: id)) }
        if let socket { Loopback.breakOnClose(socket) }
        stop()
    }

    private func stop() {
        guard !isOver else { return }
        isOver = true
        socket = nil
        waiting = Data()
        reading?.cancel()
        writing?.cancel()
        onOver()
    }
}

/// A dispatch source that can be switched on and off any number of times.
private final class Watch {
    private let source: any DispatchSourceProtocol

    init(_ source: any DispatchSourceProtocol, _ group: DispatchGroup, _ handler: @escaping () -> Void) {
        self.source = source
        group.enter()
        source.setEventHandler(handler: handler)
        source.setCancelHandler { group.leave() }
    }

    var isOn = false {
        didSet {
            guard isOn != oldValue else { return }
            isOn ? source.resume() : source.suspend()
        }
    }

    func cancel() {
        source.cancel()
        // The cancel handler of a suspended source never runs.
        isOn = true
    }
}
