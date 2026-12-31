import XCTest

@MainActor final class WorkflowTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    private func launch(chinese: Bool = false, large: Bool = false) {
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", chinese ? "(zh-Hans)" : "(en)",
                               "-AppleLocale", chinese ? "zh_CN" : "en_US"]
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"] }
        app.launch()
        XCTAssertTrue(element("input.camera").waitForExistence(timeout: 20))
    }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func tap(_ id: String, timeout: Double = 6, file: StaticString = #filePath, line: UInt = #line) {
        let value = element(id)
        XCTAssertTrue(value.waitForExistence(timeout: timeout), "Missing \(id)", file: file, line: line)
        value.tap()
    }

    private func tab(_ label: String) {
        let phone = app.tabBars.buttons[label].firstMatch
        let button = phone.exists ? phone : app.buttons[label].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 6), "No tab for \(label)")
        button.tap()
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testTranslationNavigation() {
        launch(chinese: true)
        capture("01-Translate")
        XCTAssertFalse(app.staticTexts["旅行问答"].exists)
        let source = element("pair.source")
        let target = element("pair.target")
        let original = source.value as? String
        let to = target.value as? String
        XCTAssertNotEqual(original, to)
        tap("pair.swap")
        XCTAssertEqual(target.value as? String, original)
        tap("pair.swap")
        XCTAssertEqual(source.value as? String, original)
        tap("pair.target")
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 5))
        capture("02-Languages")
        app.buttons["关闭"].firstMatch.tap()
        tap("history.open")
        XCTAssertTrue(app.navigationBars["记录"].waitForExistence(timeout: 5))
        capture("03-History")
        app.buttons["关闭"].firstMatch.tap()
        tap("settings.open")
        XCTAssertTrue(element("settings.text").waitForExistence(timeout: 5))
        capture("04-Settings")
        tap("settings.speech")
        XCTAssertTrue(element("engine.SpeechEngine").waitForExistence(timeout: 5))
        tap("settings.save")
        tap("settings.open")
        tap("settings.youtube")
        XCTAssertTrue(element("youtube.key").waitForExistence(timeout: 5))
        XCTAssertTrue(element("youtube.model").exists)
        tap("settings.save")
        tab("对话")
        XCTAssertTrue(element("live.start").waitForExistence(timeout: 5))
        capture("05-Conversation")
        tap("live.face")
        capture("06-FaceToFace")
        tab("视频")
        XCTAssertTrue(element("video.import.youtube").waitForExistence(timeout: 5))
        capture("07-Video")
        tab("单词本")
        XCTAssertTrue(element("words.add").waitForExistence(timeout: 5))
        capture("08-Words")
    }

    func testAddWordAndReview() {
        launch()
        tab("Words")
        tap("words.add")
        let term = element("word.term")
        XCTAssertTrue(term.waitForExistence(timeout: 5))
        let sample = "platform " + String(UUID().uuidString.prefix(6))
        term.tap()
        term.typeText(sample)
        let meaning = element("word.meaning")
        meaning.tap()
        meaning.typeText("a raised surface beside a train")
        capture("09-WordEditor")
        tap("word.commit")
        XCTAssertTrue(app.staticTexts[sample].waitForExistence(timeout: 5))
        capture("10-WordList")
        tap("words.review")
        tap("review.reveal")
        capture("11-Review")
        tap("review.pass")
        if app.buttons["Close"].firstMatch.waitForExistence(timeout: 2) { app.buttons["Close"].firstMatch.tap() }
        XCTAssertTrue(app.staticTexts[sample].waitForExistence(timeout: 6))
        app.staticTexts[sample].swipeLeft()
        app.buttons["Delete"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts[sample].waitForNonExistence(timeout: 4))
    }

    func testCaptionImportAndPractice() {
        launch()
        tab("Video")
        tap("video.import.paste")
        let field = element("video.transcript")
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        field.tap()
        field.typeText("0:00 This is a library.\n0:03 The train leaves at noon.\n0:05 See you tomorrow.")
        capture("12-TranscriptInput")
        tap("video.open")
        XCTAssertTrue(element("caption.0").waitForExistence(timeout: 12))
        capture("13-CaptionList")
        tap("caption.practice")
        XCTAssertTrue(element("shadow.record").waitForExistence(timeout: 5))
        capture("14-Shadowing")
    }

    func testLargeTypeAndCameraFallback() {
        launch(chinese: true, large: true)
        capture("15-Translate-Large")
        #if targetEnvironment(simulator)
        tap("input.camera")
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 6))
        capture("16-CameraUnavailable")
        app.alerts.buttons["取消"].firstMatch.tap()
        XCTAssertTrue(element("input.album").exists)
        #endif
    }
}

