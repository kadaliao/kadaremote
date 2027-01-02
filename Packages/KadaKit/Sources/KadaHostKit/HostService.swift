#if os(macOS)
import AppKit
import CryptoKit
import KadaCore
import Network
import Observation

/// The host: listens, decides who may connect, and runs their sessions.
@MainActor
@Observable
public final class HostService {
    public enum State: Equatable, Sendable { case stopped, running, failed(String) }

    public struct Options: Equatable, Sendable {
        public var port = Wire.defaultPort
        /// Off: only the tailnet (and this Mac) can connect.
        public var allowLAN = true
        /// Devices signed in to the same Tailscale account need no code.
        public var trustTailnetAccount = true
        public init() {}
    }

    public struct ActiveSession: Identifiable, Sendable, Equatable {
        public let id: ObjectIdentifier
        public var name: String
        public var model: String
        public var since: Date
    }

    /// A shell opened from another device. It goes on while nobody is looking.
    public struct ActiveTerminal: Identifiable, Sendable, Equatable {
        public let id: String
        public var name: String
        public var since: Date
    }

    /// A device that is connected for this Mac's ports.
    public struct ActiveMapping: Identifiable, Sendable, Equatable {
        public let id: ObjectIdentifier
        public var name: String
        public var since: Date
    }

    public private(set) var state = State.stopped
    public private(set) var sessions: [ActiveSession] = []
    public private(set) var terminals: [ActiveTerminal] = []
    public private(set) var mappings: [ActiveMapping] = []
    public private(set) var trusted: [TrustedDevice]
    public private(set) var pairingCode = PairingCode.random()
    public private(set) var pairingCodeExpires = Date.now + codeLifetime
    public private(set) var tailscale: TailscaleStatus?
    public var options: Options { didSet { if options != oldValue, state == .running { restart() } } }
    /// Trusted devices may open a shell, with the login password. It works while the computer
    /// is locked, so this is for the user to turn on.
    public var allowsTerminals = false { didSet { if !allowsTerminals { endTerminals(because: Self.terminalsOff) } } }
    /// Trusted devices may connect to the ports of this Mac, those only open to itself included.
    /// Works while it is locked, and some programs do as they are told by whoever connects.
    public var allowsPorts = false {
        didSet { if allowsPorts != oldValue { for c in portChannels.values { c.allow(allowsPorts, because: Self.portsOff) } } }
    }
    public let identity: DeviceIdentity
    public let me: PeerDescription

    static let codeLifetime: TimeInterval = 600
    private static let terminalsOff = "这台电脑没有允许终端。请在电脑上打开 KadaRemote，在“本机”页里打开“允许打开终端”。"
    private static let portsOff = "这台电脑没有允许端口映射。请在电脑上打开 KadaRemote，在“本机”页里打开“允许端口映射”，这里会自动继续。"
    private static let removed = "这台设备已被移除"
    /// An idle shell nobody has come back to for this long is ended.
    var terminalLifetime: TimeInterval = 24 * 3600
    /// Whether shells go on when this app quits. Unless told, all but those of dry runs do.
    @ObservationIgnored public var keepsTerminals: Bool?

    @ObservationIgnored private var store: TrustStore
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var udp: UDPSocket?
    @ObservationIgnored private var connections: [ObjectIdentifier: HostConnection] = [:]
    @ObservationIgnored private var portChannels: [ObjectIdentifier: PortChannel] = [:]
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private var shells: [String: KeptShell] = [:]
    @ObservationIgnored private let gate = PasswordGate { DryRun.log == nil ? try await PasswordGate.isLoginPassword($0) : $0 == DryRun.password }
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var pairingBlockedUntil = Date.distantPast
    @ObservationIgnored private var handshaking = 0
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private let routes = Routes()
    @ObservationIgnored let stage = Stage()

    public init(options: Options = Options(), directory: URL = DeviceIdentity.supportDirectory) throws {
        self.options = options
        self.directory = directory
        identity = try DeviceIdentity.loadOrCreate(in: directory)
        store = TrustStore(directory: directory)
        trusted = store.devices
        me = PeerDescription(name: Host.current().localizedName ?? "Mac", model: Machine.model)
    }

    public var fingerprint: String { DeviceIdentity.fingerprint(identity.publicKey) }

