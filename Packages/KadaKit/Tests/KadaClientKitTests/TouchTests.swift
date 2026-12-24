import CoreGraphics
import Foundation
import KadaCore
import Testing
@testable import KadaClientKit

/// Plays a scripted finger sequence, calling `tick` when it falls due.
struct Hand {
    var i = TouchInterpreter()
    var now: TimeInterval = 10
    var out: [TouchAction] = []

    init(_ mode: PointerMode) { i.settings.mode = mode }

    mutating func wait(_ t: TimeInterval) {
        if let d = i.deadline, d <= now + t { out += i.tick(now: d) }
        now += t
    }
    mutating func down(_ id: Int, _ x: CGFloat, _ y: CGFloat) { out += i.began(id, at: CGPoint(x: x, y: y), now: now) }
    mutating func up(_ id: Int) { out += i.ended(id, now: now) }
    /// Moves fingers along straight lines in 8 ms steps.
    mutating func slide(_ paths: [(Int, CGPoint, CGPoint)], steps: Int = 10) {
        for s in 1...steps {
            wait(0.008)
            let t = CGFloat(s) / CGFloat(steps)
            out += i.moved(paths.map { ($0.0, CGPoint(x: $0.1.x + ($0.2.x - $0.1.x) * t, y: $0.1.y + ($0.2.y - $0.1.y) * t)) }, now: now)
        }
    }
    func sum(_ pick: (TouchAction) -> CGPoint?) -> CGPoint { out.compactMap(pick).reduce(.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) } }
}

@Suite struct TouchMode {
    @Test func tapClicksUnderTheFinger() {
        var h = Hand(.touch)
        h.down(1, 100, 50); h.wait(0.08); h.up(1)
        #expect(h.out == [.click(at: CGPoint(x: 100, y: 50), count: 1)])
    }

    @Test func secondTapIsADoubleClickAtTheSamePlace() {
        var h = Hand(.touch)
        h.down(1, 100, 50); h.wait(0.06); h.up(1); h.wait(0.12)
        h.down(2, 112, 58); h.wait(0.06); h.up(2)
        #expect(h.out.last == .click(at: CGPoint(x: 100, y: 50), count: 2))
        h.wait(0.6); h.down(3, 100, 50); h.wait(0.05); h.up(3)
        #expect(h.out.last == .click(at: CGPoint(x: 100, y: 50), count: 1))
    }

    @Test func farApartTapsStaySingle() {
        var h = Hand(.touch)
        h.down(1, 100, 50); h.wait(0.05); h.up(1); h.wait(0.1)
        h.down(2, 300, 50); h.wait(0.05); h.up(2)
        #expect(h.out.last == .click(at: CGPoint(x: 300, y: 50), count: 1))
    }

    @Test func holdThenLiftIsARightClick() {
        var h = Hand(.touch)
        h.down(1, 40, 40); h.wait(0.5); h.up(1)
        #expect(h.out == [.armed, .rightClick(at: CGPoint(x: 40, y: 40))])
    }

    @Test func holdThenMoveDragsFromTheStart() {
        var h = Hand(.touch)
        h.down(1, 40, 40); h.wait(0.5)
        h.slide([(1, CGPoint(x: 40, y: 40), CGPoint(x: 140, y: 40))]); h.up(1)
        #expect(h.out[0] == .armed && h.out[1] == .press(at: CGPoint(x: 40, y: 40)))
        #expect(h.out.suffix(2) == [.drag(to: CGPoint(x: 140, y: 40)), .release])
    }

    @Test func slidePushesAndThrows() {
        var h = Hand(.touch)
        h.down(1, 100, 300)
        h.slide([(1, CGPoint(x: 100, y: 300), CGPoint(x: 100, y: 200))]); h.up(1)
        #expect(h.out[0] == .slideBegan(at: CGPoint(x: 100, y: 300)))
        #expect(h.sum { if case .slide(let d) = $0 { d } else { nil } }.y < -80)
        guard case .slideEnded(let v)? = h.out.last else { Issue.record("no end"); return }
        #expect(v.y < -800)
    }

    @Test func restingBeforeLiftingDoesNotThrow() {
        var h = Hand(.touch)
        h.down(1, 100, 300)
        h.slide([(1, CGPoint(x: 100, y: 300), CGPoint(x: 100, y: 200))]); h.wait(0.2); h.up(1)
        #expect(h.out.last == .slideEnded(velocity: .zero))
    }

