import Foundation
import KadaCore
import Observation

/// Makes ports of a computer appear on this device, under `localhost` and if possible with the
/// same number. Uses a connection of its own and keeps it up for as long as ports are wanted.
@MainActor
@Observable
public final class PortMapper: Identifiable {
    public enum State: Equatable, Sendable {
        case off
        case connecting
        case open
        /// The computer does not allow it. Goes on by itself once it does.
        case refused(String)
        /// Can't be reached at the moment; still trying.
        case unreachable
        /// Has given up.
        case failed(String)
    }

    /// A port of the computer, and what has become of it here.
    public struct Entry: Identifiable, Equatable, Sendable {
        public let port: Int
        /// Nil if nothing listens there, or nothing the computer can see.
        public let listening: ListeningPort?
        public let isWanted: Bool
        /// The port on this device while it is mapped.
        public let local: Int?
        public var id: Int { port }
        public var address: String? { local.map { "localhost:\($0)" } }
        public var url: URL? { address.flatMap { URL(string: "http://\($0)") } }
    }

    public private(set) var state = State.off
    public private(set) var choices: PortChoices
    /// Someone is looking at the list, which needs the connection even if no port is wanted.
    public var isWatched = false { didSet { if isWatched != oldValue { settle() } } }

    private var listening: [ListeningPort] = []
    /// Ports here, by the port on the computer.
    private var mapped: [Int: Int] = [:]

    @ObservationIgnored public let deviceID: UUID
    @ObservationIgnored private let store: DeviceStore
    @ObservationIgnored private let identity: DeviceIdentity
    @ObservationIgnored private let me: PeerDescription
    @ObservationIgnored private var listeners: [Int: LoopbackListener] = [:]
    @ObservationIgnored private var link: ControlLink?
    @ObservationIgnored private var tunnels: Tunnels?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var activity: (any NSObjectProtocol)?

    public init(deviceID: UUID, store: DeviceStore, identity: DeviceIdentity, me: PeerDescription) {
        self.deviceID = deviceID
        self.store = store
        self.identity = identity
        self.me = me
        choices = store.device(deviceID)?.ports ?? PortChoices()
    }

    public var entries: [Entry] {
        let known = Dictionary(uniqueKeysWithValues: listening.map { ($0.port, $0) })
        return Set(known.keys).union(choices.single.filter(\.value).keys).sorted().map { port in
            Entry(port: port, listening: known[port], isWanted: choices.wants(port, known[port]), local: mapped[port])
        }
    }

    // MARK: Use

    /// Connects if any port is wanted. Call once after creating.
    public func start() { settle() }

    public func setAutomatic(_ on: Bool) { change { $0.automatic = on } }

    public func setWanted(_ port: Int, _ on: Bool) {
        guard (1...65535).contains(port) else { return }
        let found = listening.first { $0.port == port }
        change { $0.set(port, on, found) }
    }

    public func retry() {
        stop()
        settle()
    }

    /// For good: the device was removed.
    public func close() { stop() }

    private func change(_ edit: (inout PortChoices) -> Void) {
        var new = choices
        edit(&new)
        guard new != choices else { return }
        choices = new
        store.update(deviceID) { $0.ports = new }
        settle()
        map()
    }

    private func settle() {
        if choices.wantsAny || isWatched {
            guard loop == nil else { return }
            state = .connecting
            // Without this, macOS slows the app down once its windows are closed.
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "端口映射")
            loop = Task { [weak self] in await self?.keepConnected() }
        } else {
            stop()
        }
    }

    private func stop(_ final: State = .off) {
        loop?.cancel()
        loop = nil
        dropped()
        state = final
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    // MARK: Connection

    private func keepConnected() async {
        var failures = 0
        while !Task.isCancelled {
            guard let device = store.device(deviceID), let key = device.key else { return stop() }
            do {
                guard let hit = await Prober.firstReachable(device.addresses, port: device.port) else { throw URLError(.cannotConnectToHost) }
                let link = try await ControlLink.connect(to: hit.endpoint, identity: identity, me: me, purpose: .ports, expectedKey: key) { _ in nil }
                guard !Task.isCancelled else { link.close(); return }
                self.link = link
                failures = 0
                try await serve(link)
            } catch {
                guard !Task.isCancelled else { return }
                switch error {
                case HandshakeError.identityChanged: return stop(.failed("这台电脑的身份和上次不一样，连接已中止。"))
                case HandshakeError.denied(let why): return stop(.failed(why.isEmpty ? "电脑拒绝了连接" : why))
                // It asked for a pairing code.
                case is CancellationError: return stop(.failed("这台电脑不再认得这台设备，请重新配对。"))
                default: break
                }
            }
            guard !Task.isCancelled else { return }
            dropped()
            failures += 1
            state = failures < 3 ? .connecting : .unreachable
            // It may be asleep for days, so not too often.
            try? await Task.sleep(for: .milliseconds(min(15_000, 300 << min(failures, 6))))
        }
    }

    private func dropped() {
        link?.close()
        link = nil
        tunnels = nil
        listening = []
        map()
    }

    private func serve(_ link: ControlLink) async throws {
        let tunnels = Tunnels(link: link)
        self.tunnels = tunnels
        let heartbeat = Task { [weak self] in
            var n = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { return }
                n += 1
                link.send(.ping(n))
                // TCP alone can take a minute to notice that the network is gone.
                if tunnels.silence > 14_000_000 { link.close(); return }
                self?.giveWay()
            }
        }
        defer { heartbeat.cancel() }
        try await tunnels.run { [weak self] message in await self?.handle(message, from: tunnels) }
    }

    private func handle(_ message: ControlMessage, from source: Tunnels) {
        guard tunnels === source else { return }
        switch message {
        case .ports(let now):
            listening = now
            state = .open
        case .portsOff(let why):
            listening = []
            state = .refused(why)
        default: return
        }
        map()
    }

    // MARK: Ports on this device

    /// Listens on what is wanted and on nothing else.
    private func map() {
        let wanted = state == .open && tunnels != nil ? Set(entries.filter(\.isWanted).map(\.port)) : []
        for (port, listener) in listeners where !wanted.contains(port) {
            listener.close()
            listeners[port] = nil
        }
        if let tunnels {
            for port in wanted.sorted() where listeners[port] == nil {
                listeners[port] = LoopbackListener.open(like: port) { [weak tunnels] socket in
                    if let tunnels { tunnels.carry(socket, to: port) } else { Darwin.close(socket) }
                }
            }
        }
        let now = listeners.mapValues(\.port)
        if mapped != now { mapped = now }
    }

    /// A program on this device that starts to listen on a mapped port comes first: `localhost`
    /// would otherwise go on leading to the computer, without a word.
    private func giveWay() {
        let taken = listeners.filter { Loopback.isTaken($0.value.port) }
        guard !taken.isEmpty else { return }
        for (port, listener) in taken {
            listener.close()
            listeners[port] = nil
        }
        map()
    }
}