    /// Addresses a viewer can try, tailnet first.
    public var addresses: [String] {
        var out = tailscale?.running == true ? tailscale!.selfAddresses.filter { !$0.contains(":") } : []
        if tailscale?.running == true, let dns = tailscale?.selfDNSName, !dns.isEmpty { out.append(dns) }
        if options.allowLAN { out += Machine.lanAddresses() }
        return out
    }

    public var pairingLink: PairingLink {
        PairingLink(name: me.name, addresses: addresses, port: options.port, fingerprint: fingerprint, code: pairingCode)
    }

    // MARK: Lifecycle

    public func start() {
        guard state != .running else { return }
        do {
            guard let port = NWEndpoint.Port(rawValue: options.port) else { throw HostError("端口不合法") }
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 5
            tcp.keepaliveInterval = 3
            tcp.keepaliveCount = 3
            let parameters = NWParameters(tls: nil, tcp: tcp)
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: port)
            if options.allowLAN {
                listener.service = NWListener.Service(name: me.name, type: Wire.bonjourType, txtRecord: NWTXTRecord(["f": fingerprint, "m": me.model]))
            }
            listener.stateUpdateHandler = { [weak self] new in
                Task { @MainActor in self?.listenerChanged(new) }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in await self?.accept(connection) }
            }
            let udp = try UDPSocket(port: options.port)
            udp.start { [routes] data, from in
                guard let from, let id = DatagramCipher.connectionID(of: data), let session = routes[id] else { return }
                session.receive(data, from: from)
            }
            // Before a device asks for its own.
            findTerminals()
            listener.start(queue: .main)
            self.udp = udp
            self.listener = listener
            state = .running
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.refresh()
                    try? await Task.sleep(for: .seconds(15))
                }
            }
        } catch {
            stopListening()
            state = .failed(error.localizedDescription)
        }
    }

    public func stop() {
        endTerminals(because: "被控端已关闭远程控制")
        stopListening()
    }

    private func stopListening() {
        ticker?.cancel()
        listener?.cancel()
        listener = nil
        for c in connections.values { c.close(reason: "被控端已关闭远程控制") }
        for c in portChannels.values { c.close() }
        udp?.close()
        udp = nil
        state = .stopped
    }

    private func restart() {
        stopListening()
        // Give the kernel a moment to free the port.
        Task { try? await Task.sleep(for: .milliseconds(300)); start() }
    }

    private func listenerChanged(_ new: NWListener.State) {
        if case .failed(let error) = new {
            stopListening()
            state = .failed(error == .posix(.EADDRINUSE) ? "端口 \(options.port) 被占用，可能已经有一个 KadaRemote 在运行" : error.localizedDescription)
        }
    }

    private func refresh() async {
        let status = await TailscaleCLI.status()
        if status != tailscale { tailscale = status }
        if Date.now > pairingCodeExpires { rotatePairingCode() }
    }

    public func rotatePairingCode() {
        pairingCode = PairingCode.random()
        pairingCodeExpires = .now + Self.codeLifetime
        failures = 0
    }

    public func forget(_ device: TrustedDevice) {
        store.remove(device.key)
        trusted = store.devices
        for c in connections.values where c.link.peerKey == device.key { c.close(reason: Self.removed) }
        for c in portChannels.values where c.link.peerKey == device.key { c.close() }
        for s in shells.values where s.memo.owner == device.key { s.terminate(because: Self.removed) }
    }

    public func disconnect(_ session: ActiveSession) { connections[session.id]?.close(reason: "被控端断开了连接") }

    public func end(_ terminal: ActiveTerminal) { shells[terminal.id]?.terminate(because: "电脑上结束了这个终端") }

    public func stats() -> [(name: String, stats: StreamStats)] {
        connections.values.compactMap { c in c.stream.map { (c.link.peer.name, $0.currentStats()) } }
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) async {
        // Strangers only ever hold a few slots.
        guard handshaking < 16, state == .running else { connection.cancel(); return }
        handshaking += 1
        let link = try? await ControlLink.accept(connection, identity: identity, me: me, authority: self)
        handshaking -= 1
        guard let link else { return }
        guard state == .running else { link.close(); return }
        switch link.purpose {
        case .files:
            Task { await FileChannel(link: link).run() }
            return
        case .terminal:
            let channel = TerminalChannel(link: link) { [weak self] request in
                guard let self else { throw CancellationError() }
                return try await self.openTerminal(request, for: link)
            }
            Task { await channel.run() }
            return
        case .ports:
            await servePorts(link)
            return
        case .control: break
        }
        // The same device again: its old connection is dead even if TCP has not noticed.
        for old in connections.values where old.link.peerKey == link.peerKey {
            trace("\(link.peer.name) 重新连接，结束旧会话")
            old.retire()
            old.close(reason: "这台设备重新连接了")
        }
        let c = HostConnection(link: link, host: self)
        let id = ObjectIdentifier(c)
        connections[id] = c
        await c.run()
        connections[id] = nil
        sessions.removeAll { $0.id == id }
    }

    private func servePorts(_ link: ControlLink) async {
        // It may have been removed while it was connecting.
        guard store.contains(link.peerKey) else { link.close(); return }
        for old in portChannels.values where old.link.peerKey == link.peerKey { old.close() }
        let channel = PortChannel(link: link, own: Int(options.port)), id = ObjectIdentifier(channel)
        portChannels[id] = channel
        mappings.append(ActiveMapping(id: id, name: link.peer.name, since: .now))
        channel.allow(allowsPorts, because: Self.portsOff)
        await channel.run()
        portChannels[id] = nil
        mappings.removeAll { $0.id == id }
    }

    private func openTerminal(_ request: TerminalRequest, for link: ControlLink) async throws -> TerminalChannel.Answer {
        try checkTerminals(for: link)
        if let pass = request.pass, let s = shell(of: link), s.memo.pass == Data(SHA256.hash(data: pass)) { return .shell(s, pass: pass) }
        guard let password = request.password else { return .locked(gate.blocked) }
        if let why = try await gate.refusal(of: password) {
            trace("\(link.peer.name) 没有打开终端：\(why)")
            return .locked(why)
        }
        // Things may have changed in the meantime.
        try checkTerminals(for: link)
        let shell = try shell(of: link) ?? newShell(for: link, columns: request.columns, rows: request.rows)
        let pass = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        shell.setPass(Data(SHA256.hash(data: pass)))
        return .shell(shell, pass: pass)
    }

    /// A connection outlives the removal of its device, so trust is looked up each time.
    private func checkTerminals(for link: ControlLink) throws {
        guard allowsTerminals, state == .running else { throw HostError(Self.terminalsOff) }
        guard store.contains(link.peerKey) else { throw HostError(Self.removed) }
    }

    private func shell(of link: ControlLink) -> KeptShell? { shells.values.first { $0.memo.owner == link.peerKey && !$0.isEnding } }

    private func newShell(for link: ControlLink, columns: Int, rows: Int) throws -> KeptShell {
        let plain = DryRun.skip("terminal")
        let memo = KeptShell.Memo(owner: link.peerKey, name: link.peer.name, since: .now)
        let shell = try KeptShell.start(memo: memo, columns: columns, rows: rows, plain: plain, folder: terminalFolder,
                                        lifetime: terminalLifetime, ended: shellEnded)
        add(shell)
        trace("\(link.peer.name) 打开终端")
        return shell
    }

    private func add(_ shell: KeptShell) {
        shells[shell.id] = shell
        terminals.append(ActiveTerminal(id: shell.id, name: shell.memo.name, since: shell.memo.since))
    }

    private var shellEnded: @Sendable (String) -> Void {
        { [weak self] id in
            Task { @MainActor in
                self?.shells[id] = nil
                self?.terminals.removeAll { $0.id == id }
            }
        }
    }

    /// Where the shells wait for the next run of this app, if they go on without it.
    private var terminalFolder: URL? { keepsTerminals ?? (DryRun.log == nil) ? try? KeptShell.folder(for: directory) : nil }

    /// Goes on with the shells an earlier run of this app has left behind.
    private func findTerminals() {
        guard let folder = terminalFolder else { return }
        for shell in KeptShell.find(in: folder, except: Set(shells.keys), ended: shellEnded) {
            add(shell)
            if !allowsTerminals { shell.terminate(because: Self.terminalsOff) } else if !store.contains(shell.memo.owner) { shell.terminate(because: Self.removed) }
            else { trace("接回 \(shell.memo.name) 的终端") }
        }
    }

    /// As if this app were gone, for tests.
    func leaveTerminals() {
        for s in shells.values { s.leave() }
        stopListening()
    }

    private func endTerminals(because why: String) { for s in shells.values { s.terminate(because: why) } }

    func sessionStarted(_ c: HostConnection) {
        let id = ObjectIdentifier(c)
        guard !sessions.contains(where: { $0.id == id }) else { return }
        sessions.append(ActiveSession(id: id, name: c.link.peer.name, model: c.link.peer.model, since: .now))
    }

    func sessionStopped(_ c: HostConnection) { sessions.removeAll { $0.id == ObjectIdentifier(c) } }

    func makeStream(keys: SessionKeys, display: CGDirectDisplayID, settings: StreamSettings, relayed: Bool) throws -> StreamSession {
        guard let udp else { throw HostError("被控端没有在运行") }
        let id = UInt32.random(in: 1...UInt32.max)
        let session = StreamSession(id: id, keys: keys, socket: udp, display: display, settings: settings, relayed: relayed)
        routes[id] = session
        return session
    }

    func removeStream(_ id: UInt32) { routes[id] = nil }

    /// Every running capture leaves out the privacy covers, whoever asked for them.
    func refilter() { for c in connections.values { c.refilter() } }

    func info() -> HostInfo {
        HostInfo(name: me.name, model: me.model, os: "macOS " + Machine.osVersion,
                 appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
                 addresses: addresses, macs: Machine.macAddresses(), displays: DisplayController.shared.displays(),
                 canCapture: Permissions.screenRecording, canControl: Permissions.accessibility,
                 canCreateDisplay: DisplayController.shared.canCreateDisplay,
                 peers: tailscale?.running == true ? tailscale!.peers : [], home: NSHomeDirectory(), touch: true, screens: true,
                 terminal: allowsTerminals, ports: allowsPorts, previews: true)
    }
}

