#if os(macOS)
import AppKit
import ApplicationServices

/// One element under a finger. Paths list the innermost element first.
struct TouchPart: Equatable, Sendable {
    var role: String
    var subrole = ""
    var frame: CGRect
}

/// Decides what a finger means on controls made for a pointer.
enum TouchTargets {
    /// Elements under a position, looking at most this many levels up.
    typealias Probe = (_ at: CGPoint, _ depth: Int) -> [TouchPart]

    /// Small things a finger may miss; a tap beside one goes to it.
    private static let pressable: Set<String> = [
        "AXButton", "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXLink", "AXMenuItem", "AXMenuBarItem",
        "AXTextField", "AXComboBox", "AXIncrementor", "AXDisclosureTriangle", "AXDockItem", "AXColorWell", "AXSwitch",
    ]
    /// Large things that take a tap wherever it lands.
    private static let receptive: Set<String> = ["AXTextArea", "AXCell", "AXRow", "AXSlider", "AXScrollBar", "AXValueIndicator", "AXImage"]
    /// Closing a window by accident is worse than missing the button.
    private static let windowButtons: Set<String> = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"]
    private static let handles: Set<String> = ["AXSlider", "AXValueIndicator", "AXSplitter", "AXHandle", "AXGrowArea"]
    private static let scrollable: Set<String> = ["AXScrollArea", "AXWebArea", "AXTextArea", "AXTable", "AXOutline", "AXList", "AXBrowser"]
    private static let titleHeight = 28.0

    /// Where a tap at `p` should land; `reach` is how far a finger may be off.
    static func tap(at p: CGPoint, reach: Double, probe: Probe) -> CGPoint {
        let path = probe(p, 5)
        guard let hit = path.first, reach > 0 else { return p }
        if path.contains(where: { pressable.contains($0.role) || receptive.contains($0.role) }) { return p }
        // Words may be meant themselves, to put the caret there or select them.
        let limit = hit.role == "AXStaticText" ? reach / 2 : reach
        for radius in [limit / 2, limit] {
            var best: (distance: Double, at: CGPoint)?
            for step in 0..<8 {
                let angle = Double(step) * .pi / 4, q = CGPoint(x: p.x + cos(angle) * radius, y: p.y + sin(angle) * radius)
                guard let part = probe(q, 3).first(where: { pressable.contains($0.role) }) else { continue }
                let frame = part.frame.contains(q) ? part.frame : CGRect(origin: q, size: .zero)
                let edge = nearest(to: p, in: frame, margin: 0), distance = hypot(edge.x - p.x, edge.y - p.y)
                // Nor should the space at the top of a window open the menu bar above it.
                if windowButtons.contains(part.subrole) || part.role == "AXMenuBarItem", distance > 8 { continue }
                if distance < best?.distance ?? .infinity { best = (distance, nearest(to: p, in: frame, margin: 5)) }
            }
            if let best { return best.at }
        }
        return p
    }

    /// Whether a slide starting at `p` takes hold of something instead of scrolling.
    static func grabs(at p: CGPoint, probe: Probe) -> Bool {
        let path = probe(p, 12), near = path.prefix(3)
        // A finger scrolls the content even where the scroll bar is.
        if near.contains(where: { $0.role == "AXScrollBar" }) { return false }
        if near.contains(where: { handles.contains($0.role) }) { return true }
        guard let window = path.first(where: { $0.role == "AXWindow" }), window.subrole != "AXSystemDialog" else { return false }
        let inside = path.prefix { $0.role != "AXWindow" }
        if inside.contains(where: { pressable.contains($0.role) || scrollable.contains($0.role) }) { return false }
        return p.y < window.frame.minY + titleHeight || inside.contains { $0.role == "AXToolbar" }
    }

    /// The closest point at least `margin` inside `frame`, or its middle.
    private static func nearest(to p: CGPoint, in frame: CGRect, margin: Double) -> CGPoint {
        let f = frame.insetBy(dx: min(frame.width / 2, margin), dy: min(frame.height / 2, margin))
        return CGPoint(x: min(max(p.x, f.minX), f.maxX), y: min(max(p.y, f.minY), f.maxY))
    }
}

