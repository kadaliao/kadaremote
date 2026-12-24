import CoreGraphics
import Foundation
import ImageIO
import KadaCore
import Network
import Observation

/// One computer as the viewer sees it: a control connection that comes up when
/// its page opens, and a stream on top of it while the desktop is shown.
@MainActor
@Observable
public final class RemoteSession {
    public enum Link: Equatable, Sendable {
        case idle
        case connecting
        /// Waiting for the pairing code; `attemptsLeft` is set after a wrong one.
        case needsCode(attemptsLeft: Int?)
        case connected
        case failed(String)
    }

    public enum Stream: Equatable, Sendable { case off, starting, live, interrupted }

    public let deviceID: UUID
    public private(set) var link = Link.idle
    public private(set) var stream = Stream.off
    public private(set) var info: HostInfo?
    public private(set) var apps: [AppInfo] = []
    public private(set) var thumbnail: CGImage?
    public private(set) var displays: [DisplayInfo] = []
    public private(set) var currentDisplay: UInt32 = 0
    public private(set) var videoSize = CGSize.zero
    public private(set) var stats = SessionStats()
    /// nil until the computer has told.
    public private(set) var route: Route?
    public private(set) var cursorPosition = UnitPoint2D(x: 0.5, y: 0.5)
    public private(set) var cursorVisible = true
    public private(set) var cursorShape: CursorShape?
    public private(set) var cursorImage: CGImage?
    public private(set) var screenLocked = false
    /// The computer has blacked out its own displays.
    public private(set) var shielded = false
    /// Problems worth a short banner; cleared by the view.
    public var notice: String?
    public private(set) var viewOnly = false
    /// What the session shows; changed through `show(_:)`.
    public private(set) var selection = DisplaySelection.main
    public private(set) var preferences: DevicePreferences

    @ObservationIgnored public let surface = VideoSurface()
    /// Text or image that was just copied on the computer.
    @ObservationIgnored public var onClipboard: ((ClipboardKind, Data) -> Void)?
    @ObservationIgnored public var onTextFocus: ((Bool) -> Void)?
    @ObservationIgnored public var onSlideGrabbed: (() -> Void)?

    @ObservationIgnored private let store: DeviceStore
    @ObservationIgnored private let identity: DeviceIdentity
    @ObservationIgnored private let me: PeerDescription
    @ObservationIgnored private var control: ControlLink?
    @ObservationIgnored private var media: MediaReceiver?
    @ObservationIgnored private let audio = AudioPlayer()
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var codeRequest: CheckedContinuation<String?, Never>?
    @ObservationIgnored private var presetCode: String?
    @ObservationIgnored private var wantsStream = false
    @ObservationIgnored private var lastLocalMove: UInt64 = 0
    @ObservationIgnored private var lastEcho = MonoClock.micros()