extension HostService: LinkAuthority {
    public func decide(key: Data, peer: PeerDescription, from endpoint: NWEndpoint?) async -> TrustDecision {
        let address = endpoint.flatMap(SocketAddress.init(endpoint:))
        let tailnet = address?.isTailnet == true
        if !options.allowLAN, !tailnet, address?.isLoopback != true { return .denied("这台电脑只接受 Tailscale 连接") }
        if store.contains(key) {
            store.remember(key: key, name: peer.name, model: peer.model, origin: .code)
            trusted = store.devices
            return .trusted
        }
        if tailnet, options.trustTailnetAccount, let address,
           let who = await TailscaleCLI.whois(address.ip), !who.tagged,
           let mine = await TailscaleCLI.status()?.selfUserID, who.userID == mine {
            store.remember(key: key, name: peer.name, model: peer.model, origin: .tailnet)
            trusted = store.devices
            return .trusted
        }
        return .needsCode
    }

    public func pairingCode() async -> String? {
        if Date.now > pairingCodeExpires { rotatePairingCode() }
        return Date.now < pairingBlockedUntil ? nil : pairingCode
    }

    public func codeAccepted(key: Data, peer: PeerDescription) async {
        store.remember(key: key, name: peer.name, model: peer.model, origin: .code)
        trusted = store.devices
        // Single use.
        rotatePairingCode()
    }

