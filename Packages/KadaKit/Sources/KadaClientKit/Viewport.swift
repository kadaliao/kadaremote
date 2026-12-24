import CoreGraphics
import KadaCore

/// Where the remote picture sits in the view: fit, zoom and pan.
public struct Viewport: Sendable, Equatable {
    /// Area the picture may use, in view coordinates.
    public var area = CGRect.zero { didSet { if area != oldValue { clamp() } } }
    /// Height at the bottom of `area` that a keyboard covers. The picture keeps
    /// its size and can be moved up instead of shrinking.
    public var covered: CGFloat = 0 { didSet { clamp() } }
    /// Size of the remote display in its own points.
    public var content = CGSize.zero { didSet { if content != oldValue { zoom = 1; offset = .zero; clamp() } } }
    public private(set) var zoom: CGFloat = 1
    /// Zoom 1 fills the area and what doesn't fit is reached by moving the picture;
    /// otherwise zoom 1 shows all of it.
    public var fills = false { didSet { if fills != oldValue { reset() } } }
    /// Displacement of the picture's centre from the centre of `area`.
    private var offset = CGPoint.zero

    public static let maxZoom: CGFloat = 8

    public init() {}

    /// View points per remote point at zoom 1.
    private var base: CGFloat {
        guard content.width > 0, content.height > 0, area.width > 0, area.height > 0 else { return 1 }
        let x = area.width / content.width, y = area.height / content.height
        return fills ? max(x, y) : min(x, y)
    }

    /// The zoom at which the whole picture is visible.
    private var minZoom: CGFloat {
        guard fills, content.width > 0, content.height > 0, area.width > 0, area.height > 0 else { return 1 }
        return min(area.width / content.width, area.height / content.height) / base
    }

    public var scale: CGFloat { base * zoom }
    public var isZoomed: Bool { zoom > 1.01 }
    private var size: CGSize { CGSize(width: content.width * scale, height: content.height * scale) }
    private var visible: CGRect { CGRect(x: area.minX, y: area.minY, width: area.width, height: max(1, area.height - covered)) }

    public var frame: CGRect {
        let s = size
        return CGRect(x: area.midX + offset.x - s.width / 2, y: area.midY + offset.y - s.height / 2, width: s.width, height: s.height)
    }

    public func unit(at p: CGPoint) -> UnitPoint2D {
        let f = frame
        guard f.width > 0, f.height > 0 else { return UnitPoint2D(x: 0.5, y: 0.5) }
        return UnitPoint2D(x: (p.x - f.minX) / f.width, y: (p.y - f.minY) / f.height)
    }

    public func point(at u: UnitPoint2D) -> CGPoint {
        let f = frame
        return CGPoint(x: f.minX + u.x * f.width, y: f.minY + u.y * f.height)
    }

    /// Part of the picture lies outside the visible area, so there is something to move.
    public var overflows: Bool { size.width > visible.width + 1 || size.height > visible.height + 1 }

    /// Returns what was left over because an edge was reached.
    @discardableResult
    public mutating func pan(by d: CGPoint) -> CGPoint {
        let before = offset
        offset.x += d.x
        offset.y += d.y
        clamp()
        return CGPoint(x: d.x - (offset.x - before.x), y: d.y - (offset.y - before.y))
    }

    /// Zooms while the content under `anchor` stays put.
    public mutating func zoom(by factor: CGFloat, at anchor: CGPoint) {
        let before = frame, new = min(max(zoom * factor, minZoom), Self.maxZoom), ratio = new / zoom
        guard ratio != 1, before.width > 0 else { return }
        zoom = new
        offset.x = anchor.x + (before.midX - anchor.x) * ratio - area.midX
        offset.y = anchor.y + (before.midY - anchor.y) * ratio - area.midY
        clamp()
    }

    public mutating func reset() {
        zoom = 1
        offset = .zero
        clamp()
    }

    /// Puts a remote position in the middle, as far as the edges allow.
    public mutating func center(on u: UnitPoint2D) {
        let p = point(at: u)
        pan(by: CGPoint(x: visible.midX - p.x, y: visible.midY - p.y))
    }

    /// Moves just enough to bring a remote position `margin` points inside the visible part.
    public mutating func reveal(_ u: UnitPoint2D, margin: CGFloat) {
        let p = point(at: u), v = visible
        let mx = min(margin, v.width / 3), my = min(margin, v.height / 3)
        var d = CGPoint.zero
        if p.x < v.minX + mx { d.x = v.minX + mx - p.x } else if p.x > v.maxX - mx { d.x = v.maxX - mx - p.x }
        if p.y < v.minY + my { d.y = v.minY + my - p.y } else if p.y > v.maxY - my { d.y = v.maxY - my - p.y }
        if d != .zero { pan(by: d) }
    }

    /// No gap at an edge while there is content beyond it; centred when it all fits.
    private mutating func clamp() {
        let s = size, v = visible
        guard s.width > 0, s.height > 0 else { return }
        var f = frame
        f.origin.x = s.width <= v.width ? v.midX - s.width / 2 : min(max(f.origin.x, v.maxX - s.width), v.minX)
        f.origin.y = s.height <= v.height ? v.midY - s.height / 2 : min(max(f.origin.y, v.maxY - s.height), v.minY)
        offset = CGPoint(x: f.midX - area.midX, y: f.midY - area.midY)
    }
}

/// One finger pushing what is under it. The picture moves where it can; a slide in a
/// direction where it can't belongs to the content, which then keeps it to the end.
public struct PicturePush: Sendable, Equatable {
    public enum Owner: Sendable, Equatable { case undecided, picture, content }
    public private(set) var owner = Owner.undecided
    private var moved = CGPoint.zero
    private var spilled = CGPoint.zero

    public init() {}

    /// Moves the picture by what it can take and returns what the content gets.
    public mutating func slide(by d: CGPoint, in viewport: inout Viewport) -> CGPoint {
        if owner == .content { return d }
        let rest = viewport.pan(by: d)
        guard owner == .undecided else { return .zero }
        spilled.x += rest.x
        spilled.y += rest.y
        moved.x += d.x - rest.x
        moved.y += d.y - rest.y
        let away = hypot(spilled.x, spilled.y), panned = hypot(moved.x, moved.y)
        if away > 10, away > panned {
            owner = .content
            return spilled
        }
        if panned > 10 { owner = .picture }
        return .zero
    }
}
