import CoreGraphics
import Foundation

public enum PointerMode: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Taps land where the finger is.
    case touch
    /// The screen works as a trackpad for a visible pointer.
    case pointer
    public var id: String { rawValue }
    public var title: String { self == .touch ? "屏幕触控" : "鼠标指针" }
}

public enum SwipeDirection: Sendable, Equatable { case up, down, left, right }

/// What a touch sequence means. Positions are in view coordinates; nil means
/// "where the pointer is".
public enum TouchAction: Sendable, Equatable {
    case click(at: CGPoint?, count: Int)
    case rightClick(at: CGPoint?)
    case press(at: CGPoint?)
    /// While pressed: to a position (touch mode) or by a distance (pointer mode).
    case drag(to: CGPoint)
    case release
    case movePointer(by: CGPoint)
    case hover(to: CGPoint)
    /// `at` is where the scroll started, so the right window receives it.
    case scrollBegan(at: CGPoint?)
    case scroll(by: CGPoint)
    case scrollEnded(velocity: CGPoint)
    case pan(by: CGPoint)
    case panEnded(velocity: CGPoint)
    case zoom(by: CGFloat, at: CGPoint)
    case threeFingerSwipe(SwipeDirection)
    case threeFingerTap
    /// The long press took hold; time for a haptic tick.
    case armed
}

/// Turns raw touches into mouse actions. Time comes in as a parameter, so the
/// feel of every gesture is covered by tests.
public struct TouchInterpreter: Sendable {
    public struct Settings: Sendable, Equatable {
        public var mode = PointerMode.touch
        /// Whether a one-finger slide has something to move (the picture is zoomed in).
        public var zoomed = false
        /// Touch mode: one-finger slides move the pointer instead of scrolling.
        public var slideMovesPointer = false
        /// Pointer speed, 1 is normal.
        public var speed = 1.0
        public init() {}
    }

    public var settings = Settings()

    static let slop: CGFloat = 9
    public static let longPress: TimeInterval = 0.38
    static let doubleTap: TimeInterval = 0.32
    static let doubleTapDistance: CGFloat = 36

    private enum State: Sendable, Equatable {
        case idle
        /// One finger down, nothing decided.
        case pending
        case armed
        case dragging
        case sliding(Slide)
        case twoPending
        case scrolling
        case pinching
        case threePending
        /// Meaning already delivered; wait for all fingers to lift.
        case spent
    }

    private enum Slide: Sendable, Equatable { case scroll, pan, pointer, hover }

    private struct Finger: Sendable { var start: CGPoint; var last: CGPoint }

    private var state = State.idle
    private var fingers: [Int: Finger] = [:]
    private var order: [Int] = []
    private var began: TimeInterval = 0
    private var lastTap: (time: TimeInterval, at: CGPoint, count: Int)?
    private var continuesTap = false
    private var spread: CGFloat = 0
    private var startSpread: CGFloat = 0
    private var centre = CGPoint.zero
    private var startCentre = CGPoint.zero
    private var samples: [(time: TimeInterval, delta: CGPoint)] = []

    public init() {}

    /// The time at which `tick` should be called if nothing else happens.
    public var deadline: TimeInterval? { state == .pending ? began + Self.longPress : nil }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
    private var points: [CGPoint] { order.compactMap { fingers[$0]?.last } }
    private var midpoint: CGPoint {
        let p = points
        guard !p.isEmpty else { return .zero }
        return CGPoint(x: p.reduce(0) { $0 + $1.x } / CGFloat(p.count), y: p.reduce(0) { $0 + $1.y } / CGFloat(p.count))
    }

    private var place: CGPoint? { settings.mode == .touch ? order.first.flatMap { fingers[$0]?.start } : nil }

    private mutating func note(_ delta: CGPoint, _ now: TimeInterval) {
        samples.append((now, delta))
        samples.removeAll { now - $0.time > 0.1 }
    }

    private func velocity(_ now: TimeInterval) -> CGPoint {
        let recent = samples.filter { now - $0.time <= 0.1 }
        // A finger that rested before lifting throws nothing.
        guard let last = recent.last, now - last.time < 0.05, recent.count >= 2 else { return .zero }
        let span = max(0.016, now - recent[0].time)
        return CGPoint(x: recent.reduce(0) { $0 + $1.delta.x } / span, y: recent.reduce(0) { $0 + $1.delta.y } / span)
    }

