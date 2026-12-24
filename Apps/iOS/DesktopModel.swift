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
    /// The computer has a virtual display for this session.
    private(set) var isVirtual = false

    @ObservationIgnored var viewport = Viewport()
    @ObservationIgnored var interpreter = TouchInterpreter()
    @ObservationIgnored private var momentum: Momentum?
    /// One finger pushing what is under it: the picture, or the content itself.
    private struct Push {
        var at: UnitPoint2D
        /// The computer has been told; the content moves.
        var opened = false
        var rule = PicturePush()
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
    /// The display asked for last.
    @ObservationIgnored private var asked = DisplaySelection.main
    /// The shape a virtual display takes after this device.
    @ObservationIgnored private var device = CGSize.zero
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
    /// `lying` is the area this phone has when it lies on its side.
    func areaChanged(_ area: CGRect, lying: CGSize) {
        guard area.width > 50, area.height > 50, !leaving, area != viewport.area else { return }
        let portrait = area.height > area.width, turned = portrait != (viewport.area.height > viewport.area.width)
        viewport.area = area
        // Upright, a wide screen shown whole would be a small strip.
        viewport.fills = isPhone && portrait
        viewport.center(on: session.cursorPosition)
        // A phone keeps its virtual display when it is turned; only the view of it changes.
        device = isPhone ? lying : area.size
        if !started {
            started = true
            turning = opensInLandscape && portrait
            isVirtual = !viewOnly && session.preferences.usesVirtual && session.info?.canCreateDisplay != false
            asked = isVirtual ? virtualDisplay : .main
            session.enterDesktop(viewOnly: viewOnly, selection: asked)
            return
        }
        if turning, portrait { return }
        turning = false
        if isPhone { UserDefaults.standard.set(portrait, forKey: "desktopPortrait") }
        if turned, let keyboard, keyboard != .shortcuts { changeKeyboard(usualKeyboard) }
        // Wait for the window to settle: every step would resize the computer's screen.
        refit?.cancel()
        refit = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled { self?.followDevice() }
        }
    }

    // MARK: Displays

    /// Hosts before 0.3 only know a virtual display that replaces the others.
    var hasScreenChoices: Bool { session.info?.screens == true }
    var extends: Bool { hasScreenChoices && session.preferences.extends == true }
    var virtualSize: VirtualSize { session.preferences.virtualSize ?? .computer }

    private var virtualDisplay: DisplaySelection { session.preferences.virtualDisplay(for: device, phone: isPhone, modern: hasScreenChoices) }

    private func ask(_ new: DisplaySelection) {
        asked = new
        session.show(new)
    }

    private func followDevice() {
        guard isVirtual, asked.isVirtual, asked != virtualDisplay else { return }
        ask(virtualDisplay)
    }

    func setVirtual(_ on: Bool) {
        isVirtual = on
        session.change { $0.fit = on }
        ask(on ? virtualDisplay : .main)
    }

    func setVirtualSize(_ size: VirtualSize) {
        session.change { $0.virtualSize = size }
        if isVirtual { ask(virtualDisplay) }
    }

    func setText(_ size: FittedText) {
        session.change { $0.fittedText = size }
        if isVirtual { ask(virtualDisplay) }
    }

    func setExtends(_ on: Bool) {
        session.change { $0.extends = on }
        if isVirtual { ask(virtualDisplay) }
    }

    func show(_ display: DisplayInfo) { ask(display.isVirtual ? virtualDisplay : .physical(display.id)) }

    /// Compares what the computer does with what was asked for.
    func checkDisplay() {
        if isVirtual, !session.displays.contains(where: \.isVirtual) {
            isVirtual = false
            // Gone after a reconnection while another display was being shown: nothing to report.
            if asked.isVirtual { say("这台电脑没能建出虚拟屏幕，先显示它自己的屏幕") }
        }
        if session.preferences.shield == true, !session.shielded { say("这台电脑不支持隐私屏，它的显示器上看得到画面") }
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

    /// The system's keyboard takes over half of a phone lying on its side, so there the
    /// low one drawn by this app comes up, unless the user has picked another.
    private var keyboardKey: String { isPhone && viewport.area.width > viewport.area.height ? "wideKeyboard" : "tallKeyboard" }
    private var usualKeyboard: KeyboardTab {
        UserDefaults.standard.string(forKey: keyboardKey).flatMap(KeyboardTab.init) ?? (keyboardKey == "wideKeyboard" ? .full : .text)
    }

    func openKeyboard() {
        openedByTap = false
        changeKeyboard(usualKeyboard)
    }

    func closeKeyboard() {
        openedByTap = false
        changeKeyboard(nil)
    }

    /// Chosen by hand, so it is remembered for this way of holding the phone.
    func pickKeyboard(_ tab: KeyboardTab) {
        if tab != .shortcuts { UserDefaults.standard.set(tab.rawValue, forKey: keyboardKey) }
        changeKeyboard(tab)
    }

    private func changeKeyboard(_ tab: KeyboardTab?) {
        guard keyboard != tab else { return }
        if (keyboard == .text) != (tab == .text) { session.setSoftKeyboard(tab == .text) }
        keyboard = tab
        composing = ""
        if tab == nil {
            sticky = [:]
            viewport.covered = 0
        }
        panelOpen = false
    }

    func switchInputSource() {
        if hasScreenChoices { session.perform(.switchInputSource) } else { session.chord([KeyMap.leftControl], KeyMap.space) }
    }

    private func textFocus(_ on: Bool) {
        guard pointerMode == .touch, keyboardFollowsTaps else { return }
        if on, keyboard == nil, !panelOpen {
            openKeyboard()
            openedByTap = true
        } else if !on, openedByTap {
            closeKeyboard()
        }
    }

    func keyboardCovers(_ height: CGFloat) {
        // A keyboard on its way out still reports where it is.
        let height = keyboard == nil ? 0 : max(0, height)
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
            push = Push(at: viewport.unit(at: at))
            grab = false
            if !viewport.overflows { openPush() }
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
        case .threeFingerTap: if keyboard == nil { openKeyboard() } else { closeKeyboard() }
        case .armed:
            impact.impactOccurred()
            onMark?(.hold)
        }
    }

    private func openPush() {
        guard let p = push else { return }
        push?.opened = true
        if session.info?.touch == true {
            session.send(.slide(p.at))
        } else {
            session.send([.move(p.at), .scroll(dx: 0, dy: 0, phase: .began)])
        }
    }

    private func slide(by d: CGPoint) {
        guard var p = push else { return }
        let rest = p.opened ? d : p.rule.slide(by: d, in: &viewport)
        push = p
        guard rest != .zero else { return }
        if !p.opened { openPush() }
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
        if size.width > 0, size != viewport.content {
            viewport.content = size
            viewport.center(on: session.cursorPosition)
        }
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
