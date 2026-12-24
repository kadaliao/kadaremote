import AVKit
import KadaClientKit
import KadaCore
import OSLog
import SwiftUI

/// What the finger is doing, for the marks drawn under it.
enum TouchMark { case tap(CGPoint), hold, lift }

/// A key that stays down for the next one: tap to arm, tap again to lock.
enum StickyState { case off, armed, locked }

/// State and behaviour of the open desktop, shared by the touch surface, the
/// floating ball, the control panel and the keyboards.
@MainActor
@Observable
final class DesktopModel {
    enum KeyboardTab: String, CaseIterable, Identifiable {
        case text = "输入法", shortcuts = "快捷键", full = "电脑键盘"
        var id: String { rawValue }
    }

    let session: RemoteSession
    let isPhone = UIDevice.current.userInterfaceIdiom == .phone

    var pointerMode: PointerMode {
        didSet { UserDefaults.standard.set(pointerMode.rawValue, forKey: "touchMode"); interpreter.settings.mode = pointerMode }
    }
    /// The keyboard comes and goes with the text field that was tapped.
    var keyboardFollowsTaps: Bool { didSet { UserDefaults.standard.set(keyboardFollowsTaps, forKey: "keyboardFollowsTaps") } }
    var pointerSpeed: Double {
        didSet { UserDefaults.standard.set(pointerSpeed, forKey: "pointerSpeed"); interpreter.settings.speed = pointerSpeed }
    }
    var showsMouseButtons: Bool { didSet { UserDefaults.standard.set(showsMouseButtons, forKey: "showsMouseButtons") } }
    var syncsClipboard: Bool { didSet { UserDefaults.standard.set(syncsClipboard, forKey: "syncsClipboard") } }

    var panelOpen = false
    var keyboard: KeyboardTab?
    var filesOpen = false
    /// Letters the input method has not committed yet.
    var composing = ""
    private(set) var sticky: [UInt16: StickyState] = [:]
    private(set) var toast: String?
    private(set) var isFitted = false

    @ObservationIgnored var viewport = Viewport()
    @ObservationIgnored var interpreter = TouchInterpreter()
    @ObservationIgnored private var momentum: Momentum?
    /// One finger pushing what is under it: first the enlarged picture, and past
    /// its edge the content itself.
    private struct Push {
        var at: CGPoint
        /// The computer has been told; the content moves.
        var opened = false
        var spill = CGPoint.zero
    }
    @ObservationIgnored private var push: Push?
    /// What is coasting: the content on the computer, or only the picture here.
    @ObservationIgnored private var coastScrolls = false
    @ObservationIgnored private var openedByTap = false
    @ObservationIgnored private var leaving = false
    /// The current slide drags something; see `grabbed`.
    @ObservationIgnored private var grab = false
    @ObservationIgnored var onMark: ((TouchMark) -> Void)?
    /// A mouse or trackpad is attached and was used last, so its pointer is shown.
    @ObservationIgnored var usesPointerDevice = false
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var refit: Task<Void, Never>?
    /// The fitted screen asked for last.
    @ObservationIgnored private var fitted = DisplaySelection.main
    /// Asked to lie down on opening and not there yet.
    @ObservationIgnored private var turning = false
    @ObservationIgnored private var started = false
    @ObservationIgnored private let viewOnly: Bool
    @ObservationIgnored private let impact = UIImpactFeedbackGenerator(style: .medium)
    @ObservationIgnored let pip = PictureInPicture()

    init(session: RemoteSession, viewOnly: Bool) {
        self.session = session
        self.viewOnly = viewOnly
        let d = UserDefaults.standard
        d.register(defaults: ["pointerSpeed": 1.0, "syncsClipboard": true, "keyboardFollowsTaps": true])
        pointerMode = d.string(forKey: "touchMode").flatMap(PointerMode.init) ?? .touch
        keyboardFollowsTaps = d.bool(forKey: "keyboardFollowsTaps")
        pointerSpeed = d.double(forKey: "pointerSpeed")
        showsMouseButtons = d.bool(forKey: "showsMouseButtons")
        syncsClipboard = d.bool(forKey: "syncsClipboard")
        interpreter.settings.mode = pointerMode
        interpreter.settings.speed = pointerSpeed
        session.onClipboard = { [weak self] kind, data in self?.received(kind, data) }
        session.onTextFocus = { [weak self] on in self?.textFocus(on) }
        session.onSlideGrabbed = { [weak self] in self?.grabbed() }
    }

    // MARK: Session

    /// Computer screens are wide. Whoever turned the phone upright last time gets that again.
    var opensInLandscape: Bool { isPhone && !UserDefaults.standard.bool(forKey: "desktopPortrait") }