#if targetEnvironment(simulator)
extension WorkflowTests {
    /// Each pairing test requests a fresh link and can run by itself.
    private func launchAndPair() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let fixtures = root.appending(path: ".build/patter-ios/fixtures")
        let device = ProcessInfo.processInfo.environment["SIMULATOR_UDID"]
        let marker = try? String(contentsOf: fixtures.appending(path: "mac-test.ready"), encoding: .utf8)
        try XCTSkipUnless(device != nil && marker == device, "Run scripts/ios-paired-test to test real Mac models.")

        launch(chinese: true)
        try Data().write(to: fixtures.appending(path: "pair.request"))
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let openAction = NSPredicate(format: "label IN %@", ["打开", "Open"])
        let confirm = springboard.buttons.matching(openAction).firstMatch
        if confirm.waitForExistence(timeout: 8) { confirm.tap() }
        else if app.alerts.buttons.matching(openAction).firstMatch.exists { app.alerts.buttons.matching(openAction).firstMatch.tap() }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        let button = app.buttons["mac.pair"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 25))
        XCTAssertTrue(element("mac.dismiss").exists)
        // A deep link can begin presenting a sheet before the system
        // finishes reactivating the scene and moving the form into place.
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true AND enabled == true"),
                                              object: button)
        wait(for: [ready], timeout: 12)
        button.tap()
        XCTAssertTrue(app.staticTexts["连接已验证"].waitForExistence(timeout: 25))
        tap("settings.save")
        XCTAssertTrue(element("settings.save").waitForNonExistence(timeout: 10))
    }

    func testPairedMac() throws {
        try launchAndPair()
        tap("pair.source")
        tap("language.en")
        tap("pair.target")
        tap("language.zh-Hans")
        let input = element("text.input")
        input.tap()
        let tutorial = app.buttons.matching(NSPredicate(format: "label IN %@", ["Continue", "继续"])).firstMatch
        if tutorial.waitForExistence(timeout: 2) { tutorial.tap() }
        input.typeText("The train leaves at noon.")
        respondToSharing("允许发送文字？", allow: true)
        // Let the remote result replace the progress indicator before
        // dismissing the keyboard and transitioning the glass toolbar.
        XCTAssertTrue(element("word.save").waitForExistence(timeout: 25))
        XCTAssertTrue(element("result.text").label.contains("午"))
        let done = element("text.dismiss")
        if done.waitForExistence(timeout: 3) { done.tap() }
        capture("20-Translated")
        tap("word.save")
        XCTAssertTrue(app.buttons["train"].firstMatch.waitForExistence(timeout: 8))
        app.buttons["train"].firstMatch.tap()
        // On iPadOS 26 the navigation item's outer accessibility element
        // stays enabled while its Save button waits for the Mac. Check the
        // actual selected term and translation before interacting with it.
        let term = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'train'"),
                                             object: element("word.term"))
        let meaning = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS '车'"),
                                                object: element("word.meaning"))
        wait(for: [term, meaning], timeout: 35)
        XCTAssertTrue(element("word.lookup").waitForExistence(timeout: 6))
        let saved = app.buttons["word.commit"].firstMatch
        let canSave = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true AND enabled == true"), object: saved)
        wait(for: [canSave], timeout: 20)
        capture("21-SelectWord")
        saved.tap()
        XCTAssertTrue(saved.waitForNonExistence(timeout: 8))
        tap("text.clear")
        tap("pair.source")
        tap("language.zh-Hans")
        tap("pair.target")
        tap("language.ja")
        tap("input.album")
        pickFixture()
        let overlay = element("photo.line.0")
        XCTAssertTrue(overlay.waitForExistence(timeout: 20))
        let price = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'photo.line.' AND value CONTAINS '450'")).firstMatch
        XCTAssertTrue(price.waitForExistence(timeout: 30))
        capture("22-Menu")
        app.buttons["原图"].firstMatch.tap()
        XCTAssertTrue(app.buttons["译文"].firstMatch.waitForExistence(timeout: 4))
        capture("23-Original")
        app.buttons["译文"].firstMatch.tap()
        tap("photo.expand")
        XCTAssertFalse(element("photo.mode").exists)
        let before = price.frame.width
        price.doubleTap()
        XCTAssertGreaterThan(price.frame.width, before * 1.5)
        XCTAssertTrue(element("photo.expand").isHittable)
        capture("28-Zoom")
        price.tap()
        XCTAssertTrue(element("word.save").waitForExistence(timeout: 5))
        XCTAssertTrue(element("result.text").label.contains("450"))
        tap("line.correct")
        let value = element("correct.result")
        XCTAssertTrue(value.waitForExistence(timeout: 6))
        value.tap()
        value.typeKey("a", modifierFlags: .command)
        value.typeText("450 JPY")
        capture("34-CorrectPhoto")
        tap("correct.apply")
        let updated = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'photo.line.' AND value == '450 JPY'")).firstMatch
        XCTAssertTrue(updated.waitForExistence(timeout: 6))
        tap("photo.expand")
        XCTAssertTrue(element("photo.mode").waitForExistence(timeout: 4))
        app.buttons["逐行"].firstMatch.tap()
        capture("24-Lines")
        tap("photo.share")
        XCTAssertTrue(element("photo.share.image").waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["译文文字"].firstMatch.exists)
        capture("33-ShareImage")
        // Dismiss the menu outside its bounds without sending the fixture.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.14)).tap()
        XCTAssertTrue(element("photo.share.image").waitForNonExistence(timeout: 6))
        app.navigationBars.buttons.firstMatch.tap()
        tab("单词本")
        XCTAssertTrue(app.staticTexts["train"].firstMatch.waitForExistence(timeout: 6))
        capture("25-Words")
        tab("视频")
        tap("video.import.library")
        pickFixture()
        respondToSharing("发送文件中的声音？", allow: true)
        XCTAssertTrue(element("caption.0").waitForExistence(timeout: 35))
        let translated = app.buttons.matching(NSPredicate(format: "identifier == 'caption.0' AND label CONTAINS '站'")).firstMatch
        XCTAssertTrue(translated.waitForExistence(timeout: 20))
        capture("26-BilingualVideo")
        tap("caption.practice")
        XCTAssertTrue(element("shadow.record").waitForExistence(timeout: 5))
        capture("27-Shadowing")
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(element("shadow.record").waitForExistence(timeout: 8))
        capture("29-Landscape")
        XCUIDevice.shared.orientation = .portrait
        tap("practice.more")
        tap("caption.edit")
        let line = element("correct.source")
        XCTAssertTrue(line.waitForExistence(timeout: 6))
        line.tap()
        line.typeKey("a", modifierFlags: .command)
        line.typeText("The train leaves at noon.")
        tap("correct.translate")
        let newTranslation = element("correct.result")
        let refreshed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS '午'"),
                                                  object: newTranslation)
        wait(for: [refreshed], timeout: 25)
        capture("35-EditSubtitle")
        tap("correct.apply")
        XCTAssertTrue(app.staticTexts["The train leaves at noon."].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(element("shadow.record").exists)
    }

    private func respondToSharing(_ title: String, allow: Bool) {
        // The alert enters the accessibility tree before the animation
        // finishes, particularly when leaving the Photos picker.
        let alert = app.alerts[title].firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 50))
        let localOrigin = NSPredicate(format: "label CONTAINS %@", "https://127.0.0.1:")
        XCTAssertTrue(alert.staticTexts.matching(localOrigin).firstMatch.exists)
        let action = alert.buttons[allow ? "本次使用期间允许" : "不发送"].firstMatch
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true AND enabled == true"),
                                              object: action)
        wait(for: [ready], timeout: 10)
        action.tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 8))
    }

    private func pickFixture() {
        // The newest photo/movie is our fixture. On iOS 26 the thumbnail
        // image is visible but its containing picker cell handles the tap.
        let thumbnail = app.images.matching(identifier: "PXGGridLayout-Info").firstMatch
        let asset = thumbnail.waitForExistence(timeout: 15) ? thumbnail : app.cells.firstMatch
        XCTAssertTrue(asset.exists)
        if asset.isHittable { asset.tap(); return }
        let loading = app.activityIndicators.firstMatch
        XCTAssertTrue(loading.waitForNonExistence(timeout: 25))
        let rect = asset.frame.intersection(app.frame)
        XCTAssertFalse(rect.isEmpty)
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: rect.midX - app.frame.minX, dy: rect.midY - app.frame.minY)).tap()
    }

    func testYouTubePlayer() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appending(path: ".build/patter-ios/fixtures/youtube-test.ready")
        let marker = try? String(contentsOf: file, encoding: .utf8)
        try XCTSkipUnless(marker != nil && marker == ProcessInfo.processInfo.environment["SIMULATOR_UDID"],
                          "Enable the optional YouTube integration test.")
        try launchAndPair()
        tab("视频")
        tap("video.import.youtube")
        let url = element("video.url")
        XCTAssertTrue(url.waitForExistence(timeout: 10))
        url.tap()
        url.typeText("https://youtu.be/jNQXAC9IVRw")
        let field = element("video.transcript")
        field.tap()
        field.typeText("0:00 At the zoo.\n0:07 Look at the elephants.")
        tap("video.open")
        respondToSharing("允许发送文字？", allow: false)
        XCTAssertTrue(element("caption.0").label.contains("At the zoo."))
        let retry = app.buttons["重试"].firstMatch
        XCTAssertTrue(retry.waitForExistence(timeout: 50))
        retry.tap()
        respondToSharing("允许发送文字？", allow: true)
        for (index, noun) in ["动物园", "象"].enumerated() {
            let translated = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@",
                                                              "caption.\(index)", noun)).firstMatch
            XCTAssertTrue(translated.waitForExistence(timeout: 25), "No translation for cue \(index)")
        }
        // Check readiness and the subtitle workflow without starting playback.
        let reload = element("video.reload")
        func waitForPlayer() -> Bool {
            let settled = app.descendants(matching: .any).matching(NSPredicate(
                format: "(identifier == 'video.play' AND enabled == true) OR identifier == 'video.reload'"
            )).firstMatch
            XCTAssertTrue(settled.waitForExistence(timeout: 45))
            if reload.exists {
                XCTAssertTrue(element("video.external").exists)
                XCTAssertTrue(element("caption.1").label.contains("象"))
                return false
            }
            return element("video.play").isEnabled
        }
        var ready = waitForPlayer()
        if !ready {
            capture("36-PlayerUnavailable")
            reload.tap()
            ready = waitForPlayer()
        }
        capture("30-YouTube")
        tap("caption.practice")
        XCTAssertTrue(element("shadow.record").waitForExistence(timeout: 8))
        tap("practice.more")
        tap("lesson.save")
        XCTAssertTrue(element("lesson.title").waitForExistence(timeout: 5))
        capture("31-SavePractice")
        tap("lesson.commit")
        XCTAssertTrue(element("lesson.commit").waitForNonExistence(timeout: 8))
        app.terminate()
        launch(chinese: true)
        tab("视频")
        let saved = element("lesson.open")
        XCTAssertTrue(saved.waitForExistence(timeout: 8))
        XCTAssertTrue(saved.isHittable, "Most recent saved practice should be immediately accessible.")
        capture("32-SavedPractice")
        saved.tap()
        XCTAssertTrue(element("caption.1").waitForExistence(timeout: 8))
        XCTAssertTrue(element("caption.1").label.contains("象"))
        XCTAssertFalse(app.alerts.firstMatch.exists)
        app.navigationBars.buttons.firstMatch.tap()
        tap("lesson.toggle")
        let remove = element("lesson.delete")
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        if !remove.isHittable { app.swipeUp() }
        remove.tap()
        app.buttons["删除"].firstMatch.tap()
        XCTAssertTrue(saved.waitForNonExistence(timeout: 5))
        // Check the rest of the practice workflow even when the player fails.
        // A successful fallback is still a failure of the live embed check.
        XCTAssertTrue(ready, "The official YouTube player did not become ready.")
    }
}
#endif
