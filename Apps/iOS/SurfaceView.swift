import KadaClientKit
import KadaCore
import SwiftUI
import UIKit

struct Surface: UIViewRepresentable {
    let model: DesktopModel

    func makeUIView(context: Context) -> SurfaceView { SurfaceView(model: model) }
    func updateUIView(_ view: SurfaceView, context: Context) { view.keyInput.show(model.keyboard == .text) }
    static func dismantleUIView(_ view: SurfaceView, coordinator: ()) { view.shutDown() }
}

/// Shows the picture and the pointer and turns fingers, mouse, trackpad and
/// hardware keys into input.
final class SurfaceView: UIView {
    private let model: DesktopModel
    private let cursor = CALayer()
    /// Stays under a finger that holds or drags.
    private let ring = CAShapeLayer()
    private var finger = CGPoint.zero
    private var link: CADisplayLink?
    private var lastTick: CFTimeInterval = 0
    private var ids: [ObjectIdentifier: Int] = [:]
    private var nextID = 0
    /// This touch only stopped a coasting scroll; its tap is not a click.
    private var swallowed: Set<ObjectIdentifier> = []
    private var pointerButtons: [ObjectIdentifier: MouseButton] = [:]
    private var lastPointerClick: (time: TimeInterval, at: CGPoint, count: UInt8) = (0, .zero, 0)
    private var shownCursor: CGImage?
    let keyInput: KeyInputView