    public mutating func began(_ id: Int, at p: CGPoint, now: TimeInterval) -> [TouchAction] {
        fingers[id] = Finger(start: p, last: p)
        order.append(id)
        switch (fingers.count, state) {
        case (1, _):
            state = .pending
            began = now
            samples = []
            continuesTap = lastTap.map { now - $0.time < Self.doubleTap && (settings.mode == .pointer || distance($0.at, p) < Self.doubleTapDistance) } ?? false
        case (2, .pending), (2, .sliding):
            var out: [TouchAction] = []
            if case .sliding(let slide) = state { out = end(slide, .zero) }
            state = .twoPending
            samples = []
            let pts = points
            startSpread = distance(pts[0], pts[1])
            spread = startSpread
            startCentre = midpoint
            centre = startCentre
            return out
        case (3, .twoPending), (3, .pending):
            state = .threePending
            startCentre = midpoint
        case (_, .dragging):
            break  // A resting palm must not end a drag.
        case (_, .scrolling):
            state = .spent
            return [.scrollEnded(velocity: .zero)]
        default:
            state = .spent
        }
        return []
    }

    /// Fires the long press once its time has come.
    public mutating func tick(now: TimeInterval) -> [TouchAction] {
        guard state == .pending, now - began >= Self.longPress - 0.005 else { return [] }
        state = .armed
        return [.armed]
    }

    /// All moves of one frame together, so two fingers are judged as a pair.
    public mutating func moved(_ moves: [(id: Int, to: CGPoint)], now: TimeInterval) -> [TouchAction] {
        let before = order.first.flatMap { fingers[$0]?.last }
        for m in moves { fingers[m.id]?.last = m.to }
        guard let first = order.first.flatMap({ fingers[$0] }), let before else { return [] }
        let step = CGPoint(x: first.last.x - before.x, y: first.last.y - before.y)

        switch state {
        case .pending:
            guard distance(first.start, first.last) > Self.slop else { return [] }
            if settings.mode == .pointer, continuesTap {
                // Tap, then touch again and move: drag, as on a trackpad.
                state = .dragging
                lastTap = nil
                return [.press(at: nil), .movePointer(by: accelerate(step, now))]
            }
            lastTap = nil
            let slide: Slide = settings.mode == .pointer ? .pointer : settings.slideMovesPointer ? .hover : settings.zoomed ? .pan : .scroll
            state = .sliding(slide)
            samples = []
            return (slide == .scroll ? [.scrollBegan(at: first.start)] : []) + go(slide, step, first.last, now)
        case .sliding(let slide):
            return go(slide, step, first.last, now)
        case .armed:
            guard distance(first.start, first.last) > Self.slop / 2 else { return [] }
            state = .dragging
            return [.press(at: place)] + dragStep(first.last, step, now)
        case .dragging:
            return dragStep(first.last, step, now)
        case .twoPending:
            let pts = points
            guard pts.count >= 2 else { return [] }
            spread = distance(pts[0], pts[1])
            centre = midpoint
            let stretched = abs(spread - startSpread), travelled = distance(centre, startCentre)
            if stretched > 14, stretched > travelled {
                state = .pinching
                return []
            }
            if travelled > Self.slop {
                state = .scrolling
                lastTap = nil
                return [.scrollBegan(at: settings.mode == .touch ? startCentre : nil)]
            }
            return []
        case .scrolling:
            let c = midpoint, d = CGPoint(x: c.x - centre.x, y: c.y - centre.y)
            centre = c
            guard d != .zero else { return [] }
            note(d, now)
            return [.scroll(by: d)]
        case .pinching:
            let pts = points
            guard pts.count >= 2 else { return [] }
            let s = distance(pts[0], pts[1]), c = midpoint
            var out: [TouchAction] = []
            if s > 20, spread > 20, s != spread { out.append(.zoom(by: s / spread, at: c)) }
            if c != centre { out.append(.pan(by: CGPoint(x: c.x - centre.x, y: c.y - centre.y))) }
            spread = s
            centre = c
            return out
        case .threePending:
            let c = midpoint, dx = c.x - startCentre.x, dy = c.y - startCentre.y
            guard max(abs(dx), abs(dy)) > 40 else { return [] }
            state = .spent
            return [.threeFingerSwipe(abs(dx) > abs(dy) ? (dx > 0 ? .right : .left) : (dy > 0 ? .down : .up))]
        case .idle, .spent:
            return []
        }
    }