    public func codeRejected() async -> Int {
        failures += 1
        let left = 5 - failures
        if left <= 0 {
            rotatePairingCode()
            pairingBlockedUntil = .now + 60
        }
        return max(0, left)
    }
}

/// Which session a datagram belongs to; read on the socket's queue.
final class Routes: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [UInt32: StreamSession] = [:]
    subscript(id: UInt32) -> StreamSession? {
        get { lock.sync { sessions[id] } }
        set { lock.sync { sessions[id] = newValue } }
    }
}

/// Starting captures and rearranging displays take turns, across all viewers.
@MainActor
final class Stage {
    private var last: Task<Void, Never>?

    @discardableResult
    func run(_ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let task = Task { [last] in
            await last?.value
            await body()
        }
        last = task
        return task
    }
}

/// One viewer's control connection.
@MainActor
final class HostConnection {
    /// Goes up with every display request; a waiting older one is then skipped.
    private var selections = 0
    private var retired = false
    let link: ControlLink
    private unowned let host: HostService
    private(set) var stream: StreamSession?
    private let cursor = CursorMonitor()
    private let clipboard = ClipboardMonitor()
    private let inputSource = InputSourceGuard()
    private var lockWatch: Task<Void, Never>?
    private var routeWatch: Task<Void, Never>?
    private var route: Route?
    /// What the viewer asked for last; `shielded` is what is.
    private var privacy: (shield: Bool, lock: Bool) = (false, false)
    private var shielded = false
    /// A viewer whose connection broke has this long to come back before the covers go.
    private static let grace = Duration.seconds(60)