    init(model: DesktopModel) {
        self.model = model
        keyInput = KeyInputView(model: model)
        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        layer.addSublayer(model.session.surface.layer)
        cursor.zPosition = 1
        layer.addSublayer(cursor)
        ring.path = CGPath(ellipseIn: CGRect(x: -38, y: -38, width: 76, height: 76), transform: nil)
        ring.fillColor = UIColor.white.withAlphaComponent(0.12).cgColor
        ring.strokeColor = UIColor.white.withAlphaComponent(0.85).cgColor
        ring.lineWidth = 2
        ring.shadowOpacity = 0.5
        ring.shadowRadius = 3
        ring.shadowOffset = .zero
        ring.zPosition = 2
        ring.opacity = 0
        layer.addSublayer(ring)
        model.onMark = { [weak self] in self?.mark($0) }
        addSubview(keyInput)
        keyInput.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        keyInput.alpha = 0.011
        keyInput.isUserInteractionEnabled = false

        // Mouse or trackpad: hovering moves the pointer, wheels scroll.
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered)))
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(wheeled))
        wheel.allowedScrollTypesMask = .all
        wheel.allowedTouchTypes = []
        addGestureRecognizer(wheel)
        addInteraction(UIPointerInteraction(delegate: self))

        let link = CADisplayLink(target: Proxy(self), selector: #selector(Proxy.tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
        model.pip.prepare(model.session.surface.layer)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardMoved), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func shutDown() {
        link?.invalidate()
        link = nil
        NotificationCenter.default.removeObserver(self)
        keyInput.resignFirstResponder()
    }

    /// The display link keeps its target alive, so it must not be the view itself.
    private final class Proxy: NSObject {
        weak var view: SurfaceView?
        init(_ view: SurfaceView) { self.view = view }
        @MainActor @objc func tick(_ link: CADisplayLink) { view?.tick(link) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // For a moment after the keyboard closes, SwiftUI squeezes this view into the space
        // above it. Its window is the measure, or the computer's screen would be resized.
        guard let window, abs(bounds.width - window.bounds.width) < 1, abs(bounds.height - window.bounds.height) < 1 else { return }
        let safe = window.safeAreaInsets
        // Keep clear of the camera cutout, which ends a little above the safe area on an
        // upright phone. The home indicator may overlap the picture.
        let landscape = bounds.width > bounds.height, cutout = max(safe.top, safe.left)
        model.areaChanged(bounds.inset(by: UIEdgeInsets(top: landscape ? 0 : max(0, safe.top - 8), left: safe.left, bottom: 0, right: safe.right)),
                          lying: CGSize(width: max(bounds.width, bounds.height) - 2 * cutout, height: min(bounds.width, bounds.height)))
        placeLayers()
    }

    private func tick(_ link: CADisplayLink) {
        let now = link.timestamp, dt = lastTick == 0 ? 0 : min(0.05, now - lastTick)
        lastTick = now
        if let due = model.interpreter.deadline, ProcessInfo.processInfo.systemUptime >= due {
            model.perform(model.interpreter.tick(now: ProcessInfo.processInfo.systemUptime))
        }
        model.step(dt)
        placeLayers()
    }

    private func placeLayers() {
        model.syncContentSize()
        let session = model.session, video = session.surface.layer, frame = model.viewport.frame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if video.frame != frame { video.frame = frame }
        if let image = session.cursorImage, let shape = session.cursorShape, session.videoSize != .zero {
            if image !== shownCursor {
                shownCursor = image
                cursor.contents = image
                cursor.minificationFilter = .trilinear
            }
            // On a phone a pointer drawn to scale would be a speck.
            let scale = max(model.viewport.scale, 0.8)
            let p = model.viewport.point(at: session.cursorPosition)
            let to = CGRect(x: p.x - shape.hotX * scale, y: p.y - shape.hotY * scale, width: shape.width * scale, height: shape.height * scale)
            if cursor.frame != to { cursor.frame = to }
            cursor.isHidden = !session.cursorVisible || !model.showsPointer
        } else {
            cursor.isHidden = true
        }
        CATransaction.commit()
    }

    /// Shows that a touch was taken, before the picture can.
    private func mark(_ mark: TouchMark) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        switch mark {
        case .tap(let p):
            let dot = CAShapeLayer()
            dot.path = CGPath(ellipseIn: CGRect(x: -16, y: -16, width: 32, height: 32), transform: nil)
            dot.fillColor = UIColor.white.withAlphaComponent(0.45).cgColor
            dot.strokeColor = UIColor.black.withAlphaComponent(0.25).cgColor
            dot.lineWidth = 1
            dot.zPosition = 2
            dot.position = p
            dot.opacity = 0
            layer.addSublayer(dot)
            let grow = CABasicAnimation(keyPath: "transform.scale"), fade = CABasicAnimation(keyPath: "opacity"), both = CAAnimationGroup()
            (grow.fromValue, grow.toValue, fade.fromValue, fade.toValue) = (0.5, 1.25, 1, 0)
            both.animations = [grow, fade]
            both.duration = 0.28
            both.timingFunction = CAMediaTimingFunction(name: .easeOut)
            dot.add(both, forKey: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { dot.removeFromSuperlayer() }
        case .hold:
            ring.position = finger
            ring.opacity = 1
        case .lift: ring.opacity = 0
        }
    }

    // MARK: Fingers and mouse buttons

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if model.panelOpen { model.panelOpen = false }
        for t in touches {
            let key = ObjectIdentifier(t)
            if t.type == .indirectPointer { model.usesPointerDevice = true; pressPointer(t, event); continue }
            model.usesPointerDevice = false
            if event?.allTouches?.count == 1 { finger = t.location(in: self) }
            if model.isCoasting { model.stopMomentum(); swallowed.insert(key); continue }
            nextID += 1
            ids[key] = nextID
            model.perform(model.interpreter.began(nextID, at: t.location(in: self), now: t.timestamp))
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        var moves: [(id: Int, to: CGPoint)] = [], time: TimeInterval = 0
        for t in touches {
            let key = ObjectIdentifier(t)
            if t.type == .indirectPointer { model.session.send(.move(model.viewport.unit(at: t.location(in: self)))); continue }
            if swallowed.remove(key) != nil {
                // It turned into a new gesture after all.
                nextID += 1
                ids[key] = nextID
                model.perform(model.interpreter.began(nextID, at: t.previousLocation(in: self), now: t.timestamp))
            }
            if let id = ids[key] { moves.append((id, t.location(in: self))); time = t.timestamp }
        }
        if let first = moves.min(by: { $0.id < $1.id }), ring.opacity > 0 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ring.position = first.to
            CATransaction.commit()
        }
        if !moves.isEmpty { model.perform(model.interpreter.moved(moves, now: time)) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            let key = ObjectIdentifier(t)
            swallowed.remove(key)
            if let button = pointerButtons.removeValue(forKey: key) {
                model.session.send(.button(button, down: false, clicks: lastPointerClick.count, at: model.viewport.unit(at: t.location(in: self))))
            }
            if let id = ids.removeValue(forKey: key) { model.perform(model.interpreter.ended(id, now: t.timestamp)) }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches { ids[ObjectIdentifier(t)] = nil; swallowed.remove(ObjectIdentifier(t)) }
        for b in pointerButtons.values { model.hold(b, false) }
        pointerButtons = [:]
        mark(.lift)
        model.perform(model.interpreter.cancelled())
    }

    private func pressPointer(_ t: UITouch, _ event: UIEvent?) {
        let button: MouseButton = event?.buttonMask.contains(.secondary) == true ? .right : .left, p = t.location(in: self)
        let again = t.timestamp - lastPointerClick.time < 0.4 && hypot(p.x - lastPointerClick.at.x, p.y - lastPointerClick.at.y) < 6
        lastPointerClick = (t.timestamp, p, again ? min(3, lastPointerClick.count + 1) : 1)
        pointerButtons[ObjectIdentifier(t)] = button
        model.session.send(.button(button, down: true, clicks: lastPointerClick.count, at: model.viewport.unit(at: p)))
    }

    @objc private func hovered(_ g: UIHoverGestureRecognizer) {
        if g.state == .began || g.state == .changed { model.usesPointerDevice = true; model.session.send(.move(model.viewport.unit(at: g.location(in: self)))) }
    }

    @objc private func wheeled(_ g: UIPanGestureRecognizer) {
        let d = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        switch g.state {
        case .began: model.perform([.scrollBegan(at: nil), .scroll(by: d)])
        case .changed: model.perform([.scroll(by: d)])
        case .ended, .cancelled: model.perform([.scrollEnded(velocity: g.velocity(in: self))])
        default: break
        }
    }

    // MARK: Hardware keyboard

    override var canBecomeFirstResponder: Bool { true }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { becomeFirstResponder() }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) { if !forward(presses, down: true) { super.pressesBegan(presses, with: event) } }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) { if !forward(presses, down: false) { super.pressesEnded(presses, with: event) } }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { _ = forward(presses, down: false) }

    private func forward(_ presses: Set<UIPress>, down: Bool) -> Bool {
        let keys = presses.compactMap(\.key)
        for k in keys { model.session.send(.key(usage: UInt16(k.keyCode.rawValue), down: down)) }
        return !keys.isEmpty
    }

    @objc private func keyboardMoved(_ n: Notification) {
        // The keyboards drawn by this app report their own size.
        guard model.keyboard == nil || model.keyboard == .text else { return }
        guard let window, let end = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        let covered = max(0, bounds.maxY - convert(window.convert(end, from: nil), from: window).minY)
        model.keyboardCovers(keyInput.isFirstResponder ? covered : 0)
    }
}

extension SurfaceView: UIPointerInteractionDelegate {
    /// The computer's own pointer is drawn instead.
    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? { .hidden() }
}
