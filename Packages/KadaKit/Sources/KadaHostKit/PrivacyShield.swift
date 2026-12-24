#if os(macOS)
import AppKit
import KadaCore

/// Blacks out the computer's own displays while someone works on it from afar.
/// The covers are left out of the captured picture, and clicks go through them.
@MainActor
final class PrivacyShield {
    static let shared = PrivacyShield()

    private(set) var isUp = false
    private var covers: [NSWindow] = []
    private var holders: [ObjectIdentifier: () -> Void] = [:]
    private var ending: Task<Void, Never>?
    private var monitors: [Any] = []
    private var escapes: [TimeInterval] = []
    private var crashGuard: LockGuard?
    /// The set of covers changed, so running captures must leave out others than before.
    var onChange: (() -> Void)?

    nonisolated private static let lock = NSLock()
    nonisolated(unsafe) private static var _windows: Set<CGWindowID> = []
    /// What captures leave out.
    nonisolated static var windows: Set<CGWindowID> { lock.withLock { _windows } }

    private init() {
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.fit() }
        }
    }

    /// Whether the computer gets locked if this app dies while the covers are up.
    var locksOnCrash = true { didSet { crashGuard?.locks = locksOnCrash } }

    /// `dismissed` runs when someone at the computer takes the covers away.
    func raise(for client: AnyObject, dismissed: @escaping () -> Void) {
        ending?.cancel()
        ending = nil
        holders[ObjectIdentifier(client)] = dismissed
        guard !isUp else { return }
        isUp = true
        if DryRun.log == nil {
            crashGuard = LockGuard(locks: locksOnCrash)
            if crashGuard == nil { trace("没能启动崩溃后锁屏的守护进程") }
        }
        cover()
        watchForEscape()
        trace("隐私屏打开，盖住 \(covers.count) 块显示器")
    }

    /// Takes the covers away once nobody needs them, locking the computer first if asked.
    /// With `grace` they stay up that long, for a viewer whose connection only broke.
    func lower(for client: AnyObject, lock: Bool, grace: Duration? = nil) async {
        guard holders.removeValue(forKey: ObjectIdentifier(client)) != nil, holders.isEmpty else { return }
        guard let grace else { return await end(lock: lock) }
        ending = Task { [weak self] in
            try? await Task.sleep(for: grace)
            if !Task.isCancelled { await self?.end(lock: lock) }
        }
    }

    /// For a viewer who comes back without wanting the covers any more.
    func settle() async {
        guard ending != nil, holders.isEmpty else { return }
        ending?.cancel()
        await end(lock: false)
    }

    private func end(lock: Bool) async {
        ending = nil
        if lock { await Desktop.lock() }
        // Someone may have connected again while the computer was locking.
        guard holders.isEmpty else { return }
        takeDown()
    }

    private func takeDown() {
        isUp = false
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors = []
        for w in covers { w.close() }
        covers = []
        publish()
        crashGuard?.dismiss()
        crashGuard = nil
        trace("隐私屏关闭")
    }

    // MARK: Covers

    /// Keeps the covers on the displays there are now. Existing windows are moved, not
    /// replaced: a capture that is running knows them already.
    func fit() {
        guard isUp else { return }
        let before = Self.windows
        cover()
        if Self.windows != before { onChange?() }
    }

    private func cover() {
        // Nobody can look at a virtual display that nothing mirrors.
        let screens = NSScreen.screens.filter { !DisplayController.shared.isExtension($0.displayID) }
        while covers.count < screens.count { covers.append(Self.makeCover()) }
        while covers.count > screens.count { covers.removeLast().close() }
        for (w, s) in zip(covers, screens) {
            if w.frame != s.frame { w.setFrame(s.frame, display: true) }
            w.orderFrontRegardless()
        }
        publish()
    }

    private func publish() {
        let ids = Set(covers.map { CGWindowID($0.windowNumber) })
        Self.lock.withLock { Self._windows = ids }
    }

    private static func makeCover() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        w.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        w.backgroundColor = .black
        w.isOpaque = false
        // Apps behind an opaque window stop drawing, and the viewer would see a frozen
        // picture. This little transparency can't be seen but keeps them going.
        w.alphaValue = 0.999
        w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        w.animationBehavior = .none
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let title = NSTextField(labelWithString: "这台 Mac 正在被远程使用"), hint = NSTextField(labelWithString: "连按三下 Esc，锁定电脑并结束隐私屏")
        title.font = .systemFont(ofSize: 22, weight: .medium)
        title.textColor = NSColor(white: 0.62, alpha: 1)
        hint.font = .systemFont(ofSize: 13)
        hint.textColor = NSColor(white: 0.4, alpha: 1)
        let stack = NSStackView(views: [title, hint])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        w.contentView = content
        content.addSubview(stack)
        NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo: content.centerXAnchor), stack.centerYAnchor.constraint(equalTo: content.centerYAnchor)])
        return w
    }

    // MARK: Way out for whoever sits at the computer

    private func watchForEscape() {
        escapes = []
        let seen: (NSEvent) -> Void = { [weak self] event in
            // Keys typed from afar are posted by this process, real ones by none.
            guard event.keyCode == 53, !event.isARepeat, event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) == 0 else { return }
            MainActor.assumeIsolated { self?.escaped(at: event.timestamp) }
        }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: seen) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { seen($0); return $0 }) { monitors.append(m) }
    }

    private func escaped(at time: TimeInterval) {
        escapes = escapes.filter { time - $0 < 1.5 } + [time]
        guard escapes.count >= 3 else { return }
        escapes = []
        let told = Array(holders.values)
        holders = [:]
        Task {
            // Locked first, so that nothing shows to whoever pressed the keys.
            await end(lock: true)
            for tell in told { tell() }
        }
    }
}

private extension NSScreen {
    var displayID: CGDirectDisplayID { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0 }
}
#endif