    @Test func aSecondFingerEndsTheSlide() {
        var h = Hand(.touch)
        h.down(1, 100, 100)
        h.slide([(1, CGPoint(x: 100, y: 100), CGPoint(x: 160, y: 100))]); h.down(2, 200, 100)
        #expect(h.out.last == .slideEnded(velocity: .zero))
    }

    @Test func neverMovesAPointer() {
        var h = Hand(.touch)
        h.down(1, 100, 100); h.slide([(1, CGPoint(x: 100, y: 100), CGPoint(x: 160, y: 180))]); h.up(1)
        #expect(!h.out.contains { if case .movePointer = $0 { true } else { false } })
    }
}

@Suite struct TwoAndThreeFingers {
    @Test(arguments: [PointerMode.touch, .pointer]) func tapIsARightClick(mode: PointerMode) {
        var h = Hand(mode)
        h.down(1, 100, 100); h.wait(0.02); h.down(2, 160, 100); h.wait(0.08); h.up(1); h.wait(0.01); h.up(2)
        #expect(h.out == [.rightClick(at: mode == .touch ? CGPoint(x: 130, y: 100) : nil)])
    }

    @Test func parallelFingersScroll() {
        var h = Hand(.touch)
        h.down(1, 100, 200); h.down(2, 160, 205)
        h.slide([(1, CGPoint(x: 100, y: 200), CGPoint(x: 103, y: 120)), (2, CGPoint(x: 160, y: 205), CGPoint(x: 166, y: 122))])
        h.up(1); h.up(2)
        #expect(h.sum { if case .scroll(let d) = $0 { d } else { nil } }.y < -50)
        #expect(!h.out.contains { if case .zoom = $0 { true } else { false } })
        #expect(h.out.filter { if case .scrollEnded = $0 { true } else { false } }.count == 1)
    }

    @Test func spreadingFingersZoom() {
        var h = Hand(.touch)
        h.down(1, 180, 100); h.down(2, 220, 100)
        h.slide([(1, CGPoint(x: 180, y: 100), CGPoint(x: 100, y: 100)), (2, CGPoint(x: 220, y: 100), CGPoint(x: 300, y: 100))])
        h.up(1); h.up(2)
        let factor = h.out.reduce(CGFloat(1)) { if case .zoom(let f, _) = $1 { $0 * f } else { $0 } }
        #expect(factor > 2.5)
        #expect(!h.out.contains { if case .scrollBegan = $0 { true } else { false } })
    }

    @Test func threeFingers() {
        var h = Hand(.touch)
        for id in 1...3 { h.down(id, CGFloat(id) * 60, 300) }
        h.slide((1...3).map { ($0, CGPoint(x: CGFloat($0) * 60, y: 300), CGPoint(x: CGFloat($0) * 60, y: 200)) })
        for id in 1...3 { h.up(id) }
        #expect(h.out == [.threeFingerSwipe(.up)])
        h.out = []
        for id in 1...3 { h.down(id, CGFloat(id) * 60, 300) }
        h.wait(0.1)
        for id in 1...3 { h.up(id) }
        #expect(h.out == [.threeFingerTap])
    }

    @Test func aSecondFingerDuringADragChangesNothing() {
        var h = Hand(.touch)
        h.down(1, 40, 40); h.wait(0.5)
        h.slide([(1, CGPoint(x: 40, y: 40), CGPoint(x: 90, y: 40))])
        h.down(2, 300, 300); h.up(2)
        #expect(!h.out.contains(.release))
        h.up(1)
        #expect(h.out.last == .release)
    }
}

@Suite struct PointerModeGestures {
    @Test func slideMovesPointerFasterWhenQuick() {
        func travel(_ steps: Int) -> CGFloat {
            var h = Hand(.pointer)
            h.down(1, 0, 0)
            h.slide([(1, .zero, CGPoint(x: 100, y: 0))], steps: steps); h.up(1)
            return h.sum { if case .movePointer(let d) = $0 { d } else { nil } }.x
        }
        #expect(travel(8) > travel(300) * 1.5)
        #expect((70...130).contains(travel(300)))
    }

    @Test func tapClicksWhereThePointerIs() {
        var h = Hand(.pointer)
        h.down(1, 5, 5); h.wait(0.05); h.up(1); h.wait(0.1); h.down(2, 200, 90); h.wait(0.05); h.up(2)
        #expect(h.out == [.click(at: nil, count: 1), .click(at: nil, count: 2)])
    }