    /// Called with the picture area on first layout, on rotation and on window resizing.
    /// `turned` is the area this phone will have once it lies on its side.
    func areaChanged(_ area: CGRect, turned: CGSize) {
        guard area.width > 50, area.height > 50, !leaving, area != viewport.area else { return }
        viewport.area = area
        let portrait = area.height > area.width
        if !started {
            started = true
            isFitted = !viewOnly && session.preferences.fits(phone: isPhone) && session.info?.canCreateDisplay != false
            // The computer changes its screen while the phone is still turning.
            turning = opensInLandscape && portrait
            fitted = selection(for: turning ? turned : area.size)
            session.enterDesktop(viewOnly: viewOnly, selection: isFitted ? fitted : .main)
        } else if turning, portrait {
            // Still on its way.
        } else if isFitted {
            turning = false
            if isPhone { UserDefaults.standard.set(portrait, forKey: "desktopPortrait") }
            // Wait for the rotation to finish: every step would resize the computer's screen.
            refit?.cancel()
            refit = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard let self, !Task.isCancelled, isFitted else { return }
                showFitted()
            }
        }
    }

    private func selection(for size: CGSize) -> DisplaySelection { session.preferences.fittedText.selection(for: size, phone: isPhone) }

    private func showFitted() {
        let new = selection(for: viewport.area.size)
        guard new != fitted else { return }
        fitted = new
        session.show(new)
    }

    func setFitted(_ on: Bool) {
        isFitted = on
        session.change { $0.fit = on }
        fitted = .main
        if on { showFitted() } else { session.show(.main) }
        if !on, isPhone { Orientation.request(.landscape) }
    }

    func setFittedText(_ size: FittedText) {
        session.change { $0.fittedText = size }
        if isFitted { showFitted() }
    }

    func show(_ display: DisplayInfo) {
        if display.isVirtual { return }
        if isFitted { isFitted = false; session.change { $0.fit = false } }
        session.show(.physical(display.id))
    }

    /// The computer could not make a fitted screen and shows its own.
    func checkFitted() {
        guard isFitted, let shown = session.displays.first(where: { $0.id == session.currentDisplay }), !shown.isVirtual else { return }
        isFitted = false
        say("这台电脑没能换成适合手机的屏幕，先显示原来的桌面")
    }

    func leave() {
        leaving = true
        refit?.cancel()
        pip.stop()
        session.leaveDesktop()
        if isPhone { Orientation.request(.portrait) }
    }

    func say(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            if !Task.isCancelled { self?.toast = nil }
        }
    }

    // MARK: Clipboard

    private func received(_ kind: ClipboardKind, _ data: Data) {
        guard syncsClipboard else { return }
        switch kind {
        case .text: UIPasteboard.general.string = String(decoding: data, as: UTF8.self)
        case .png: UIPasteboard.general.image = UIImage(data: data)
        }
        say("已同步电脑剪贴板")
    }

    /// Puts something from this device on the computer's clipboard and pastes it.
    func paste(_ kind: ClipboardKind, _ data: Data) {
        session.sendClipboard(kind, data)
        Task {
            // Input and clipboard travel separately; let the clipboard arrive first.
            try? await Task.sleep(for: .milliseconds(150 + 2 * session.stats.rtt))
            session.chord([KeyMap.leftCommand], 0x19)
        }
        panelOpen = false
    }

    // MARK: Keys

    func cycle(_ key: UInt16) {
        sticky[key] = switch sticky[key] ?? .off {
        case .off: .armed
        case .armed: .locked
        case .locked: .off
        }
    }

    private var held: [UInt16] { sticky.filter { $0.value != .off }.keys.sorted() }

    private func releaseArmed() { for (k, v) in sticky where v == .armed { sticky[k] = .off } }

    /// A key press with whatever modifiers are armed.
    func press(_ usage: UInt16, shift: Bool = false) {
        var modifiers = held
        if shift, !modifiers.contains(KeyMap.leftShift) { modifiers.append(KeyMap.leftShift) }
        session.chord(modifiers, usage)
        releaseArmed()
    }

    /// Text the input method committed. With ⌘ or ⌃ armed it is a shortcut, not text.
    func commit(_ text: String) {
        if !held.isEmpty, text.count == 1, let c = text.first, let stroke = KeyMap.stroke(for: c) {
            press(stroke.usage, shift: stroke.shift)
        } else {
            session.type(text)
        }
        revealPointer()
    }

    func openKeyboard(_ tab: KeyboardTab?) {
        openedByTap = false
        guard keyboard != tab else { return }
        if (keyboard == .text) != (tab == .text) { session.setSoftKeyboard(tab == .text) }
        keyboard = tab
        if tab == nil { sticky = [:]; composing = "" }
        panelOpen = false
    }

    private func textFocus(_ on: Bool) {
        guard pointerMode == .touch, keyboardFollowsTaps else { return }
        if on, keyboard == nil, !panelOpen {
            openKeyboard(.text)
            openedByTap = true
        } else if !on, openedByTap {
            openKeyboard(nil)
        }
    }

    func keyboardCovers(_ height: CGFloat) {
        viewport.covered = height
        if height > 0 { revealPointer() }
    }

    private func revealPointer() { viewport.reveal(session.cursorPosition, margin: 56) }

    // MARK: Touch

    private func withModifiers(_ events: [InputEvent]) {
        let keys = held
        session.send(keys.map { .key(usage: $0, down: true) } + events + keys.reversed().map { .key(usage: $0, down: false) })
        releaseArmed()
    }

    private func unit(_ p: CGPoint?) -> UnitPoint2D { p.map(viewport.unit(at:)) ?? session.cursorPosition }

    func click(_ button: MouseButton, at p: UnitPoint2D, count: UInt8 = 1) {
        withModifiers([.button(button, down: true, clicks: count, at: p), .button(button, down: false, clicks: count, at: p)])
    }

    func hold(_ button: MouseButton, _ down: Bool) { session.send(.button(button, down: down, clicks: 1, at: session.cursorPosition)) }

    func perform(_ actions: [TouchAction]) {
        for action in actions { perform(action) }
    }

    /// How far a tap may miss, in the computer's points.
    private var reach: UInt8 { UInt8(min(max(16 / viewport.scale, 8), 30)) }

    private func tap(_ p: CGPoint, count: Int) {
        onMark?(.tap(p))
        let at = viewport.unit(at: p)
        if session.info?.touch == true {
            withModifiers([.tap(at, clicks: UInt8(count), reach: reach)])
        } else {
            click(.left, at: at, count: UInt8(count))
        }
    }

    var showsPointer: Bool { pointerMode == .pointer || usesPointerDevice }

    private func perform(_ action: TouchAction) {
        switch action {
        case .click(let at?, let count) where pointerMode == .touch: tap(at, count: count)
        case .click(let at, let count): click(.left, at: unit(at), count: UInt8(count))
        case .rightClick(let at):
            impact.impactOccurred(intensity: 0.6)
            onMark?(.lift)
            click(.right, at: unit(at))
        case .press(let at):
            session.send(.button(.left, down: true, clicks: 1, at: unit(at)))
        case .drag(let to): session.send(.move(viewport.unit(at: to)))
        case .release:
            onMark?(.lift)
            session.send(.button(.left, down: false, clicks: 1, at: session.cursorPosition))
        case .movePointer(let d):
            let f = viewport.frame, from = session.cursorPosition
            guard f.width > 0 else { return }
            session.send(.move(UnitPoint2D(x: from.x + d.x / f.width, y: from.y + d.y / f.height)))
            // The picture follows the pointer when it nears an edge.
            viewport.reveal(session.cursorPosition, margin: 70)
        case .scrollBegan(let at):
            if let at { session.send(.move(viewport.unit(at: at))) }
            session.send(.scroll(dx: 0, dy: 0, phase: .began))
        case .slideBegan(let at):
            push = Push(at: at)
            grab = false
            if !viewport.overflows { openPush(atStart: true) }
        case .slide(let d): slide(by: d)
        case .slideEnded(let velocity):
            guard let p = push else { return }
            push = nil
            if p.opened { session.send(.scroll(dx: 0, dy: 0, phase: .ended)) }
            coast(velocity, scrolls: p.opened)
        case .scroll(let d): scroll(d, .changed)
        case .scrollEnded(let velocity):
            session.send(.scroll(dx: 0, dy: 0, phase: .ended))
            coast(velocity, scrolls: true)
        case .pan(let d): viewport.pan(by: d)
        case .zoom(let factor, let at): viewport.zoom(by: factor, at: at)
        case .threeFingerSwipe(let direction):
            impact.impactOccurred()
            switch direction {
            case .up: session.perform(.missionControl)
            case .down: session.perform(.appWindows)
            case .left: session.perform(.spaceRight)
            case .right: session.perform(.spaceLeft)
            }
        case .threeFingerTap: openKeyboard(keyboard == nil ? .text : nil)
        case .armed:
            impact.impactOccurred()
            onMark?(.hold)
        }
    }

    private func openPush(atStart: Bool) {
        guard let p = push else { return }
        push?.opened = true
        let at = viewport.unit(at: p.at)
        if atStart, session.info?.touch == true {
            session.send(.slide(at))
        } else {
            session.send([.move(at), .scroll(dx: 0, dy: 0, phase: .began)])
        }
    }

    private func slide(by d: CGPoint) {
        guard var p = push else { return }
        p.at.x += d.x
        p.at.y += d.y
        var rest = d
        if !p.opened {
            let left = viewport.pan(by: d)
            p.spill.x += left.x
            p.spill.y += left.y
            push = p
            // The slack keeps a slightly crooked pan from scrolling sideways.
            guard hypot(p.spill.x, p.spill.y) > 12 else { return }
            openPush(atStart: false)
            rest = left
        } else {
            push = p
        }
        scroll(rest, .changed)
    }

    /// The computer took hold of a slider or a window: a flick must not run on.
    private func grabbed() {
        impact.impactOccurred(intensity: 0.7)
        if push != nil { grab = true } else { momentum = nil }
    }

    private func coast(_ velocity: CGPoint, scrolls: Bool) {
        defer { grab = false }
        guard !grab, let motion = Momentum(velocity: velocity) else { return }
        momentum = motion
        coastScrolls = scrolls
        if scrolls { session.send(.scroll(dx: 0, dy: 0, phase: .momentumBegan)) }
    }

    /// Content follows the finger one to one, whatever the zoom.
    private func scroll(_ d: CGPoint, _ phase: KadaCore.ScrollPhase) {
        let k = 1 / max(0.05, viewport.scale)
        session.send(.scroll(dx: d.x * k, dy: d.y * k, phase: phase))
    }

    var isCoasting: Bool { momentum != nil }

    func stopMomentum() {
        guard momentum != nil else { return }
        momentum = nil
        if coastScrolls { session.send(.scroll(dx: 0, dy: 0, phase: .momentumEnded)) }
    }

    func step(_ dt: TimeInterval) {
        guard var m = momentum else { return }
        if let d = m.step(dt) {
            momentum = m
            if coastScrolls { scroll(d, .momentumChanged) } else { viewport.pan(by: d) }
        } else {
            stopMomentum()
        }
    }

    func syncContentSize() {
        let display = session.displays.first { $0.id == session.currentDisplay }
        let size = display.map { CGSize(width: $0.width, height: $0.height) } ?? session.videoSize
        if size.width > 0 { viewport.content = size }
    }
}