    public init(device: SavedDevice, store: DeviceStore, identity: DeviceIdentity, me: PeerDescription, code: String? = nil) {
        deviceID = device.id
        self.store = store
        self.identity = identity
        self.me = me
        presetCode = code
        preferences = device.preferences
        if let source = CGImageSourceCreateWithURL(store.thumbnailURL(device.id) as CFURL, nil) {
            thumbnail = CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
    }

    // MARK: Connection

    /// Brings up the control connection and keeps it up until `close()`.
    public func open() {
        guard loop == nil else { return }
        link = .connecting
        loop = Task { [weak self] in await self?.run() }
    }

    public func close() {
        leaveDesktop()
        loop?.cancel()
        loop = nil
        codeRequest?.resume(returning: nil)
        codeRequest = nil
        control?.close()
        control = nil
        link = .idle
    }

    public func retry() {
        loop?.cancel()
        loop = nil
        control?.close()
        control = nil
        open()
    }

    public func submit(code: String) {
        guard let request = codeRequest else { return }
        codeRequest = nil
        link = .connecting
        request.resume(returning: code)
    }

    public func cancelCode() {
        codeRequest?.resume(returning: nil)
        codeRequest = nil
    }

    private func run() async {
        var failures = 0
        while !Task.isCancelled {
            guard let device = store.device(deviceID) else { return }
            do {
                guard let hit = await Prober.firstReachable(device.addresses, port: device.port) else { throw URLError(.cannotConnectToHost) }
                let control = try await ControlLink.connect(to: hit.endpoint, identity: identity, me: me, expectedKey: device.key,
                                                            expectedFingerprint: device.key == nil ? device.fingerprint : nil) { [weak self] left in
                    await self?.askForCode(left)
                }
                guard !Task.isCancelled else { control.close(); return }
                failures = 0
                connected(control, hit.endpoint)
                try await serve(control)
                throw URLError(.networkConnectionLost)
            } catch {
                guard !Task.isCancelled else { return }
                dropped()
                switch error {
                case HandshakeError.identityChanged:
                    return fail("这台电脑的身份和上次不一样。如果你重装过它，请删除这台设备后重新添加。")
                case HandshakeError.denied(let why): return fail(why.isEmpty ? "电脑拒绝了连接" : why)
                case HandshakeError.version: return fail("两边的 KadaRemote 版本不兼容，请都更新到最新版")
                case is CancellationError: return fail("已取消配对")
                case HandshakeError.badSignature: return fail("无法确认对方的身份，连接已中止")
                default: break
                }
                failures += 1
                // Keep trying while the desktop is open; otherwise say so after a second attempt.
                if !wantsStream, failures >= 2 {
                    store.setReachability(deviceID, .offline)
                    return fail(Self.unreachable(device))
                }
                try? await Task.sleep(for: .milliseconds(min(3000, 400 * failures)))
            }
        }
    }

    private static func unreachable(_ device: SavedDevice) -> String {
        let tailnet = device.addresses.contains { $0.hasPrefix("100.") || $0.hasSuffix(".ts.net") }
        if tailnet, !LocalNetwork.hasTailnetAddress { return "这台设备没有连上 Tailscale。打开 Tailscale 后再试。" }
        return "连不上这台电脑。请确认它开着、没有睡眠，并且 KadaRemote 正在运行。"
    }

    private func fail(_ message: String) {
        link = .failed(message)
        stream = .off
        wantsStream = false
        loop = nil
    }

    private func askForCode(_ attemptsLeft: Int?) async -> String? {
        if attemptsLeft == nil, let preset = presetCode { presetCode = nil; return preset }
        link = .needsCode(attemptsLeft: attemptsLeft)
        return await withCheckedContinuation { codeRequest = $0 }
    }

    private func connected(_ control: ControlLink, _ endpoint: NWEndpoint) {
        self.control = control
        link = .connected
        store.setReachability(deviceID, .online(milliseconds: 0))
        store.update(deviceID) { d in
            d.key = control.peerKey
            d.name = control.peer.name
            d.model = control.peer.model
            d.lastConnected = .now
            // What worked last time goes first next time.
            if case .hostPort(let host, _) = endpoint, let i = d.addresses.firstIndex(of: "\(host)") {
                d.addresses.insert(d.addresses.remove(at: i), at: 0)
            }
        }
        control.send(.requestHostInfo)
        if wantsStream { requestStream() } else {
            control.send(.requestThumbnail(maxWidth: 900))
            control.send(.requestApps)
        }
    }

    private func dropped() {
        route = nil
        shielded = false
        control?.close()
        control = nil
        media?.stop()
        media = nil
        if wantsStream { stream = .interrupted }
        link = .connecting
    }

    private func serve(_ control: ControlLink) async throws {
        lastEcho = MonoClock.micros()
        let heartbeat = Task { [weak self] in
            var n = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self else { return }
                n += 1
                control.send(.ping(n))
                // TCP alone can take a minute to notice that the network is gone.
                if MonoClock.micros() - self.lastEcho > 9_000_000 { control.close(); return }
            }
        }
        defer { heartbeat.cancel() }
        for try await (message, attachment) in control.messages {
            lastEcho = MonoClock.micros()
            await handle(message, attachment)
        }
    }

