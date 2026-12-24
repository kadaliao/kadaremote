import Foundation
import KadaCore
import Observation

/// A shell on a computer, over a connection of its own: neither the desktop nor its
/// permissions are needed. The shell stays on the computer when this goes away, and
/// `start` finds it again.
@MainActor
@Observable
public final class RemoteTerminal: Identifiable {
    public enum State: Equatable, Sendable {
        case connecting
        /// The computer wants its login password, see `unlock`. Says what was wrong with the last one.
        case locked(String?)
        case open
        /// The connection broke and is being made again.
        case interrupted
        /// The shell is gone.
        case ended(String)
        case failed(String)
    }

    public private(set) var state = State.connecting
    /// What the shell calls itself, often the running command or the folder.
    public var title = ""

    /// Bytes to show. `old` ones are from before this connection: questions in them must not be answered again.
    @ObservationIgnored public var onOutput: ((_ data: Data, _ old: Bool) -> Void)?
    /// Start with an empty screen.
    @ObservationIgnored public var onReset: (() -> Void)?

    @ObservationIgnored public let deviceID: UUID
    @ObservationIgnored private let store: DeviceStore
    @ObservationIgnored private let identity: DeviceIdentity
    @ObservationIgnored private let me: PeerDescription
    @ObservationIgnored private var link: ControlLink?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var size = (columns: 80, rows: 24)
    /// The size the computer was told when opening.
    @ObservationIgnored private var asked = (columns: 80, rows: 24)
    @ObservationIgnored private var shell: String?
    /// Kept only until the computer has answered.
    @ObservationIgnored private var password: String?
    /// Gets back to the same shell after an interruption. Gone with this object.
    @ObservationIgnored private var pass: Data?
    /// How much of the shell's output has arrived, and what of that the computer knows about.
    @ObservationIgnored private var position = 0
    @ObservationIgnored private var acknowledged = 0
    @ObservationIgnored private var oldUntil = 0
    @ObservationIgnored private var hasShown = false
    @ObservationIgnored private var lastEcho = MonoClock.micros()

    private static let acknowledgeEvery = 32 << 10

    public init(deviceID: UUID, store: DeviceStore, identity: DeviceIdentity, me: PeerDescription) {
        self.deviceID = deviceID
        self.store = store
        self.identity = identity
        self.me = me
    }

    // MARK: Use

    /// Connects, and once the password is right opens a new shell if this device has none there.
    public func start(columns: Int, rows: Int) {
        size = (columns, rows)
        guard loop == nil else { return }
        state = .connecting
        run()
    }

    public func restart() {
        close()
        state = .connecting
        run()
    }

    public func unlock(_ password: String) {
        guard case .locked = state else { return }
        self.password = password
        state = .connecting
        // Without a connection it goes out with the next one.
        if let link { open(link) }
    }

    public func send(_ data: Data) {
        guard state == .open, !data.isEmpty else { return }
        link?.send(.terminalInput, attachment: data)
    }

    public func resize(columns: Int, rows: Int) {
        guard columns != size.columns || rows != size.rows else { return }
        size = (columns, rows)
        if state == .open { link?.send(.terminalResize(columns: columns, rows: rows)) }
    }

    /// Call when the app comes back to the foreground: a connection that slept is usually dead.
    public func resume() {
        guard loop != nil, state != .open || MonoClock.micros() - lastEcho > 4_000_000 else { return }
        if state == .open { state = .interrupted }
        close()
        run()
    }

    /// Ends the shell and everything in it.
    public func end() { link?.send(.terminalEnd) }

    /// Only leaves; the shell goes on.
    public func close() {
        loop?.cancel()
        loop = nil
        link?.close()
        link = nil
    }

    // MARK: Connection

    private func run() { loop = Task { [weak self] in await self?.keepConnected() } }

    private func keepConnected() async {
        var failures = 0
        while !Task.isCancelled {
            guard let device = store.device(deviceID) else { return }
            do {
                guard let key = device.key, let hit = await Prober.firstReachable(device.addresses, port: device.port) else { throw URLError(.cannotConnectToHost) }
                let link = try await ControlLink.connect(to: hit.endpoint, identity: identity, me: me, purpose: .terminal, expectedKey: key) { _ in nil }
                guard !Task.isCancelled else { link.close(); return }
                self.link = link
                failures = 0
                if try await serve(link) { return }
            } catch {
                guard !Task.isCancelled else { return }
                switch error {
                case HandshakeError.identityChanged: return stop(.failed("这台电脑的身份和上次不一样，连接已中止。"))
                case HandshakeError.denied(let why): return stop(.failed(why.isEmpty ? "电脑拒绝了连接" : why))
                // It asked for a pairing code.
                case is CancellationError: return stop(.failed("这台电脑不再认得这台设备，请回到设备页重新配对。"))
                default: break
                }
            }
            guard !Task.isCancelled else { return }
            link = nil
            if state == .open { state = .interrupted }
            failures += 1
            if state == .connecting, failures >= 3 { return stop(.failed("连不上这台电脑。请确认它开着、没有睡眠，并且 KadaRemote 正在运行。")) }
            try? await Task.sleep(for: .milliseconds(min(3000, 300 * failures)))
        }
    }

    private func stop(_ final: State) {
        state = final
        link?.close()
        link = nil
        loop = nil
    }

    private func open(_ link: ControlLink) {
        asked = size
        link.send(.terminalOpen(TerminalRequest(id: shell, position: position, columns: size.columns, rows: size.rows, password: password, pass: pass)))
    }

    /// True once there is nothing left to connect to.
    private func serve(_ link: ControlLink) async throws -> Bool {
        lastEcho = MonoClock.micros()
        open(link)
        let heartbeat = Task { [weak self] in
            var n = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                n += 1
                link.send(.ping(n))
                // TCP alone can take a minute to notice that the network is gone.
                if MonoClock.micros() - self.lastEcho > 9_000_000 { link.close(); return }
            }
        }
        defer { heartbeat.cancel() }
        for try await (message, attachment) in link.messages {
            guard !Task.isCancelled else { return true }
            lastEcho = MonoClock.micros()
            switch message {
            case .terminalLocked(let why):
                // Connecting anew while the user is typing: what was wrong still stands.
                if case .locked = state, why == nil { break }
                password = nil
                pass = nil
                state = .locked(why)
            case .terminalOpened(let opened):
                password = nil
                pass = opened.pass
                if opened.id != shell || opened.position != position {
                    // Nothing to clear the first time.
                    if hasShown { onReset?() }
                    hasShown = false
                    shell = opened.id
                    position = opened.position
                }
                acknowledged = position
                oldUntil = opened.end
                state = .open
                if size != asked { link.send(.terminalResize(columns: size.columns, rows: size.rows)) }
            case .terminalOutput: show(attachment, link)
            case .terminalClosed(let closed):
                // The next one starts from nothing.
                shell = nil
                position = 0
                password = nil
                pass = nil
                stop(closed.kind == .exited ? .ended(closed.message) : .failed(closed.message))
                return true
            default: break
            }
        }
        return false
    }

    private func show(_ data: Data, _ link: ControlLink) {
        hasShown = true
        let old = min(max(oldUntil - position, 0), data.count)
        if old > 0 { onOutput?(Data(data.prefix(old)), true) }
        if old < data.count { onOutput?(Data(data.dropFirst(old)), false) }
        position += data.count
        guard position - acknowledged >= Self.acknowledgeEvery else { return }
        acknowledged = position
        link.send(.terminalSeen(position))
    }
}