    init(link: ControlLink, host: HostService) {
        self.link = link
        self.host = host
    }

    func close(reason: String) {
        link.send(.sessionEnded(reason: reason))
        // Let the message out before the socket goes.
        Task { [link] in try? await Task.sleep(for: .milliseconds(200)); link.close() }
    }

    func run() async {
        watchRoute()
        defer { routeWatch?.cancel() }
        do {
            for try await (message, attachment) in link.messages { handle(message, attachment) }
        } catch {}
        await retire().value
    }

    /// Ends the picture for good, whatever is still waiting its turn.
    @discardableResult
    func retire() -> Task<Void, Never> {
        retired = true
        selections += 1
        return host.stage.run { await self.stopStream(ending: .broken) }
    }

    /// Never waits, so pings are answered even while a display is changing.
    private func handle(_ message: ControlMessage, _ attachment: Data) {
        switch message {
        case .requestHostInfo: link.send(.hostInfo(host.info()))
        case .requestThumbnail(let width):
            Task { [link] in
                if let jpeg = try? await ScreenCapture.screenshot(maxWidth: min(max(width, 200), 1600)) { link.send(.thumbnail, attachment: jpeg) }
            }
        case .requestApps: link.send(.apps(Desktop.apps()))
        case .launchApp(let id): if !DryRun.skip("launch \(id)") { Desktop.launch(id) }
        case .startSession(let request): host.stage.run { if !self.retired { await self.start(request) } }
        case .updateSettings(let settings):
            host.stage.run {
                guard self.stream != nil else { return }
                await self.setPrivacy(settings)
                await self.attempt { try await $0.update(settings: settings) }
            }
        case .selectDisplay(let selection):
            selections += 1
            let mine = selections
            host.stage.run { if mine == self.selections { await self.select(selection) } }
        case .stopSession:
            selections += 1
            host.stage.run { await self.stopStream() }
        case .systemAction(.bringWindow):
            guard let stream else { break }
            if !Desktop.bringWindow(to: stream.display) { link.send(.failed("最前面的 App 没有可以移动的窗口。")) }
        case .systemAction(let action):
            Desktop.perform(action) { [stream] event in stream?.inject(event) }
        case .softKeyboard(let active):
            if DryRun.skip("softKeyboard \(active)") { return }
            if active { inputSource.activate() } else { inputSource.restore() }
        case .clipboard(let kind): if !DryRun.skip("clipboard \(kind) \(attachment.count)") { clipboard.set(kind, attachment) }
        case .wake(let macs): WakeOnLAN.send(macs)
        case .ping(let n): link.send(.pong(n))
        default: break
        }
    }

    private func start(_ request: SessionRequest) async {
        await stopStream(ending: .restarting)
        guard Permissions.screenRecording else {
            link.send(.failed("电脑上的 KadaRemote 没有屏幕录制权限。请在 系统设置 › 隐私与安全性 › 录屏与系统录音 里打开。"))
            return
        }
        Power.wakeDisplay()
        // Before anything moves on the computer's own displays.
        await setPrivacy(request.settings)
        do {
            let began = MonoClock.micros()
            let display = try await opening(request.display)
            PrivacyShield.shared.fit()
            let ready = MonoClock.micros()
            let stream = try host.makeStream(keys: link.keys, display: display, settings: request.settings, relayed: route?.kind == .relay)
            stream.onFailure = { [link] why in link.send(.failed(why)) }
            stream.watchTouch(focus: { [link] on in link.send(.textFocus(on)) }, grab: { [link] in link.send(.slideGrabbed) })
            self.stream = stream
            try await stream.start()
            link.send(.sessionStarted(SessionStarted(connectionID: stream.id, displays: DisplayController.shared.displays(),
                                                     current: display, locked: Desktop.isLocked)))
            cursor.onPosition = { [weak stream] p in stream?.cursorMoved(to: p) }
            cursor.onShape = { [link] shape, png in link.send(.cursorShape(shape), attachment: png) }
            cursor.start()
            clipboard.onChange = { [link] kind, data in link.send(.clipboard(kind), attachment: data) }
            clipboard.start()
            watchLock()
            host.sessionStarted(self)
            trace("进入 \(request.display)，显示器 \((ready - began) / 1000)ms，采集 \((MonoClock.micros() - ready) / 1000)ms")
        } catch {
            await stopStream(ending: .failed)
            link.send(.failed(error.localizedDescription))
        }
    }