/// Explains what a finger at a position would do, for `kadactl touch`.
public enum TouchInspector {
    public static func describe(_ p: CGPoint, reach: Double, pid: pid_t?) -> String {
        let elements = ScreenElements(pid: pid), began = DispatchTime.now()
        let to = elements.tap(at: p, reach: reach), tapped = DispatchTime.now()
        let grabs = elements.grabs(at: p), slid = DispatchTime.now()
        func ms(_ a: DispatchTime, _ b: DispatchTime) -> String { String(format: "%.1fms", Double(b.uptimeNanoseconds - a.uptimeNanoseconds) / 1e6) }
        let path = elements.path(at: p, depth: 12).map { $0.subrole.isEmpty ? $0.role : "\($0.role)/\($0.subrole)" }.joined(separator: " < ")
        return "(\(Int(p.x)),\(Int(p.y))) 点到 (\(Int(to.x)),\(Int(to.y))) \(ms(began, tapped))，滑动\(grabs ? "拖动" : "滚动") \(ms(tapped, slid))，输入框 \(elements.tookFocus(at: to) ? "是" : "否")  \(path)"
    }
}

/// Reads the elements on screen through the accessibility interface.
///
/// Never asks about this app's own windows: such questions are answered right on the asking
/// thread, and SwiftUI traps when that isn't the main one.
final class ScreenElements: @unchecked Sendable {
    private let root: AXUIElement
    private let pid: pid_t?
    /// Apps that draw their own text and never say that it can be edited.
    private static let terminals: Set<String> = [
        "com.apple.Terminal", "com.mitchellh.ghostty", "com.googlecode.iterm2", "net.kovidgoyal.kitty",
        "dev.warp.Warp-Stable", "org.alacritty", "com.github.wez.wezterm",
    ]
    private static let editable: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    /// `pid` limits everything to one app.
    init(pid: pid_t? = nil) {
        self.pid = pid
        root = pid.map(AXUIElementCreateApplication) ?? AXUIElementCreateSystemWide()
        // An app that hangs must not hold up the finger.
        AXUIElementSetMessagingTimeout(root, 0.06)
    }

    func tap(at p: CGPoint, reach: Double) -> CGPoint { TouchTargets.tap(at: p, reach: reach, probe: limited()) }
    func grabs(at p: CGPoint) -> Bool { TouchTargets.grabs(at: p, probe: limited()) }

    /// Answers nothing more once the time a tap may take is used up.
    private func limited() -> TouchTargets.Probe {
        let until = DispatchTime.now() + .milliseconds(40)
        return { [self] p, depth in DispatchTime.now() < until ? path(at: p, depth: depth) : [] }
    }

    func path(at p: CGPoint, depth: Int) -> [TouchPart] {
        var asked = root
        if pid == nil {
            switch Self.owner(at: p) {
            case .app(let pid): asked = AXUIElementCreateApplication(pid)
            case .own(let frame): return [TouchPart(role: "AXWindow", frame: frame)]
            case .none: return []
            }
        }
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(asked, Float(p.x), Float(p.y), &found) == .success, var element = found else { return [] }
        var path: [TouchPart] = []
        while path.count < depth, let (part, parent) = read(element) {
            path.append(part)
            guard let parent, part.role != "AXWindow", part.role != "AXApplication" else { break }
            element = parent
        }
        return path
    }

    private enum Owner: Sendable { case app(pid_t), own(CGRect), none }

