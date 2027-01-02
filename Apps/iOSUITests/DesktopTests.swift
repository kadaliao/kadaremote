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
        // The test before this one may have left it on its side.
        XCUIDevice.shared.orientation = .portrait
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

        // Pinched back, so that what follows starts from the whole picture.
        screen.pinch(withScale: 0.3, velocity: -2)
        wait(0.5)

        // On its side: a low keyboard over the picture, not the system's.
        ball.tap()
        wait(0.8)
        shot("06-panel")
        app.buttons["键盘"].firstMatch.tap()
        XCTAssert(close.waitForExistence(timeout: 3))
        wait(0.8)
        shot("07-low-keyboard")
        XCTAssertGreaterThan(app.buttons["esc"].frame.minY, screen.frame.height * 0.55, "more than half of the picture stays free")
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        for key in ["h", "i", "切换电脑输入法"] { app.buttons[key].firstMatch.tap() }
        pick("快捷键")
        shot("08-low-shortcuts")
        app.buttons["复制"].firstMatch.tap()
        pick("输入法")
        wait(0.6)
        shot("09-system-keyboard")
        XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        pick("电脑键盘")
        XCTAssert(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        close.tap()
        wait(0.6)

        // Upright the picture is as tall as the phone and is moved sideways. The app turned
        // by itself; a phone that counts as upright already would not turn back.
        XCUIDevice.shared.orientation = .landscapeLeft
        wait(1)
        XCUIDevice.shared.orientation = .portrait
        wait(2.5)
        shot("10-upright")
        at(0.8, 0.5).press(forDuration: 0.02, thenDragTo: at(0.2, 0.51))
        wait(1.5)
        shot("11-upright-moved")
        at(0.5, 0.6).press(forDuration: 0.02, thenDragTo: at(0.51, 0.35))
        wait(1.5)
        screen.pinch(withScale: 0.2, velocity: -2)
        wait(0.8)
        shot("12-upright-whole")
        screen.pinch(withScale: 5, velocity: 3)
        wait(0.8)
        ball.tap()
        wait(0.6)
        shot("13-panel-upright")
        app.buttons["键盘"].firstMatch.tap()
        XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 3), "upright the system's keyboard has room")
        app.typeText("hello")
        wait(0.8)
        shot("14-keyboard-upright")
        pick("电脑键盘")
        wait(0.5)
        shot("15-full-upright")
        // Turned while open: each way of holding the phone has its own keyboard.
        XCUIDevice.shared.orientation = .landscapeLeft
        wait(2.5)
        shot("16-turned-with-keyboard")
        close.tap()
        wait(0.6)

        ball.tap()
        wait(0.8)
        app.buttons["disconnect"].tap()
        XCTAssert(ball.waitForNonExistence(timeout: 5))
        wait(1.5)
        shot("18-back")
    }

    private func pick(_ tab: String) {
        app.buttons["keyboardTab"].tap()
        if !app.buttons[tab].waitForExistence(timeout: 2) { app.buttons["keyboardTab"].tap() }
        XCTAssert(app.buttons[tab].waitForExistence(timeout: 2))
        app.buttons[tab].tap()
        wait(0.8)
    }

    /// Changes the displays of the computer the host runs on, and blacks them out.
    func testScreens() throws {
        app.launch()
        XCTAssert(app.buttons["add"].waitForExistence(timeout: 20))
        app.open(URL(string: environment["KADA_LINK"]!)!)
        let enter = app.buttons["enter"], ball = app.buttons["ball"]
        XCTAssert(enter.waitForExistence(timeout: 15))
        XCTAssert(enter.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        // Chosen before entering.
        XCTAssert(app.buttons["隐私屏"].waitForExistence(timeout: 5))
        app.buttons["隐私屏"].tap()
        wait(0.5)
        shot("30-shield-chosen")
        enter.tap()
        // First, as it is gone again after two seconds.
        XCTAssert(app.staticTexts.containing(NSPredicate(format: "label CONTAINS '隐私屏已打开'")).firstMatch.waitForExistence(timeout: 10))
        XCTAssert(ball.waitForExistence(timeout: 10))
        wait(1.5)
        shot("31-shielded")

        ball.tap()
        wait(0.8)
        app.buttons["虚拟屏幕"].firstMatch.tap()
        wait(4)
        shot("32-virtual")
        let extend = app.buttons["当扩展屏"]
        for _ in 0..<4 where !extend.isHittable { app.scrollViews.firstMatch.swipeUp(velocity: .slow); wait(0.4) }
        extend.tap()
        wait(4)
        shot("33-extended")
        let own = app.buttons.containing(NSPredicate(format: "label CONTAINS '主屏'")).firstMatch
        XCTAssert(own.waitForExistence(timeout: 5), "both displays are listed")
        for _ in 0..<4 where !own.isHittable { app.scrollViews.firstMatch.swipeDown(velocity: .slow); wait(0.4) }
        own.tap()
        wait(2.5)
        shot("34-own-again")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).tap()
        wait(0.6)
        ball.tap()
        wait(0.8)
        app.buttons["隐私屏"].firstMatch.tap()
        wait(1.5)
        shot("35-unshielded")
        app.buttons["disconnect"].tap()
        XCTAssert(ball.waitForNonExistence(timeout: 5))
        wait(1.5)
        shot("36-back")
    }

    func testTerminal() throws {
        app.launch()
        XCTAssert(app.buttons["add"].waitForExistence(timeout: 20))
        app.open(URL(string: environment["KADA_LINK"]!)!)
        let open = app.buttons["终端"]
        XCTAssert(open.waitForExistence(timeout: 15))
        XCTAssert(open.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        wait(1)
        shot("40-device")
        open.tap()
        let control = app.buttons["ctrl"], password = app.secureTextFields.firstMatch
        /// "dry-run" is what a dry-run host takes instead of the user's own.
        func unlock(_ word: String = "dry-run") {
            XCTAssert(password.waitForExistence(timeout: 10))
            XCTAssertFalse(control.exists)
            password.tap()
            password.typeText(word + "\n")
        }
        XCTAssert(password.waitForExistence(timeout: 10))
        XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 5), "ready for the password")
        wait(1)
        shot("40-locked")
        unlock("wrong")
        XCTAssert(app.staticTexts["密码不对"].waitForExistence(timeout: 5))
        shot("40-wrong")
        unlock()
        XCTAssert(control.waitForExistence(timeout: 10), "the key bar comes with the shell")
        XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        wait(1)
        shot("41-terminal")

        // What the shell writes to a file here shows that it got the keys.
        let file = URL(fileURLWithPath: environment["KADA_SHOTS"]!).appending(path: "terminal.txt")
        func result(_ expected: String) -> Bool {
            for _ in 0..<40 {
                if (try? String(contentsOf: file, encoding: .utf8))?.contains(expected) == true { return true }
                wait(0.2)
            }
            return false
        }
        try? FileManager.default.removeItem(at: file)
        app.typeText("cd \(file.deletingLastPathComponent().path)\n")
        app.typeText("NAME=kept; echo sum-$((40+2)) | tee terminal.txt\n")
        XCTAssert(result("sum-42"))
        app.typeText("ls -G /; echo 中文宽度对齐; sleep 60\n")
        wait(1)
        control.tap()
        XCTAssert(control.isSelected)
        shot("42-control")
        app.typeText("c")
        wait(0.3)
        XCTAssertFalse(control.isSelected, "⌃ is for one key")
        app.typeText("echo after-$((6*7)) >> terminal.txt\n")
        XCTAssert(result("after-42"), "⌃C ended the sleep")
        // The last command again, with the arrow key.
        app.typeText("echo again-$((5*5)) >> terminal.txt; ")
        app.buttons["Control C"].tap()
        app.typeText("echo up-$((2*4)) >> terminal.txt\n")
        XCTAssert(result("up-8"))

        XCUIDevice.shared.orientation = .landscapeLeft
        wait(1.5)
        app.typeText("stty size\n")
        wait(0.5)
        shot("43-landscape")
        XCUIDevice.shared.orientation = .portrait
        wait(1.5)

        // Away long enough to be suspended, then back in the same shell.
        XCUIDevice.shared.press(.home)
        wait(6)
        app.activate()
        wait(2)
        app.typeText("echo $NAME-$((3*3)) >> terminal.txt\n")
        XCTAssert(result("kept-9"), "the same shell after coming back, without the password")
        shot("44-back")

        // The app on the computer crashes and is started again, see ui-test.sh. The shell doesn't notice.
        let restart = file.deletingLastPathComponent().appending(path: "restart")
        app.typeText("(sleep 1; echo alone-$((5*3)) >> terminal.txt) &\n")
        FileManager.default.createFile(atPath: restart.path, contents: nil)
        XCTAssert(result("alone-15"), "commands go on without the app")
        for _ in 0..<60 where FileManager.default.fileExists(atPath: restart.path) { wait(0.2) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: restart.path), "the host was started again")
        // What is typed before the connection is back goes nowhere.
        XCTAssert((0..<5).contains { _ in
            app.typeText("echo $NAME-$((5*5)) >> terminal.txt\n")
            return result("kept-25")
        }, "the same shell after a crash, without the password")
        XCTAssertFalse(password.exists)
        shot("44-after-crash")
        app.buttons["完成"].tap()
        XCTAssert(open.waitForExistence(timeout: 5))
        XCTAssert(open.wait(for: \.isEnabled, toEqual: true, timeout: 20), "the page of the device is connected again as well")

        // Leaving kept it as well; ending it doesn't. Both ask for the password again.
        open.tap()
        XCTAssert(password.waitForExistence(timeout: 10))
        XCUIDevice.shared.orientation = .landscapeLeft
        wait(1.5)
        shot("45-locked-landscape")
        XCUIDevice.shared.orientation = .portrait
        wait(1.5)
        unlock()
        XCTAssert(control.waitForExistence(timeout: 10))
        wait(1)
        shot("45-again")
        app.typeText("echo $NAME-$((4*4)) >> terminal.txt\n")
        XCTAssert(result("kept-16"), "the same shell after leaving")
        app.buttons["终端选项"].tap()
        app.buttons["结束终端"].firstMatch.tap()
        wait(0.6)
        shot("46-ending")
        app.buttons["结束终端"].firstMatch.tap()
        XCTAssert(app.buttons["再开一个"].waitForExistence(timeout: 5))
        shot("47-ended")
        app.buttons["再开一个"].tap()
        unlock()
        XCTAssert(control.waitForExistence(timeout: 10))
        wait(0.5)
        // It starts in a folder of its own.
        app.typeText("echo new$NAME-$((5*4)) >> \(file.path)\n")
        XCTAssert(result("new-20"), "a new shell")
        app.typeText("exit\n")
        XCTAssert(app.buttons["再开一个"].waitForExistence(timeout: 5))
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
        let file = app.buttons["下载 kada-ui-test.bin"]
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

    /// Over a slow connection, there is time to see how far everything is.
    func testProgressAndPreview() throws {
        app.launch()
        XCTAssert(app.buttons["add"].waitForExistence(timeout: 20))
        app.open(URL(string: environment["KADA_SLOW_LINK"]!)!)
        let files = app.buttons["文件传输"]
        XCTAssert(files.waitForExistence(timeout: 15))
        XCTAssert(app.buttons["enter"].wait(for: \.isEnabled, toEqual: true, timeout: 15))
        files.tap()
        app.buttons["从电脑下载"].tap()
        let start = app.buttons["下载 kada-ui-test.bin"]
        XCTAssert(start.waitForExistence(timeout: 8))
        wait(2)
        shot("30-thumbnails")

        // What was tapped shows how far it is, and so does the bar below.
        start.tap()
        func says(_ text: String) -> XCUIElement { app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch }
        XCTAssert(app.buttons["取消下载"].waitForExistence(timeout: 3))
        XCTAssert(says("正在下载 kada-ui-test.bin").waitForExistence(timeout: 3))
        XCTAssert(says("还剩").waitForExistence(timeout: 5))
        shot("31-progress")

        // So do the list of transfers and the page of the computer.
        says("正在下载").tap()
        let browse = app.buttons["从电脑下载"]
        XCTAssert(browse.waitForExistence(timeout: 5))
        wait(1)
        shot("32-transfers")
        app.buttons["完成"].tap()
        let tile = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '传输中'")).firstMatch
        XCTAssert(tile.waitForExistence(timeout: 5))
        shot("33-device")

        // A tap on the ring gives up.
        tile.tap()
        XCTAssert(browse.waitForExistence(timeout: 5))
        browse.tap()
        XCTAssert(app.buttons["取消下载"].waitForExistence(timeout: 5))
        app.buttons["取消下载"].tap()
        XCTAssert(says("正在下载").waitForNonExistence(timeout: 5))
        XCTAssert(start.waitForExistence(timeout: 5))

        // A picture of the file before anything is downloaded.
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'kada-ui-test.jpg'")).firstMatch.tap()
        XCTAssert(app.images["预览"].waitForExistence(timeout: 10), app.debugDescription)
        wait(2)
        shot("34-preview")
        app.buttons["下载"].tap()
        XCTAssert(app.buttons["取消"].waitForExistence(timeout: 3))
        wait(0.5)
        shot("35-preview-progress")
        // It opens by itself once it is here. The first time, the system has to start its viewer.
        XCTAssert(app.buttons["取消"].waitForNonExistence(timeout: 40))
        XCTAssert(showsPicture(within: 20), "the downloaded picture is on the screen")
        shot("36-opened")
        closePreview(app)
        XCTAssert(app.buttons["打开"].waitForExistence(timeout: 5), app.debugDescription)
        shot("37-downloaded")
        app.buttons["打开"].tap()
        XCTAssert(showsPicture(within: 8), "it opens again")
        shot("37-opened-again")
        closePreview(app)
        XCTAssert(app.buttons["打开"].waitForExistence(timeout: 5), app.debugDescription)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssert(app.images["已下载"].waitForExistence(timeout: 5), app.debugDescription)
        shot("38-row")
    }

    /// Waits until the middle of the screen is no longer blank in the system's viewer.
    private func showsPicture(within seconds: Double) -> Bool {
        let began = Date.now, viewer = XCUIApplication().otherElements["QLPreviewControllerView"].firstMatch
        guard viewer.waitForExistence(timeout: seconds) else { shot("36-no-viewer"); return false }
        // Until it has slid in, the page below it shows.
        wait(0.6)
        while Date.now.timeIntervalSince(began) < seconds {
            if let image = XCUIScreen.main.screenshot().image.cgImage, let middle = image.cropping(to: CGRect(x: image.width / 2 - 40, y: image.height / 2 - 40, width: 80, height: 80)) {
                var pixel = [UInt8](repeating: 0, count: 4)
                CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?
                    .draw(middle, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                let light = pixel[0..<3].map(Int.init).reduce(0, +)
                if light > 30, light < 720 { print("picture after \(Date.now.timeIntervalSince(began)) s"); return true }
            }
            wait(0.2)
        }
        shot("36-blank")
        return false
    }

    /// The system hides its buttons once the picture is there; a tap on it brings them back.
    private func closePreview(_ app: XCUIApplication) {
        let done = app.buttons["QLOverlayDoneButtonAccessibilityIdentifier"]
        for _ in 0..<4 where !(done.exists && done.isHittable) {
            app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            wait(1.5)
        }
        done.tap()
    }
}
