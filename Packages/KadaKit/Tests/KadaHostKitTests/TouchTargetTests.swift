#if os(macOS)
import AppKit
import Testing
@testable import KadaHostKit

/// A made-up screen: rectangles in rectangles, the last match on top.
private struct Scene {
    var parts: [(part: TouchPart, parent: Int?)] = []

    @discardableResult
    mutating func add(_ role: String, _ x: Double, _ y: Double, _ w: Double, _ h: Double, in parent: Int? = nil, subrole: String = "") -> Int {
        parts.append((TouchPart(role: role, subrole: subrole, frame: CGRect(x: x, y: y, width: w, height: h)), parent))
        return parts.count - 1
    }

    func probe(_ p: CGPoint, _ depth: Int) -> [TouchPart] {
        var next = parts.lastIndex { $0.part.frame.contains(p) }, path: [TouchPart] = []
        while let i = next, path.count < depth { path.append(parts[i].part); next = parts[i].parent }
        return path
    }

    func tap(_ x: Double, _ y: Double, reach: Double = 20) -> CGPoint { TouchTargets.tap(at: CGPoint(x: x, y: y), reach: reach, probe: probe) }
    func grabs(_ x: Double, _ y: Double) -> Bool { TouchTargets.grabs(at: CGPoint(x: x, y: y), probe: probe) }

    static func window() -> Scene {
        var s = Scene()
        let w = s.add("AXWindow", 100, 100, 600, 500, subrole: "AXStandardWindow")
        s.add("AXButton", 108, 107, 14, 14, in: w, subrole: "AXCloseButton")
        let bar = s.add("AXToolbar", 100, 128, 600, 40, in: w)
        s.add("AXButton", 300, 136, 30, 24, in: bar)
        let scroll = s.add("AXScrollArea", 100, 168, 600, 300, in: w)
        s.add("AXStaticText", 110, 180, 200, 20, in: scroll)
        s.add("AXTextArea", 100, 300, 600, 168, in: scroll)
        s.add("AXSlider", 200, 500, 200, 20, in: w)
        let group = s.add("AXGroup", 420, 480, 280, 60, in: w)
        s.add("AXCheckBox", 440, 500, 16, 16, in: group)
        s.add("AXButton", 480, 498, 60, 20, in: group)
        return s
    }
}

@Suite struct CrashGuard {
    @Test(arguments: [("L", true), ("N", false), ("LN", false), ("NL", true), ("", false)]) func actsIfThatWasTheLastWord(words: String, acts: Bool) throws {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: Data(words.utf8))
        try pipe.fileHandleForWriting.close()
        #expect(EndWatch.waitForEnd(of: pipe.fileHandleForReading.fileDescriptor) == acts)
    }

    @Test func reopensWithWhatItWasOpenedWith() {
        #expect(ReopenGuard.original(["-port", "4000", "-reopened", "3", "-ApplePersistenceIgnoreState", "YES", "-dryRun", "YES"]) == ["-port", "4000", "-dryRun", "YES"])
        #expect(ReopenGuard.original([]) == [])
    }
}

@Suite struct VirtualDisplaySizes {
    @Test @MainActor func takesTheShapeOfTheOwnDisplay() {
        #expect(DisplayController.like(CGSize(width: 1920, height: 1080)) == (1920, 1080))
        #expect(DisplayController.like(CGSize(width: 1728, height: 1117)) == (1728, 1116))
        // Larger than possible: smaller, but not squeezed.
        #expect(DisplayController.like(CGSize(width: 3840, height: 2160)) == (2560, 1440))
        #expect(DisplayController.like(.zero) == (1920, 1080))
    }
}

/// Asking about this app's own windows away from the main thread used to crash it.
@Suite struct OwnWindows {
    @Test(.enabled(if: CGMainDisplayID() != 0)) @MainActor func ownWindowIsNotAskedForElements() async {
        _ = NSApplication.shared
        let height = CGDisplayBounds(CGMainDisplayID()).height
        func window(_ size: Double, ignoresClicks: Bool) -> NSWindow {
            let w = NSWindow(contentRect: NSRect(x: 200, y: height - 200 - size, width: size, height: size), styleMask: .borderless, backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            w.ignoresMouseEvents = ignoresClicks
            w.orderFrontRegardless()
            return w
        }
        let own = window(60, ignoresClicks: false), cover = window(80, ignoresClicks: true)
        defer { own.close(); cover.close() }
        try? await Task.sleep(for: .milliseconds(300))
        let path = await Task.detached { ScreenElements().path(at: CGPoint(x: 230, y: 230), depth: 12) }.value
        #expect(path == [TouchPart(role: "AXWindow", frame: CGRect(x: 200, y: 200, width: 60, height: 60))])
    }

    @Test func ownWindowMovesByItsTitleAndScrollsElsewhere() {
        let probe: TouchTargets.Probe = { _, _ in [TouchPart(role: "AXWindow", frame: CGRect(x: 100, y: 100, width: 600, height: 500))] }
        #expect(TouchTargets.grabs(at: CGPoint(x: 300, y: 110), probe: probe))
        #expect(!TouchTargets.grabs(at: CGPoint(x: 300, y: 300), probe: probe))
        #expect(TouchTargets.tap(at: CGPoint(x: 300, y: 300), reach: 20, probe: probe) == CGPoint(x: 300, y: 300))
    }
}

@Suite struct FingerTargets {
    private let s = Scene.window()

    @Test func directHitStaysWhereItIs() {
        #expect(s.tap(310, 150) == CGPoint(x: 310, y: 150))
        #expect(s.tap(400, 400) == CGPoint(x: 400, y: 400))
    }

    @Test func nearMissGoesToTheControl() {
        let box = s.tap(446, 526)
        #expect(CGRect(x: 440, y: 500, width: 16, height: 16).contains(box))
        // Between two controls the closer one wins.
        #expect(CGRect(x: 480, y: 498, width: 60, height: 20).contains(s.tap(472, 508)))
        #expect(CGRect(x: 440, y: 500, width: 16, height: 16).contains(s.tap(462, 508)))
    }

    @Test func farMissStays() {
        #expect(s.tap(640, 530) == CGPoint(x: 640, y: 530))
        #expect(s.tap(5, 5) == CGPoint(x: 5, y: 5))
    }

    @Test func windowsAreNotClosedByAccident() {
        #expect(s.tap(140, 114) == CGPoint(x: 140, y: 114))
        #expect(CGRect(x: 108, y: 107, width: 14, height: 14).contains(s.tap(126, 114)))
    }

    @Test func theMenuBarOnlyTakesCloseMisses() {
        var s = Scene()
        s.add("AXMenuBarItem", 0, 0, 80, 30)
        s.add("AXWindow", 0, 30, 800, 600, subrole: "AXStandardWindow")
        #expect(s.tap(40, 34).y <= 30)
        #expect(s.tap(40, 45) == CGPoint(x: 40, y: 45))
    }

    @Test func slidesGrabWhatIsMadeToMove() {
        #expect(s.grabs(250, 510))
        #expect(s.grabs(400, 110))
        #expect(s.grabs(500, 150))
    }

    @Test func otherSlidesScroll() {
        #expect(!s.grabs(310, 150))
        #expect(!s.grabs(150, 190))
        #expect(!s.grabs(400, 400))
        #expect(!s.grabs(600, 560))
        #expect(!s.grabs(5, 5))
    }
}
#endif