    public mutating func ended(_ id: Int, now: TimeInterval) -> [TouchAction] {
        defer {
            fingers[id] = nil
            order.removeAll { $0 == id }
            if fingers.isEmpty { state = .idle }
        }
        let p = fingers[id]?.start ?? .zero
        switch state {
        case .pending:
            let count = continuesTap ? (lastTap?.count ?? 0) + 1 : 1
            // The repeat lands exactly where the first tap did, or it would not count as a double click.
            let at = continuesTap ? lastTap?.at ?? p : p
            lastTap = (now, at, count)
            return [.click(at: settings.mode == .touch ? at : nil, count: min(count, 3))]
        case .armed:
            state = .spent
            return [.rightClick(at: place)]
        case .dragging:
            guard id == order.first else { return [] }
            state = .spent
            return [.release]
        case .sliding(let slide):
            state = .spent
            return end(slide, velocity(now))
        case .twoPending:
            state = .spent
            return now - began < 0.4 ? [.rightClick(at: settings.mode == .touch ? startCentre : nil)] : []
        case .scrolling:
            state = .spent
            return [.scrollEnded(velocity: velocity(now))]
        case .threePending:
            state = .spent
            return now - began < 0.4 ? [.threeFingerTap] : []
        case .pinching:
            state = .spent
            return []
        case .idle, .spent:
            return []
        }
    }

    public mutating func cancelled() -> [TouchAction] {
        defer { state = .idle; fingers = [:]; order = []; lastTap = nil }
        switch state {
        case .dragging: return [.release]
        case .scrolling, .sliding(.scroll): return [.scrollEnded(velocity: .zero)]
        default: return []
        }
    }

    private mutating func go(_ slide: Slide, _ step: CGPoint, _ at: CGPoint, _ now: TimeInterval) -> [TouchAction] {
        guard step != .zero else { return [] }
        note(step, now)
        switch slide {
        case .scroll: return [.scroll(by: step)]
        case .pan: return [.pan(by: step)]
        case .pointer: return [.movePointer(by: accelerate(step, now))]
        case .hover: return [.hover(to: at)]
        }
    }

    private func end(_ slide: Slide, _ velocity: CGPoint) -> [TouchAction] {
        switch slide {
        case .scroll: [.scrollEnded(velocity: velocity)]
        case .pan: [.panEnded(velocity: velocity)]
        case .pointer, .hover: []
        }
    }

    private mutating func dragStep(_ at: CGPoint, _ step: CGPoint, _ now: TimeInterval) -> [TouchAction] {
        guard step != .zero else { return [] }
        if settings.mode == .touch { return [.drag(to: at)] }
        note(step, now)
        return [.movePointer(by: accelerate(step, now))]
    }

    /// Slow movement is precise, fast movement covers the screen.
    private func accelerate(_ step: CGPoint, _ now: TimeInterval) -> CGPoint {
        let v = velocity(now), pace = hypot(v.x, v.y)
        let gain = settings.speed * (0.9 + 1.9 * min(1, max(0, (pace - 40) / 900)))
        return CGPoint(x: step.x * gain, y: step.y * gain)
    }
}

/// Fading motion after a flick, stepped by the display link.
public struct Momentum: Sendable {
    public private(set) var velocity: CGPoint
    /// Speed left after one second, like UIScrollView's normal rate (0.998 per ms).
    private static let decay = 0.135

    /// nil when the flick was too gentle to go on.
    public init?(velocity: CGPoint) {
        guard hypot(velocity.x, velocity.y) > 60 else { return nil }
        self.velocity = velocity
    }

    /// Distance for this frame, or nil once it has come to rest.
    public mutating func step(_ dt: TimeInterval) -> CGPoint? {
        let k = pow(Self.decay, dt)
        velocity.x *= k
        velocity.y *= k
        guard hypot(velocity.x, velocity.y) > 12 else { return nil }
        return CGPoint(x: velocity.x * dt, y: velocity.y * dt)
    }
}
