import XCTest

/// Walks through the app against a real host. `scripts/ui-test.sh` starts one in
/// dry-run mode and passes its address and pairing code.
@MainActor
final class DesktopTests: XCTestCase {
    private let app = XCUIApplication()
    private var environment: [String: String] { ProcessInfo.processInfo.environment }

    override func setUp() async throws {
        continueAfterFailure = false
        guard environment["KADA_ADDRESS"] != nil else { throw XCTSkip("needs a host, run scripts/ui-test.sh") }
    }

    private func shot(_ name: String) {
        let png = XCUIScreen.main.screenshot().pngRepresentation
        if let folder = environment["KADA_SHOTS"] { try? png.write(to: URL(fileURLWithPath: folder).appending(path: name + ".png")) }
    }

    private func wait(_ seconds: Double) { RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds)) }

    func testPairEnterAndControl() throws {
        app.launch()
        XCTAssert(app.buttons["add"].waitForExistence(timeout: 20))
        app.buttons["add"].tap()
        let address = app.textFields["address"]
        XCTAssert(address.waitForExistence(timeout: 5))
        address.tap()
        address.typeText(environment["KADA_ADDRESS"]!)
        shot("01-add")
        app.buttons["addManually"].tap()

        // Pairing: a wrong code first, then the right one.
        let code = app.textFields["K7PM 2QXR"]
        XCTAssert(code.waitForExistence(timeout: 10))
        code.typeText("22222222")
        XCTAssert(app.staticTexts.containing(NSPredicate(format: "label CONTAINS '还可以试'")).firstMatch.waitForExistence(timeout: 8))
        shot("02-wrong-code")
        code.tap()
        code.typeText(environment["KADA_CODE"]!)

        let enter = app.buttons["enter"]
        XCTAssert(enter.waitForExistence(timeout: 10))
        wait(3)
        shot("03-device")
        XCTAssert(enter.isEnabled)
        enter.tap()

        let ball = app.buttons["ball"]
        XCTAssert(ball.waitForExistence(timeout: 10))
        wait(4)
        shot("04-desktop")
        XCTAssertGreaterThan(app.windows.firstMatch.frame.width, app.windows.firstMatch.frame.height, "a computer screen opens in landscape")

        // One tap, a scroll, a long press with drag, and a pinch.
        let screen = app.windows.firstMatch
        func at(_ x: Double, _ y: Double) -> XCUICoordinate { screen.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)) }
        at(0.5, 0.5).tap()
        // The only thing to tap on a lock screen is its password field, so the keyboard comes up.
        let close = app.buttons["收起键盘"]
        if app.buttons["unlock"].exists {
            XCTAssert(close.waitForExistence(timeout: 3), "a tapped text field brings the keyboard")
            wait(0.8)
            shot("04-keyboard-by-tap")
        }
        if close.exists { close.tap(); wait(0.8) }
        at(0.5, 0.7).press(forDuration: 0.02, thenDragTo: at(0.5, 0.4))
        wait(1.5)
        at(0.3, 0.5).press(forDuration: 0.7, thenDragTo: at(0.4, 0.6))
        wait(0.5)
        screen.pinch(withScale: 2, velocity: 2)
        wait(1)
        shot("05-zoomed")

        ball.tap()
        wait(0.8)
        shot("06-panel")
        // Phones start with a screen made for them; off and on again.
        app.buttons["适配手机"].firstMatch.tap()
        wait(3)
        shot("07-own-screen")
        at(0.2, 0.3).tap()
        wait(0.5)
        ball.tap()
        wait(0.8)
        app.buttons["适配手机"].firstMatch.tap()
        wait(3)
        at(0.2, 0.3).tap()
        wait(1)
        shot("08-fitted")
        XCUIDevice.shared.orientation = .portrait
        wait(5)
        shot("09-fitted-portrait")

        ball.tap()
        wait(0.6)
        shot("10-panel-portrait")
        app.buttons["键盘"].firstMatch.tap()
        wait(1.5)
        shot("11-keyboard")
        app.typeText("hello")
        wait(0.5)
        for (tab, name) in [("快捷键", "12-shortcuts"), ("电脑键盘", "13-full")] {
            app.buttons["keyboardTab"].tap()
            if !app.buttons[tab].waitForExistence(timeout: 2) { shot("error-menu"); app.buttons["keyboardTab"].tap() }
            XCTAssert(app.buttons[tab].waitForExistence(timeout: 2))
            app.buttons[tab].tap()
            wait(1)
            shot(name)
        }
        app.buttons["收起键盘"].tap()
        wait(1)
        shot("14-after-keyboard")

        // Turned over and back quickly: the computer's screen must end up as it was.
        XCUIDevice.shared.orientation = .landscapeLeft
        wait(4)
        shot("15-fitted-landscape")
        ball.tap()
        wait(0.6)
        shot("16-panel-landscape")
        at(0.2, 0.5).tap()
        XCUIDevice.shared.orientation = .portrait
        wait(0.8)
        XCUIDevice.shared.orientation = .landscapeLeft
        wait(0.8)
        XCUIDevice.shared.orientation = .portrait
        wait(4)
        shot("17-turned-back")

        ball.tap()
        wait(0.8)
        app.buttons["disconnect"].tap()
        XCTAssert(ball.waitForNonExistence(timeout: 5))
        wait(1.5)
        shot("18-back")
    }

    func testLinkAndFiles() throws {
        app.launch()
        XCTAssert(app.buttons["add"].waitForExistence(timeout: 20))
        // What scanning the QR code does.
        app.open(URL(string: environment["KADA_LINK"]!)!)
        let files = app.buttons["文件传输"]
        XCTAssert(files.waitForExistence(timeout: 15))
        XCTAssert(app.buttons["enter"].wait(for: \.isEnabled, toEqual: true, timeout: 15))
        shot("20-device")
        files.tap()
        XCTAssert(app.buttons["从电脑下载"].waitForExistence(timeout: 5))
        app.buttons["从电脑下载"].tap()
        let file = app.buttons.containing(NSPredicate(format: "label CONTAINS 'kada-ui-test'")).firstMatch
        let listed = file.waitForExistence(timeout: 8)
        shot("21-browser")
        XCTAssert(listed, app.debugDescription)
        file.tap()
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssert(app.staticTexts.containing(NSPredicate(format: "label CONTAINS '已下载'")).firstMatch.waitForExistence(timeout: 15))
        shot("22-downloaded")
        app.buttons["完成"].tap()
        app.navigationBars.buttons.firstMatch.tap()
        wait(1)
        shot("23-home")
    }
}
