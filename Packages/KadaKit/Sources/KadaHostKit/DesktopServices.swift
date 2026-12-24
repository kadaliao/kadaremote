#if os(macOS)
import AppKit
import CryptoKit
import IOKit.pwr_mgt
import KadaCore

/// Watches the pointer: position for every move, picture when it changes.
@MainActor
final class CursorMonitor {
    var onPosition: ((CGPoint) -> Void)?
    var onShape: ((CursorShape, Data) -> Void)?
    private var timer: Timer?
    private var last = CGPoint(x: -1, y: -1)
    private var ticks = 0
    private var shapeHash: SHA256.Digest?

    func start() {
        stop()
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        timer.tolerance = 0.002
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        shapeHash = nil
        last = CGPoint(x: -1, y: -1)
    }

    private func tick() {
        ticks &+= 1
        if let p = CGEvent(source: nil)?.location, p != last {
            last = p
            onPosition?(p)
        }
        if ticks % 4 == 0 { checkShape() }
    }

    private func checkShape() {
        guard let cursor = NSCursor.currentSystem else { return }
        let image = cursor.image, size = image.size
        guard size.width > 0, size.height > 0, size.width <= 256,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        guard let pixels = rep.bitmapData else { return }
        let hash = SHA256.hash(data: UnsafeRawBufferPointer(start: pixels, count: rep.bytesPerRow * rep.pixelsHigh))
        guard hash != shapeHash, let png = rep.representation(using: .png, properties: [:]) else { return }
        shapeHash = hash
        let hot = cursor.hotSpot
        onShape?(CursorShape(width: size.width, height: size.height, hotX: hot.x, hotY: hot.y), png)
    }
}

/// Mirrors the Mac's clipboard to the viewer and back.
@MainActor
public final class ClipboardMonitor {
    public init() {}
    public var onChange: ((ClipboardKind, Data) -> Void)?
    private let board = NSPasteboard.general
    private var seen = 0
    private var timer: Timer?
    static let maxBytes = 8 << 20

