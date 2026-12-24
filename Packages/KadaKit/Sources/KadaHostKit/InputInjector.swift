#if os(macOS)
import AppKit
import Carbon.HIToolbox
import KadaCore

/// Posts the viewer's events into the login session. Used from one queue.
final class InputInjector: @unchecked Sendable {
    private let source = CGEventSource(stateID: .hidSystemState)
    private var down: Set<UInt8> = []
    private var clicks: Int64 = 1
    private var keysDown: Set<UInt16> = []
    private var point = CGPoint.zero
    /// Fractions of a pixel left over from earlier scroll events.
    private var scrollRest = CGPoint.zero
    private let elements = ScreenElements()
    private struct Slide {
        enum Axis { case undecided, horizontal, vertical, free }
        var drags: Bool
        var axis = Axis.undecided
        var travelled = CGPoint.zero
    }
    /// The finger slide in progress, until its momentum has run out.
    private var slide: Slide?
    /// Reports whether a tap ended up in a text field.
    var onTextFocus: (@Sendable (Bool) -> Void)?
    var onGrab: (@Sendable () -> Void)?
    private let focusQueue = DispatchQueue(label: "kada.focus", qos: .userInitiated)
    private let taps = Counter()
    /// Global bounds of the shared display in points.
    var bounds = CGRect.zero

    private static let modifiers: [UInt16: CGEventFlags] = [
        0x3B: .maskControl, 0x3E: .maskControl, 0x38: .maskShift, 0x3C: .maskShift,
        0x3A: .maskAlternate, 0x3D: .maskAlternate, 0x37: .maskCommand, 0x36: .maskCommand,
    ]
    private static let arrows: Set<UInt16> = [0x7B, 0x7C, 0x7D, 0x7E]
    private static let functionKeys: Set<UInt16> = [0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F,
                                                    0x69, 0x6B, 0x71, 0x72, 0x73, 0x74, 0x75, 0x77, 0x79]

    private var flags: CGEventFlags {
        keysDown.reduce(into: CGEventFlags()) { if let f = Self.modifiers[$1] { $0.insert(f) } }
    }

    func handle(_ event: InputEvent) {
        if DryRun.skip("input \(event)") { rehearse(event); return }
        switch event {
        case .move(let p): move(to: global(p))
        case .moveRelative(let dx, let dy):
            let to = CGPoint(x: min(max(point.x + Double(dx), bounds.minX), bounds.maxX - 1),
                             y: min(max(point.y + Double(dy), bounds.minY), bounds.maxY - 1))
            move(to: to, delta: (Int64(dx), Int64(dy)))
        case .button(let button, let isDown, let count, let p): press(button, isDown, count, global(p))
        case .scroll(let dx, let dy, let phase): scroll(dx, dy, phase)
        case .key(let usage, let isDown):
            if let code = KeyMap.macKeyCode(usage: usage) { key(code, isDown) }
        case .text(let text): type(text)
        case .releaseAll: releaseAll()
        case .tap(let p, let count, let reach): tap(global(p), count, reach)
        case .slide(let p): beginSlide(global(p))
        }
    }

    private func rehearse(_ event: InputEvent) {
        switch event {
        case .tap(let p, _, let reach):
            let to = elements.tap(at: global(p), reach: Double(reach))
            _ = DryRun.skip("tap \(global(p)) → \(to)")
            reportFocus(after: to)
        case .slide(let p): _ = DryRun.skip("slide \(global(p)) \(elements.grabs(at: global(p)) ? "拖动" : "滚动")")
        default: break
        }
    }

    // MARK: Fingers

    private func tap(_ p: CGPoint, _ count: UInt8, _ reach: UInt8) {
        let to = elements.tap(at: p, reach: Double(reach))
        press(.left, true, count, to)
        press(.left, false, count, to)
        reportFocus(after: to)
    }

    private func reportFocus(after to: CGPoint) {
        guard let onTextFocus else { return }
        let mine = taps.next()
        // Focus moves once the app has handled the click; slow ones get a second look.
        focusQueue.asyncAfter(deadline: .now() + .milliseconds(120)) { [elements, focusQueue, taps] in
            guard taps.value == mine else { return }
            if Desktop.isLocked || elements.tookFocus(at: to) { onTextFocus(true); return }
            focusQueue.asyncAfter(deadline: .now() + .milliseconds(250)) {
                if taps.value == mine { onTextFocus(elements.tookFocus(at: to)) }
            }
        }
    }