    @Test func tapThenSlideDrags() {
        var h = Hand(.pointer)
        h.down(1, 50, 50); h.wait(0.05); h.up(1); h.wait(0.1)
        h.down(2, 50, 50); h.slide([(2, CGPoint(x: 50, y: 50), CGPoint(x: 120, y: 50))]); h.up(2)
        #expect(h.out[1] == .press(at: nil))
        #expect(h.out.last == .release)
    }

    @Test func cancellingReleasesTheButton() {
        var h = Hand(.pointer)
        h.down(1, 50, 50); h.wait(0.5); h.slide([(1, CGPoint(x: 50, y: 50), CGPoint(x: 90, y: 50))])
        #expect(h.i.cancelled() == [.release])
    }
}

@Suite struct ViewportMath {
    func make() -> Viewport {
        var v = Viewport()
        v.area = CGRect(x: 60, y: 0, width: 800, height: 400)
        v.content = CGSize(width: 1920, height: 1080)
        return v
    }

    @Test func fitsAndMapsBothWays() {
        let v = make()
        #expect(abs(v.frame.height - 400) < 0.01 && abs(v.frame.midX - 460) < 0.01)
        let u = UnitPoint2D(x: 0.25, y: 0.75), back = v.unit(at: v.point(at: u))
        #expect(abs(back.x - 0.25) < 1e-9 && abs(back.y - 0.75) < 1e-9)
    }

    @Test func zoomKeepsTheAnchor() {
        var v = make()
        let anchor = CGPoint(x: 400, y: 150), before = v.unit(at: anchor)
        v.zoom(by: 3, at: anchor)
        let after = v.unit(at: anchor)
        #expect(abs(before.x - after.x) < 1e-6 && abs(before.y - after.y) < 1e-6)
        v.zoom(by: 0.01, at: anchor)
        #expect(v.zoom == 1 && abs(v.frame.midX - 460) < 0.01)
    }

    @Test func panStopsAtTheEdges() {
        var v = make()
        v.zoom(by: 4, at: CGPoint(x: 460, y: 200))
        #expect(!make().overflows && v.overflows)
        let left = v.pan(by: CGPoint(x: 9999, y: 9999))
        #expect(left.x > 0 && left.y > 9000)
        #expect(v.pan(by: CGPoint(x: -20, y: -10)) == .zero)
        v.pan(by: CGPoint(x: 9999, y: 9999))
        #expect(abs(v.frame.minX - 60) < 0.01 && abs(v.frame.minY) < 0.01)
        v.pan(by: CGPoint(x: -99999, y: -99999))
        #expect(abs(v.frame.maxX - 860) < 0.01 && abs(v.frame.maxY - 400) < 0.01)
    }

    @Test func keyboardKeepsScaleAndRevealsTheCaret() {
        var v = make()
        let scale = v.scale
        v.covered = 220
        #expect(v.scale == scale)
        v.reveal(UnitPoint2D(x: 0.5, y: 0.95), margin: 40)
        let y = v.point(at: UnitPoint2D(x: 0.5, y: 0.95)).y
        // Above the keyboard, whose top edge is at 180.
        #expect(y < 180 && y > 0)
        v.covered = 0
        #expect(abs(v.frame.minY) < 0.01)
    }

    /// A phone held upright: the wide picture is as tall as the phone.
    func upright() -> Viewport {
        var v = Viewport()
        v.area = CGRect(x: 0, y: 50, width: 440, height: 900)
        v.fills = true
        v.content = CGSize(width: 1920, height: 1080)
        return v
    }

    @Test func fillsAnUprightPhone() {
        var v = upright()
        #expect(abs(v.frame.height - 900) < 0.01 && v.frame.width > 1500 && v.overflows)
        v.center(on: UnitPoint2D(x: 0, y: 0))
        #expect(abs(v.frame.minX) < 0.01 && abs(v.frame.minY - 50) < 0.01)
        // Pinched together all of it shows, and no smaller.
        v.zoom(by: 0.01, at: CGPoint(x: 220, y: 500))
        #expect(abs(v.frame.width - 440) < 0.01 && abs(v.frame.midY - 500) < 0.01 && !v.overflows)
        v.fills = false
        #expect(v.zoom == 1 && abs(v.frame.width - 440) < 0.01)
    }