/// Turns the phone's picture without the phone being turned.
@MainActor
enum Orientation {
    private static let log = Logger(subsystem: "com.kadaliao.kadaremote", category: "orientation")
    private static var scene: UIWindowScene? { UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first }

    static var isPortrait: Bool { scene?.interfaceOrientation.isPortrait ?? true }

    private static var attempt: Task<Void, Never>?

    /// UIKit refuses every turn while a screen is being presented, so this asks
    /// again until the animation is over.
    static func request(_ mask: UIInterfaceOrientationMask) {
        attempt?.cancel()
        attempt = Task {
            for _ in 0..<15 {
                guard !Task.isCancelled, let scene, !mask.contains(scene.interfaceOrientation.mask) else { return }
                // When the system takes too long it reports from a background queue.
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { @Sendable [log] error in log.debug("rotation refused: \(error, privacy: .public)") }
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }
}

private extension UIInterfaceOrientation {
    var mask: UIInterfaceOrientationMask {
        switch self {
        case .landscapeLeft: .landscapeLeft
        case .landscapeRight: .landscapeRight
        case .portraitUpsideDown: .portraitUpsideDown
        default: .portrait
        }
    }
}

/// Keeps the desktop visible in a small window over other apps.
@MainActor
final class PictureInPicture: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    private var controller: AVPictureInPictureController?
    static var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    func prepare(_ layer: AVSampleBufferDisplayLayer) {
        guard controller == nil, Self.isSupported else { return }
        let c = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: layer, playbackDelegate: self))
        c.requiresLinearPlayback = true
        c.canStartPictureInPictureAutomaticallyFromInline = UserDefaults.standard.bool(forKey: "autoPiP")
        c.delegate = self
        controller = c
    }

    var isActive: Bool { controller?.isPictureInPictureActive ?? false }
    func start() { controller?.startPictureInPicture() }
    func stop() { controller?.stopPictureInPicture() }

    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {}
    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool { false }
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, didTransitionToRenderSize size: CMVideoDimensions) {}
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval interval: CMTime, completion: @escaping () -> Void) { completion() }
}