    /// Who gets a click at `p`. Windows that let clicks through, like the privacy covers, don't count.
    private static func owner(at p: CGPoint) -> Owner {
        onMain {
            let height = CGDisplayBounds(CGMainDisplayID()).height
            let number = NSWindow.windowNumber(at: NSPoint(x: p.x, y: height - p.y), belowWindowWithWindowNumber: 0)
            if let own = NSApp?.window(withWindowNumber: number) {
                return .own(CGRect(x: own.frame.minX, y: height - own.frame.maxY, width: own.frame.width, height: own.frame.height))
            }
            var id = UnsafeRawPointer(bitPattern: number)
            guard id != nil, let list = CFArrayCreate(nil, &id, 1, nil),
                  let window = (CGWindowListCreateDescriptionFromArray(list) as? [[String: Any]])?.first,
                  var pid = window[kCGWindowOwnerPID as String] as? pid_t else { return .none }
            // The menu bar belongs to the window server, what is in it to the app in front.
            if NSRunningApplication(processIdentifier: pid) == nil {
                guard let front = NSWorkspace.shared.frontmostApplication else { return .none }
                pid = front.processIdentifier
            }
            return pid == getpid() ? .none : .app(pid)
        } ?? .none
    }

    /// Whether a text field of this app has the caret and lies under `p`.
    private static func ownFocus(at p: CGPoint) -> Bool {
        onMain {
            guard let window = NSApp?.keyWindow, let text = window.firstResponder as? NSTextView, text.isEditable else { return false }
            let height = CGDisplayBounds(CGMainDisplayID()).height
            // The caret of a text field sits in an editor slightly smaller than the field.
            return window.convertToScreen(text.convert(text.visibleRect, to: nil)).insetBy(dx: -12, dy: -12).contains(CGPoint(x: p.x, y: height - p.y))
        } ?? false
    }

    /// Runs `body` on the main thread. Gives up when that is busy: it must not hold up the
    /// finger, and it may itself be waiting for the queue this is called from.
    private static func onMain<T: Sendable>(_ body: @escaping @MainActor @Sendable () -> T) -> T? {
        if Thread.isMainThread { return MainActor.assumeIsolated(body) }
        let answer = Answer<T>(), done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            answer.value = MainActor.assumeIsolated(body)
            done.signal()
        }
        return done.wait(timeout: .now() + .milliseconds(40)) == .success ? answer.value : nil
    }

    /// Written before the semaphore is signalled, read after.
    private final class Answer<T>: @unchecked Sendable { var value: T? }

    private func read(_ element: AXUIElement) -> (TouchPart, AXUIElement?)? {
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXParentAttribute] as CFArray
        var out: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names, [], &out) == .success, let v = out as? [AnyObject], v.count == 5,
              let role = v[0] as? String else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        if CFGetTypeID(v[2]) == AXValueGetTypeID() { AXValueGetValue(v[2] as! AXValue, .cgPoint, &origin) }
        if CFGetTypeID(v[3]) == AXValueGetTypeID() { AXValueGetValue(v[3] as! AXValue, .cgSize, &size) }
        let parent = CFGetTypeID(v[4]) == AXUIElementGetTypeID() ? (v[4] as! AXUIElement) : nil
        return (TouchPart(role: role, subrole: v[1] as? String ?? "", frame: CGRect(origin: origin, size: size)), parent)
    }

    /// Whether the tap at `p` put the caret into something one can type in.
    func tookFocus(at p: CGPoint) -> Bool {
        let app = pid.map { NSRunningApplication(processIdentifier: $0) } ?? NSWorkspace.shared.frontmostApplication
        if pid == nil, app?.processIdentifier == getpid() { return Self.ownFocus(at: p) }
        if let id = app?.bundleIdentifier, Self.terminals.contains(id) {
            let path = path(at: p, depth: 12)
            return path.contains { $0.role == "AXTextArea" } || (path.last?.role == "AXWindow" && !path.contains { $0.role == "AXButton" } && !grabs(at: p))
        }
        guard let element = focused(root) ?? app.flatMap({ focused(AXUIElementCreateApplication($0.processIdentifier)) }),
              let (part, _) = read(element), Self.editable.contains(part.role), part.frame.insetBy(dx: -6, dy: -6).contains(p) else { return false }
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success && settable.boolValue
    }

    private func focused(_ owner: AXUIElement) -> AXUIElement? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(owner, kAXFocusedUIElementAttribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
}
#endif