    @Test func slideMovesThePictureSidewaysAndTheContentUpwards() {
        var v = upright(), push = PicturePush(), given = CGPoint.zero
        let left = v.frame.minX
        // Sideways, and a little crooked.
        for _ in 0..<40 { let d = push.slide(by: CGPoint(x: -5, y: 1), in: &v); given.x += d.x; given.y += d.y }
        #expect(push.owner == .picture && given == .zero && abs(v.frame.minX - (left - 200)) < 0.01)
        // Upwards, a little crooked as well: nothing of the way is lost.
        push = PicturePush()
        for _ in 0..<40 { let d = push.slide(by: CGPoint(x: 1, y: -5), in: &v); given.x += d.x; given.y += d.y }
        #expect(push.owner == .content && abs(given.y + 200) < 0.01)
        // Starting at the edge the content gets it; reaching it on the way does not.
        v.pan(by: CGPoint(x: -9999, y: 0))
        push = PicturePush()
        #expect(push.slide(by: CGPoint(x: -30, y: 0), in: &v).x == -30 && push.owner == .content)
        v.pan(by: CGPoint(x: 100, y: 0))
        push = PicturePush()
        for _ in 0..<60 { #expect(push.slide(by: CGPoint(x: -5, y: 0), in: &v) == .zero) }
    }
}

@Suite struct ScreenChoices {
    @Test func virtualDisplayDependsOnTheHost() {
        var p = DevicePreferences()
        #expect(!p.usesVirtual)
        p.virtualSize = .desktop
        p.extends = true
        let area = CGSize(width: 832, height: 440)
        #expect(p.virtualDisplay(for: area, phone: true, modern: true) == .virtual(width: 1920, height: 1080, extends: true))
        #expect(p.virtualDisplay(for: area, phone: true, modern: false) == .fitted(width: 1920, height: 1080))
        p.virtualSize = nil
        p.extends = nil
        // Nothing chosen: the computer keeps its own size.
        #expect(p.virtualDisplay(for: area, phone: true, modern: true) == .virtual(width: 0, height: 0, extends: false))
        #expect(p.virtualDisplay(for: area, phone: true, modern: false) == .fitted(width: 1920, height: 1080))
        p.virtualSize = .device
        #expect(p.virtualDisplay(for: area, phone: true, modern: true) == .virtual(width: 1248, height: 660, extends: false))
        p.virtualSize = .upright
        guard case .virtual(let w, let h, _) = p.virtualDisplay(for: area, phone: true, modern: true) else { Issue.record("not virtual"); return }
        #expect(w < h)
    }

    @Test func shieldLocksUnlessToldNotTo() {
        var p = DevicePreferences()
        #expect(p.stream(viewOnly: false).shield == nil && p.stream(viewOnly: false).lockAfter == nil)
        p.shield = true
        #expect(p.stream(viewOnly: false).shield == true && p.stream(viewOnly: false).lockAfter == true)
        p.lockAfter = false
        #expect(p.stream(viewOnly: false).lockAfter == false)
    }

    /// Devices saved by 0.2 must still open.
    @Test func readsOlderPreferences() throws {
        let old = Data(#"{"quality":"high","fps":60,"audio":true,"fit":true,"fittedText":"medium"}"#.utf8)
        let p = try JSONDecoder().decode(DevicePreferences.self, from: old)
        #expect(p.usesVirtual && p.virtualSize == nil && p.shield == nil)
    }
}

@Test func momentumFadesOut() {
    var m = Momentum(velocity: CGPoint(x: 0, y: -2000))!, distance = 0.0, frames = 0
    while let d = m.step(1 / 60) { distance += d.y; frames += 1 }
    #expect((60...220).contains(frames) && distance < -600 && distance > -1300)
    #expect(Momentum(velocity: CGPoint(x: 10, y: 10)) == nil)
}

@Suite struct FittedDisplayTests {
    @Test(arguments: FittedText.allCases, [CGSize(width: 402, height: 778), CGSize(width: 750, height: 402), CGSize(width: 375, height: 647), CGSize(width: 480, height: 300)])
    func keepsShapeAndStaysSharp(text: FittedText, area: CGSize) {
        let (w, h) = text.size(for: area, phone: true)
        #expect(min(w, h) >= 538)
        #expect(abs(Double(w) / Double(h) - area.width / area.height) < 0.01)
    }

    @Test func largerTextMeansASmallerDesktop() {
        let widths = FittedText.allCases.map { $0.size(for: CGSize(width: 402, height: 778), phone: true).width }
        #expect(widths == widths.sorted() && Set(widths).count == 3)
    }
}