    private func beginSlide(_ p: CGPoint) {
        let drags = elements.grabs(at: p)
        slide = Slide(drags: drags)
        if drags {
            press(.left, true, 1, p)
            onGrab?()
        } else {
            move(to: p)
            wheel(0, 0, .began)
        }
    }

    private func global(_ p: UnitPoint2D) -> CGPoint {
        CGPoint(x: min(bounds.minX + p.x * bounds.width, bounds.maxX - 1), y: min(bounds.minY + p.y * bounds.height, bounds.maxY - 1))
    }

    private func post(_ event: CGEvent?) {
        guard let event else { return }
        event.flags = event.flags.subtracting([.maskCommand, .maskShift, .maskAlternate, .maskControl]).union(flags)
        event.post(tap: .cghidEventTap)
    }

    private func move(to p: CGPoint, delta: (Int64, Int64)? = nil) {
        let type: CGEventType, button: CGMouseButton
        if down.contains(0) { (type, button) = (.leftMouseDragged, .left) }
        else if down.contains(1) { (type, button) = (.rightMouseDragged, .right) }
        else if down.contains(2) { (type, button) = (.otherMouseDragged, .center) }
        else { (type, button) = (.mouseMoved, .left) }
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button)
        e?.setIntegerValueField(.mouseEventDeltaX, value: delta?.0 ?? Int64(p.x - point.x))
        e?.setIntegerValueField(.mouseEventDeltaY, value: delta?.1 ?? Int64(p.y - point.y))
        if type != .mouseMoved { e?.setIntegerValueField(.mouseEventClickState, value: clicks) }
        point = p
        post(e)
    }

    private func press(_ button: MouseButton, _ isDown: Bool, _ count: UInt8, _ p: CGPoint) {
        let type: CGEventType, cg: CGMouseButton
        switch button {
        case .left: (type, cg) = (isDown ? .leftMouseDown : .leftMouseUp, .left)
        case .right: (type, cg) = (isDown ? .rightMouseDown : .rightMouseUp, .right)
        case .middle: (type, cg) = (isDown ? .otherMouseDown : .otherMouseUp, .center)
        }
        // Hover first: some controls ignore a press where the pointer never was.
        if isDown, p != point { move(to: p) }
        if isDown { down.insert(button.rawValue); clicks = Int64(max(1, count)) } else { down.remove(button.rawValue) }
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: cg)
        e?.setIntegerValueField(.mouseEventClickState, value: clicks)
        point = p
        post(e)
    }

    private func scroll(_ dx: Double, _ dy: Double, _ phase: ScrollPhase) {
        if phase == .began || phase == .none { slide = nil }
        guard var s = slide else { wheel(dx, dy, phase); return }
        defer { slide = s }
        if s.drags {
            if phase == .changed {
                move(to: CGPoint(x: min(max(point.x + dx, bounds.minX), bounds.maxX - 1), y: min(max(point.y + dy, bounds.minY), bounds.maxY - 1)))
            } else if phase == .ended {
                press(.left, false, 1, point)
            }
            return
        }
        var (dx, dy) = (dx, dy)
        if s.axis == .undecided, phase == .changed {
            // A finger never slides quite straight; the content should.
            s.travelled.x += dx
            s.travelled.y += dy
            let x = abs(s.travelled.x), y = abs(s.travelled.y)
            guard hypot(x, y) > 4 else { return }
            s.axis = y > x * 1.7 ? .vertical : x > y * 1.7 ? .horizontal : .free
            (dx, dy) = (s.travelled.x, s.travelled.y)
        }
        wheel(s.axis == .vertical ? 0 : dx, s.axis == .horizontal ? 0 : dy, phase)
    }

    private func wheel(_ dx: Double, _ dy: Double, _ phase: ScrollPhase) {
        if phase == .began || phase == .none { scrollRest = .zero }
        let x = (dx + scrollRest.x).rounded(), y = (dy + scrollRest.y).rounded()
        scrollRest = CGPoint(x: dx + scrollRest.x - x, y: dy + scrollRest.y - y)
        let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(y), wheel2: Int32(x), wheel3: 0)
        e?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        // CGScrollPhase (began 1, changed 2, ended 4) and CGMomentumScrollPhase.
        let (scroll, momentum): (Int64, Int64) = switch phase {
        case .none: (0, 0)
        case .began: (1, 0)
        case .changed: (2, 0)
        case .ended: (4, 0)
        case .momentumBegan: (0, 1)
        case .momentumChanged: (0, 2)
        case .momentumEnded: (0, 3)
        }
        e?.setIntegerValueField(.scrollWheelEventScrollPhase, value: scroll)
        e?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        post(e)
    }

    private func key(_ code: UInt16, _ isDown: Bool) {
        if isDown { keysDown.insert(code) } else { keysDown.remove(code) }
        let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: isDown)
        if Self.arrows.contains(code) { e?.flags.insert([.maskNumericPad, .maskSecondaryFn]) }
        if Self.functionKeys.contains(code) { e?.flags.insert(.maskSecondaryFn) }
        post(e)
    }

    private func tap(_ code: UInt16) { key(code, true); key(code, false) }

    /// Types text whatever the keyboard layout. Control characters become key presses.
    private func type(_ text: String) {
        var run: [UniChar] = []
        func flush() {
            guard !run.isEmpty else { return }
            for isDown in [true, false] {
                let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: isDown)
                e?.keyboardSetUnicodeString(stringLength: run.count, unicodeString: run)
                e?.flags = []
                e?.post(tap: .cghidEventTap)
            }
            run = []
        }
        for c in text {
            switch c {
            case "\n", "\r", "\r\n": flush(); tap(0x24)
            case "\t": flush(); tap(0x30)
            default:
                let units = Array(String(c).utf16)
                // One event carries at most 20 UTF-16 units.
                if run.count + units.count > 20 { flush() }
                run += units
                if run.count > 20 { flush() }
            }
        }
        flush()
    }

    func releaseAll() {
        slide = nil
        for code in keysDown { key(code, false) }
        for b in down { if let button = MouseButton(rawValue: b) { press(button, false, 1, point) } }
    }
}