    private func setPrivacy(_ settings: StreamSettings) async {
        let before = privacy
        privacy = (settings.shield == true, settings.lockAfter == true)
        if privacy.shield { PrivacyShield.shared.locksOnCrash = privacy.lock }
        if privacy.shield, !before.shield || !shielded && stream == nil {
            shielded = true
            PrivacyShield.shared.raise(for: self) { [weak self] in
                self?.shielded = false
                self?.link.send(.shielded(false))
            }
            PrivacyShield.shared.onChange = { [weak host] in host?.refilter() }
            link.send(.shielded(true))
        } else if !privacy.shield {
            if shielded {
                shielded = false
                await PrivacyShield.shared.lower(for: self, lock: false)
                link.send(.shielded(false))
            } else {
                await PrivacyShield.shared.settle()
            }
        }
    }

    func refilter() { host.stage.run { await self.attempt { try await $0.refilter() } } }

    /// The computer's own screen is better than none when a fitted one can't be made.
    private func opening(_ selection: DisplaySelection) async throws -> CGDirectDisplayID {
        do { return try await DisplayController.shared.resolve(selection, for: self) } catch {
            guard selection.isVirtual else { throw error }
            trace("没有换成虚拟屏：\(error.localizedDescription)")
            return try await DisplayController.shared.resolve(.main, for: self)
        }
    }

    private func select(_ selection: DisplaySelection) async {
        await attempt { [self] stream in
            let began = MonoClock.micros()
            let display = try await DisplayController.shared.resolve(selection, for: self)
            PrivacyShield.shared.fit()
            let ready = MonoClock.micros()
            try await stream.show(display: display)
            trace("切换到 \(selection)，显示器 \((ready - began) / 1000)ms，采集 \((MonoClock.micros() - ready) / 1000)ms")
            link.send(.displays(DisplayController.shared.displays(), current: display))
        }
    }

    private func attempt(_ body: (StreamSession) async throws -> Void) async {
        guard let stream else { return }
        do { try await body(stream) } catch { link.send(.failed(error.localizedDescription)) }
    }

    /// Tailscale starts most connections through a relay and moves to a direct path when it finds one.
    private func watchRoute() {
        guard let address = link.remoteEndpoint.flatMap(SocketAddress.init(endpoint:)) else { return }
        routeWatch = Task { [link, weak self] in
            var checks = 0
            while !Task.isCancelled {
                let now = address.isTailnet ? await TailscaleCLI.status()?.routes[address.ip] : Route(.local)
                if let now, now != self?.route {
                    self?.route = now
                    self?.stream?.pathChanged(relayed: now.kind == .relay)
                    link.send(.route(now))
                    trace("\(link.peer.name) \(now.detail)")
                }
                guard address.isTailnet else { return }
                checks += 1
                try? await Task.sleep(for: .seconds(checks < 10 ? 2 : 6))
            }
        }
    }

    private func watchLock() {
        lockWatch = Task { [link] in
            var locked = Desktop.isLocked
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                let now = Desktop.isLocked
                if now != locked { locked = now; link.send(.screenLocked(now)) }
            }
        }
    }

    /// Why the picture stops decides what becomes of the display and the covers.
    private enum Ending { case left, broken, failed, restarting }

    private func stopStream(ending: Ending = .left) async {
        lockWatch?.cancel()
        cursor.stop()
        clipboard.stop()
        inputSource.restore()
        if let stream {
            self.stream = nil
            host.removeStream(stream.id)
            await stream.stop()
            host.sessionStopped(self)
        }
        guard ending != .restarting else { return }
        // Locked while everything is still covered.
        if shielded, ending == .left, privacy.lock { await Desktop.lock() }
        await DisplayController.shared.release(for: self)
        if shielded {
            shielded = false
            await PrivacyShield.shared.lower(for: self, lock: ending == .broken && privacy.lock, grace: ending == .broken ? Self.grace : nil)
        }
        privacy = (false, false)
    }
}
#endif