    public func start() {
        seen = board.changeCount
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.check() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func check() {
        guard board.changeCount != seen else { return }
        seen = board.changeCount
        let types = Set((board.types ?? []).map(\.rawValue))
        // Password managers mark what must not be copied around.
        guard types.isDisjoint(with: ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"]) else { return }
        if let text = board.string(forType: .string), !text.isEmpty, text.utf8.count <= Self.maxBytes {
            onChange?(.text, Data(text.utf8))
        } else if let raw = board.data(forType: .png) ?? board.data(forType: .tiff).flatMap({ NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }),
                  raw.count <= Self.maxBytes {
            onChange?(.png, raw)
        }
    }

    public func set(_ kind: ClipboardKind, _ data: Data) {
        board.clearContents()
        switch kind {
        case .text: board.setString(String(decoding: data, as: UTF8.self), forType: .string)
        case .png: board.setData(data, forType: .png)
        }
        seen = board.changeCount
    }
}

@MainActor
enum Desktop {
    /// Dock apps first, then other running apps.
    static func apps() -> [AppInfo] {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let runningIDs = Set(running.compactMap(\.bundleIdentifier))
        var urls: [(String, URL)] = [("com.apple.finder", URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"))]
        let dock = UserDefaults(suiteName: "com.apple.dock")?.array(forKey: "persistent-apps") as? [[String: Any]] ?? []
        for item in dock {
            guard let tile = item["tile-data"] as? [String: Any], let id = tile["bundle-identifier"] as? String,
                  let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { continue }
            urls.append((id, url))
        }
        for app in running { if let id = app.bundleIdentifier, let url = app.bundleURL { urls.append((id, url)) } }
        var seen: Set<String> = []
        return urls.filter { seen.insert($0.0).inserted }.prefix(48).map { id, url in
            let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            return AppInfo(id: id, name: name, running: runningIDs.contains(id), icon: icon(url))
        }
    }

    private static func icon(_ url: URL) -> Data {
        let image = NSWorkspace.shared.icon(forFile: url.path)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 128, pixelsHigh: 128, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return Data() }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: 128, height: 128))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:]) ?? Data()
    }

    static func launch(_ bundleID: String) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    static func perform(_ action: SystemAction, with injector: (InputEvent) -> Void) {
        if DryRun.skip("action \(action)") { return }
        func chord(_ modifiers: [UInt16], _ usage: UInt16) {
            for m in modifiers { injector(.key(usage: m, down: true)) }
            injector(.key(usage: usage, down: true))
            injector(.key(usage: usage, down: false))
            for m in modifiers.reversed() { injector(.key(usage: m, down: false)) }
        }
        func missionControl(_ argument: String?) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            if let argument { configuration.arguments = [argument] }
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Mission Control.app"), configuration: configuration)
        }
        switch action {
        // Opened as an app these work even if the user changed the shortcuts.
        case .missionControl: missionControl(nil)
        case .showDesktop: missionControl("1")
        case .appWindows: missionControl("2")
        case .launchpad:
            for path in ["/System/Applications/Apps.app", "/System/Applications/Launchpad.app"] where FileManager.default.fileExists(atPath: path) {
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
                break
            }
        case .spotlight: chord([KeyMap.leftCommand], KeyMap.space)
        case .lockScreen: chord([KeyMap.leftControl, KeyMap.leftCommand], 0x14)
        case .spaceLeft: chord([KeyMap.leftControl], KeyMap.left)
        case .spaceRight: chord([KeyMap.leftControl], KeyMap.right)
        case .volumeUp: mediaKey(0)
        case .volumeDown: mediaKey(1)
        case .mute: mediaKey(7)
        case .playPause: mediaKey(16)
        case .wakeDisplay: Power.wakeDisplay()
        case .switchInputSource:
            guard let keys = InputSourceGuard.shortcut else { InputSourceGuard.selectNext(); break }
            chord(keys.modifiers, keys.usage)
        case .bringWindow: break // Needs to know the display; see `bringWindow(to:)`.
        }
    }

    /// Moves the frontmost app's window to `display`. False when it has none that can be moved.
    static func bringWindow(to display: CGDirectDisplayID) -> Bool {
        if DryRun.skip("bringWindow \(display)") { return true }
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.5)
        func get(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, name as CFString, &value) == .success ? value : nil
        }
        let focused = get(element, "AXFocusedWindow") ?? (get(element, "AXWindows") as? [AXUIElement])?.first
        guard let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        let window = focused as! AXUIElement
        var at = CGPoint.zero, size = CGSize.zero
        guard let p = get(window, "AXPosition"), let s = get(window, "AXSize"),
              AXValueGetValue(p as! AXValue, .cgPoint, &at), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return false }
        let area = CGDisplayBounds(display)
        if area.contains(CGPoint(x: at.x + size.width / 2, y: at.y + size.height / 2)) { return true }
        let menuBar = 30.0
        size = CGSize(width: min(size.width, area.width), height: min(size.height, area.height - menuBar))
        at = CGPoint(x: area.midX - size.width / 2, y: area.minY + menuBar + (area.height - menuBar - size.height) / 2)
        // Moved first: a window may only be as large as the display it is on.
        for _ in 0..<2 {
            guard let v = AXValueCreate(.cgPoint, &at), AXUIElementSetAttributeValue(window, "AXPosition" as CFString, v) == .success else { return false }
            if let v = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(window, "AXSize" as CFString, v) }
        }
        return true
    }

    /// Locks the computer and waits until it is.
    static func lock() async {
        guard !isLocked, !DryRun.skip("lock") else { return }
        typealias Lock = @convention(c) () -> Int32
        let login = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_NOW)
        if let f = login.flatMap({ dlsym($0, "SACLockScreenImmediate") }) { _ = unsafeBitCast(f, to: Lock.self)() }
        for _ in 0..<12 where !isLocked { try? await Task.sleep(for: .milliseconds(100)) }
        if isLocked { return }
        // The same as pressing ⌃⌘Q.
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: 0x0C, keyDown: down)
            e?.flags = [.maskCommand, .maskControl]
            e?.post(tap: .cghidEventTap)
        }
        for _ in 0..<20 where !isLocked { try? await Task.sleep(for: .milliseconds(100)) }
        if !isLocked { trace("电脑没有锁上") }
    }

    /// Volume and playback keys travel as system-defined events, not key codes.
    private static func mediaKey(_ key: Int) {
        for down in [true, false] {
            let state = down ? 0xA : 0xB
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: .init(rawValue: UInt(state << 8)), timestamp: 0,
                               windowNumber: 0, context: nil, subtype: 8, data1: key << 16 | state << 8, data2: -1)?
                .cgEvent?.post(tap: .cghidEventTap)
        }
    }

    nonisolated static var isLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
}

/// Keeps the display on while someone is watching.
final class Power: @unchecked Sendable {
    private var assertion: IOPMAssertionID = 0

    static func wakeDisplay() {
        var id: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity("KadaRemote" as CFString, kIOPMUserActiveRemote, &id)
    }

    init() {
        Self.wakeDisplay()
        IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                    "KadaRemote 正在远程控制" as CFString, &assertion)
    }

    deinit { IOPMAssertionRelease(assertion) }
}
#endif
