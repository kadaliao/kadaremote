import AppKit
import KadaClientKit
import KadaCore
import SwiftUI

struct MacSurface: NSViewRepresentable {
    let model: MacDesktop

    func makeNSView(context: Context) -> MacSurfaceView { MacSurfaceView(model: model) }
    func updateNSView(_ view: MacSurfaceView, context: Context) {}
    static func dismantleNSView(_ view: MacSurfaceView, coordinator: ()) { view.shutDown() }
}

/// Shows the picture and forwards mouse, trackpad and keyboard. The system's own
/// pointer takes the shape of the remote one, so it moves without any delay.
final class MacSurfaceView: NSView {
    private let model: MacDesktop
    private let drawnCursor = CALayer()
    private var link: CADisplayLink?
    private var monitor: Any?
    private var tap: KeyTap?
    private var shownCursor: CGImage?
    private var pointer = NSCursor.arrow
    private var modifiersDown: Set<UInt16> = []
    private var hasSized = false

    init(model: MacDesktop) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = .black
        layer?.addSublayer(model.session.surface.layer)
        drawnCursor.zPosition = 1
        layer?.addSublayer(drawnCursor)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(focusChanged), name: NSWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(focusChanged), name: NSWindow.didResignKeyNotification, object: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        window.makeFirstResponder(self)
        window.acceptsMouseMovedEvents = true
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.tabbingMode = .disallowed
        link = displayLink(target: self, selector: #selector(tick))
        link?.add(to: .main, forMode: .common)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self, hasKeyboard, event.window === self.window else { return event }
            return forward(code: event.keyCode, type: event.type, flags: event.modifierFlags) ? nil : event
        }
        focusChanged()
    }

    func shutDown() {
        link?.invalidate()
        link = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        tap = nil
        NotificationCenter.default.removeObserver(self)
    }

    override func layout() {
        super.layout()
        model.areaChanged(bounds)
        place()
    }

    @objc private func tick() { place() }

    private func place() {
        model.syncContentSize()
        let session = model.session, video = session.surface.layer, frame = model.viewport.frame
        if !hasSized, session.stream == .live, model.viewport.content.width > 0 { hasSized = true; fitWindow() }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if video.frame != frame { video.frame = frame; window?.invalidateCursorRects(for: self) }
        if let image = session.cursorImage, let shape = session.cursorShape {
            if image !== shownCursor {
                shownCursor = image
                drawnCursor.contents = image
                pointer = NSCursor(image: NSImage(cgImage: image, size: NSSize(width: shape.width, height: shape.height)), hotSpot: NSPoint(x: shape.hotX, y: shape.hotY))
                window?.invalidateCursorRects(for: self)
            }
            let p = model.viewport.point(at: session.cursorPosition), k = max(0.7, model.viewport.scale)
            drawnCursor.frame = CGRect(x: p.x - shape.hotX * k, y: bounds.height - p.y - (shape.height - shape.hotY) * k, width: shape.width * k, height: shape.height * k)
        }
        // Someone else moves the pointer while this side only watches.
        drawnCursor.isHidden = !session.viewOnly || !session.cursorVisible || session.cursorImage == nil
        CATransaction.commit()
    }

    /// Opens with the shape of the computer's screen instead of black bars.
    private func fitWindow() {
        guard let window, !model.isFitted, !window.styleMask.contains(.fullScreen), let screen = window.screen?.visibleFrame else { return }
        let content = model.viewport.content, extra = window.frame.height - window.contentLayoutRect.height
        let k = min(1, screen.width * 0.86 / content.width, (screen.height * 0.9 - extra) / content.height)
        let size = NSSize(width: content.width * k, height: content.height * k + extra)
        window.setFrame(NSRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2, width: size.width, height: size.height), display: true, animate: true)
    }

    override func resetCursorRects() {
        addCursorRect(model.session.viewOnly ? .zero : model.viewport.frame.intersection(bounds), cursor: pointer)
    }

    // MARK: Mouse

    private func unit(_ e: NSEvent) -> UnitPoint2D {
        let p = convert(e.locationInWindow, from: nil)
        return model.viewport.unit(at: CGPoint(x: p.x, y: bounds.height - p.y))
    }

    private func press(_ b: MouseButton, _ e: NSEvent, _ down: Bool) {
        if down { window?.makeFirstResponder(self) }
        model.session.send(.button(b, down: down, clicks: UInt8(clamping: max(1, e.clickCount)), at: unit(e)))
    }

    override func mouseMoved(with e: NSEvent) { model.session.send(.move(unit(e))) }
    override func mouseDragged(with e: NSEvent) { model.session.send(.move(unit(e))) }
    override func rightMouseDragged(with e: NSEvent) { model.session.send(.move(unit(e))) }
    override func otherMouseDragged(with e: NSEvent) { model.session.send(.move(unit(e))) }
    override func mouseDown(with e: NSEvent) { press(.left, e, true) }
    override func mouseUp(with e: NSEvent) { press(.left, e, false) }
    override func rightMouseDown(with e: NSEvent) { press(.right, e, true) }
    override func rightMouseUp(with e: NSEvent) { press(.right, e, false) }
    override func otherMouseDown(with e: NSEvent) { if e.buttonNumber == 2 { press(.middle, e, true) } }
    override func otherMouseUp(with e: NSEvent) { if e.buttonNumber == 2 { press(.middle, e, false) } }

    override func scrollWheel(with e: NSEvent) {
        // A plain wheel reports lines; about sixteen pixels each.
        let k = e.hasPreciseScrollingDeltas ? 1.0 : 16
        let phase: KadaCore.ScrollPhase = switch (e.phase, e.momentumPhase) {
        case (.began, _), (.mayBegin, _): .began
        case (.changed, _), (.stationary, _): .changed
        case (.ended, _), (.cancelled, _): .ended
        case (_, .began): .momentumBegan
        case (_, .changed): .momentumChanged
        case (_, .ended), (_, .cancelled): .momentumEnded
        default: .none
        }
        model.session.send(.scroll(dx: e.scrollingDeltaX * k, dy: e.scrollingDeltaY * k, phase: phase))
    }

    // MARK: Keyboard

    private var hasKeyboard: Bool { window?.isKeyWindow == true && window?.firstResponder === self && window?.attachedSheet == nil && !model.session.viewOnly }

    @objc private func focusChanged() {
        if hasKeyboard {
            if tap == nil, model.capturesShortcuts {
                tap = KeyTap { [weak self] code, type, flags in
                    guard let self, hasKeyboard else { return false }
                    return forward(code: code, type: type, flags: flags)
                }
            }
        } else {
            tap = nil
            modifiersDown = []
            model.session.send(.releaseAll)
        }
    }

    /// Returns false for the few keys that stay on this Mac.
    private func forward(code: UInt16, type: NSEvent.EventType, flags: NSEvent.ModifierFlags) -> Bool {
        // ⌃⌘F always leaves or enters full screen here.
        if type == .keyDown, code == 0x03, flags.intersection([.command, .control, .option, .shift]) == [.command, .control] { return false }
        guard let usage = KeyMap.usage(macKeyCode: code) else { return false }
        switch type {
        case .keyDown: model.session.send(.key(usage: usage, down: true))
        case .keyUp: model.session.send(.key(usage: usage, down: false))
        case .flagsChanged:
            if usage == 0x39 { model.session.send(.key(usage: usage, down: true), .key(usage: usage, down: false)); return true }
            let down = !modifiersDown.contains(usage)
            if down { modifiersDown.insert(usage) } else { modifiersDown.remove(usage) }
            model.session.send(.key(usage: usage, down: down))
        default: return false
        }
        return true
    }
}

/// Sees keys before the system does, so that ⌘Tab, ⌘Space and the like reach the
/// remote computer. Needs the accessibility permission; without it those few stay local.
@MainActor
final class KeyTap {
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private let handler: (UInt16, NSEvent.EventType, NSEvent.ModifierFlags) -> Bool

    init?(_ handler: @escaping (UInt16, NSEvent.EventType, NSEvent.ModifierFlags) -> Bool) {
        self.handler = handler
        guard AXIsProcessTrusted() else { return nil }
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue | 1 << CGEventType.keyUp.rawValue | 1 << CGEventType.flagsChanged.rawValue)
        port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, context in
            let me = Unmanaged<KeyTap>.fromOpaque(context!).takeUnretainedValue()
            nonisolated(unsafe) let event = event
            let swallow = MainActor.assumeIsolated { me.handle(type, event) }
            return swallow ? nil : Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let port else { return nil }
        source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return false
        }
        guard let kind = NSEvent.EventType(rawValue: UInt(type.rawValue)) else { return false }
        return handler(UInt16(event.getIntegerValueField(.keyboardEventKeycode)), kind, NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue)))
    }

    isolated deinit {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let port { CFMachPortInvalidate(port) }
    }
}