    private func handle(_ message: ControlMessage, _ attachment: Data) async {
        switch message {
        case .hostInfo(let new):
            info = new
            store.update(deviceID) { d in
                d.os = new.os
                d.macs = new.macs
                d.addresses += new.addresses.filter { !d.addresses.contains($0) }
                // Old DHCP leases pile up otherwise.
                d.addresses = Array(d.addresses.prefix(6))
            }
        case .thumbnail: setThumbnail(attachment)
        case .apps(let list): apps = list
        case .sessionStarted(let started): begin(started)
        case .displays(let list, let current):
            displays = list
            currentDisplay = current
        case .cursorShape(let shape):
            cursorShape = shape
            cursorImage = CGImageSourceCreateWithData(attachment as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        case .screenLocked(let locked): screenLocked = locked
        case .textFocus(let on): onTextFocus?(on)
        case .slideGrabbed: onSlideGrabbed?()
        case .route(let new): route = new
        case .shielded(let on):
            if !on, shielded, preferences.shield == true, wantsStream { notice = "有人在电脑上结束了隐私屏，电脑已经锁定。" }
            shielded = on
        case .clipboard(let kind): onClipboard?(kind, attachment)
        case .failed(let why):
            notice = why
            if stream == .starting { leaveDesktop() }
        case .sessionEnded(let reason):
            notice = reason
            fail(reason)
            control?.close()
            loop?.cancel()
        default: break
        }
    }

    // MARK: Desktop

    public func enterDesktop(viewOnly: Bool = false, selection: DisplaySelection = .main) {
        self.viewOnly = viewOnly
        self.selection = selection
        wantsStream = true
        stream = .starting
        audio.setMuted(!preferences.audio)
        if link == .connected { requestStream() } else { open() }
    }

    public func leaveDesktop() {
        guard wantsStream || stream != .off else { return }
        wantsStream = false
        if let image = surface.snapshot(maxWidth: 900) {
            thumbnail = image
            if let jpeg = Self.jpeg(image) { store.saveThumbnail(deviceID, jpeg) }
        }
        media?.stop()
        media = nil
        audio.stop()
        control?.send(.stopSession)
        shielded = false
        stream = .off
        videoSize = .zero
    }

    private func requestStream() {
        control?.send(.startSession(SessionRequest(display: selection, settings: preferences.stream(viewOnly: viewOnly))))
    }

    private func begin(_ started: SessionStarted) {
        guard wantsStream, let control, let remote = control.remoteEndpoint.flatMap(SocketAddress.init(endpoint:)) else { return }
        displays = started.displays
        currentDisplay = started.current
        screenLocked = started.locked
        media?.stop()
        do {
            let media = try MediaReceiver(address: remote, connectionID: started.connectionID, keys: control.keys, surface: surface, audio: audio)
            media.onStats = { [weak self] s in Task { @MainActor in self?.stats = s } }
            media.onFirstFrame = { [weak self] size in
                Task { @MainActor in
                    guard let self, self.wantsStream else { return }
                    self.videoSize = size
                    self.stream = .live
                }
            }
            media.onCursor = { [weak self] p, visible in Task { @MainActor in self?.hostMovedCursor(p, visible) } }
            media.onStall = { [weak self] stalled in
                Task { @MainActor in
                    guard let self, self.wantsStream, self.stream == .live || self.stream == .interrupted else { return }
                    self.stream = stalled ? .interrupted : .live
                }
            }
            if preferences.audio { audio.start() }
            media.start()
            self.media = media
        } catch {
            notice = "媒体通道打不开：\(error.localizedDescription)"
        }
    }

    public func show(_ new: DisplaySelection) {
        selection = new
        control?.send(.selectDisplay(new))
    }

    public func change(_ edit: (inout DevicePreferences) -> Void) {
        var new = preferences
        edit(&new)
        guard new != preferences else { return }
        let old = preferences
        preferences = new
        store.update(deviceID) { $0.preferences = new }
        audio.setMuted(!new.audio)
        if new.audio, stream == .live { audio.start() }
        if wantsStream, new.stream(viewOnly: viewOnly) != old.stream(viewOnly: viewOnly) {
            control?.send(.updateSettings(new.stream(viewOnly: viewOnly)))
        }
    }

    public func setShield(_ on: Bool) {
        if on, preferences.shield == true, !shielded, wantsStream {
            // Someone at the computer ended it: ask as if for the first time.
            var off = preferences.stream(viewOnly: viewOnly)
            off.shield = nil
            control?.send(.updateSettings(off))
            control?.send(.updateSettings(preferences.stream(viewOnly: viewOnly)))
        } else {
            change { $0.shield = on }
        }
    }

    public func setViewOnly(_ value: Bool) {
        viewOnly = value
        control?.send(.updateSettings(preferences.stream(viewOnly: value)))
    }

    /// Call when the app comes back to the foreground.
    public func resume() {
        guard wantsStream else { return }
        audio.resume()
        surface.refresh()
        media?.recoverDecoder()
        control?.send(.ping(0))
    }

    // MARK: Input

    public func send(_ events: InputEvent...) { send(events) }

    public func send(_ events: [InputEvent]) {
        guard !viewOnly else { return }
        media?.send(events)
        for e in events {
            switch e {
            case .move(let p), .button(_, _, _, let p), .tap(let p, _, _), .slide(let p):
                // Shown at once; the host's own report arrives a round trip later.
                cursorPosition = p
                lastLocalMove = MonoClock.micros()
            default: break
            }
        }
    }

    private func hostMovedCursor(_ p: UnitPoint2D, _ visible: Bool) {
        cursorVisible = visible
        // While this side moves the pointer, the host's echoes are old news.
        if MonoClock.micros() - lastLocalMove > UInt64(stats.rtt) * 1000 + 250_000 { cursorPosition = p }
    }

    /// Presses `usage` with `modifiers` held.
    public func chord(_ modifiers: [UInt16], _ usage: UInt16) {
        send(modifiers.map { .key(usage: $0, down: true) } + [.key(usage: usage, down: true), .key(usage: usage, down: false)]
            + modifiers.reversed().map { .key(usage: $0, down: false) })
    }

    public func type(_ text: String) { send(InputEvent.textEvents(text)) }
    public func perform(_ action: SystemAction) { control?.send(.systemAction(action)) }
    public func setSoftKeyboard(_ active: Bool) { control?.send(.softKeyboard(active: active)) }
    public func launch(_ app: AppInfo) { control?.send(.launchApp(bundleID: app.id)) }
    public func wake(_ macs: [String]) { control?.send(.wake(macs: macs)) }
    public func sendClipboard(_ kind: ClipboardKind, _ data: Data) { control?.send(.clipboard(kind), attachment: data) }
    public func reloadApps() { control?.send(.requestApps) }
    public func reloadThumbnail() { control?.send(.requestThumbnail(maxWidth: 900)) }

    /// Where a second connection to the same computer (for files) should go.
    var endpoint: NWEndpoint? { control?.remoteEndpoint }

    private func setThumbnail(_ jpeg: Data) {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
        thumbnail = image
        store.saveThumbnail(deviceID, jpeg)
    }

    private static func jpeg(_ image: CGImage) -> Data? {
        let out = NSMutableData()
        guard let d = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(d, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        return CGImageDestinationFinalize(d) ? out as Data : nil
    }
}