/// Tells a late answer that a newer tap has made it pointless.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.withLock { n } }
    func next() -> Int { lock.withLock { n += 1; return n } }
}

/// While the phone's own keyboard is up, text arrives already composed. A Chinese
/// input source on the Mac would compose it again, so switch to a plain layout
/// and put the user's choice back afterwards.
@MainActor
final class InputSourceGuard {
    private var previous: TISInputSource?

    func activate() {
        guard previous == nil, let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(), !isPlain(current),
              let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() else { return }
        if TISSelectInputSource(ascii) == noErr { previous = current }
    }

    func restore() {
        guard let previous else { return }
        TISSelectInputSource(previous)
        self.previous = nil
    }

    /// What the user has set for "select next input source", or for the previous one.
    static var shortcut: (modifiers: [UInt16], usage: UInt16)? {
        let all = UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys")
        var known = false
        for id in ["61", "60"] {
            guard let entry = all?[id] as? [String: Any] else { continue }
            known = true
            guard entry["enabled"] as? Bool == true, let p = (entry["value"] as? [String: Any])?["parameters"] as? [Int], p.count == 3,
                  let usage = KeyMap.usage(macKeyCode: UInt16(truncatingIfNeeded: p[1])) else { continue }
            let flags = CGEventFlags(rawValue: UInt64(p[2]))
            let keys: [(CGEventFlags, UInt16)] = [(.maskControl, KeyMap.leftControl), (.maskAlternate, KeyMap.leftOption),
                                                  (.maskShift, KeyMap.leftShift), (.maskCommand, KeyMap.leftCommand)]
            return (keys.filter { flags.contains($0.0) }.map(\.1), usage)
        }
        // Never touched: ⌃space.
        return known ? nil : ([KeyMap.leftControl], KeyMap.space)
    }

    static func selectNext() {
        let wanted = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as Any, kTISPropertyInputSourceIsSelectCapable as String: true]
        guard let list = TISCreateInputSourceList(wanted as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource], list.count > 1,
              let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return }
        let i = list.firstIndex { CFEqual($0, current) } ?? -1
        TISSelectInputSource(list[(i + 1) % list.count])
    }

    private func isPlain(_ source: TISInputSource) -> Bool {
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceType) else { return false }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() == kTISTypeKeyboardLayout
    }
}
#endif
