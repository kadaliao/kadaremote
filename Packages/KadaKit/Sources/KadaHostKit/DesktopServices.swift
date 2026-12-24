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
        }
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
