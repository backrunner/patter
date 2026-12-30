import AppKit
import Carbon
import PatterLanguageKit
import XCTest
@testable import Patter

@MainActor
final class QuickTranslateTests: XCTestCase {
    private var savedStandardLearned: Any?

    override func setUp() {
        super.setUp()
        savedStandardLearned = UserDefaults.standard.object(forKey: TranslationDirection.learnedKey)
        UserDefaults.standard.removeObject(forKey: TranslationDirection.learnedKey)
    }

    override func tearDown() {
        if let savedStandardLearned {
            UserDefaults.standard.set(savedStandardLearned, forKey: TranslationDirection.learnedKey)
        } else {
            UserDefaults.standard.removeObject(forKey: TranslationDirection.learnedKey)
        }
        savedStandardLearned = nil
        super.tearDown()
    }
    func testDirectionFollowsTheTwoLanguagesOfTheUser() {
        let suiteName = "patter.test.direction.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        func target(_ text: String, _ primary: String, _ second: String) -> String {
            TranslationDirection.resolve(text, primary: primary, second: second, defaults: defaults).target
        }
        XCTAssertEqual(target("The library opens on Friday for every reader.", "zh-Hans", "English"), "zh-Hans")
        XCTAssertEqual(target("图书馆周五开放，欢迎大家来借书。", "zh-Hans", "English"), "English")
        XCTAssertEqual(target("圖書館週五開放，歡迎大家來借書。", "zh-Hans", "English"), "zh-Hans", "the other written form is converted")
        XCTAssertEqual(target("図書館は金曜日に開きます。", "zh-Hans", "English"), "zh-Hans")
        XCTAssertEqual(target("The library opens on Friday for every reader.", "English", "Japanese"), "Japanese")
        XCTAssertNotEqual(TranslationDirection.defaultSecond(for: "English", defaults), "English")
        XCTAssertEqual(TranslationDirection.defaultSecond(for: "zh-Hans", defaults), "English")
    }

    func testPrimaryLanguageAccuratelyResolvesMixedChineseEnglishAndNoise() {
        let suiteName = "patter.test.mixed.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("zh-Hans", forKey: "screenTargetLanguage")

        // Chinese matrix sentences embedding technical terms, acronyms, proper nouns, code, paths, and URLs:
        let chineseDominant = [
            "对于输入内容的语言识别，存在 Markdown 和 JSON 的时候我们会有错误判断",
            "使用 GitHub Actions 部署 React Native 应用到 App Store",
            "今天 PM 让我们把 iOS 和 macOS 端的 SDK API 文档更新成 PDF",
            "帮我 check 一下这个 PR",
            "我刚 push 了 commit 到 main branch",
            "这个 bug 很难 debug，需要 fix 一下",
            "运行 `swift test --filter QuickTranslateTests` 时在 /Volumes/BRData/projects/patter 报错了，详见 https://github.com/example/patter/issues/42",
            "买了一件T恤，去A座开会，顺便测一下5G网速",
            "Hello, 今天下午三点我们在三楼会议室讨论新版本方案。",
        ]
        for sentence in chineseDominant {
            XCTAssertEqual(LanguageDetection.primaryLanguage(in: sentence), "Chinese", sentence)
            let direction = TranslationDirection.resolve(
                sentence,
                primary: "zh-Hans",
                second: TranslationDirection.second(for: "zh-Hans", defaults),
                defaults: defaults
            )
            XCTAssertEqual(direction.target, "English", "Chinese-dominant mixed text should translate to English: \(sentence)")
        }

        // English matrix sentences embedding Chinese terms, names, or greetings:
        let englishDominant = [
            "Please ask 张三 to update the 接口文档 before Friday's release.",
            "I pushed the 代码 to main",
            "The word 你好 means hello in Chinese.",
            "We decided to postpone the release until next Tuesday (下周二).",
            "他说：The library will be open on Friday for every reader in town. 然后离开。",
            "你好，could you send me the updated design document before tomorrow's meeting?",
            "QuickTranslatorViewController",
            "Application Services",
        ]
        for sentence in englishDominant {
            XCTAssertEqual(LanguageDetection.primaryLanguage(in: sentence), "English", sentence)
            let direction = TranslationDirection.resolve(
                sentence,
                primary: "zh-Hans",
                second: TranslationDirection.second(for: "zh-Hans", defaults),
                defaults: defaults
            )
            XCTAssertEqual(direction.target, "zh-Hans", "English-dominant mixed text should translate to zh-Hans: \(sentence)")
        }

        // Other multilingual & noise edge cases:
        XCTAssertEqual(LanguageDetection.primaryLanguage(in: "明日の sprint review で GitHub Actions の設定を確認します"), "Japanese")
        XCTAssertEqual(LanguageDetection.primaryLanguage(in: "東京大学医学部附属病院に行きました。"), "Japanese")
        XCTAssertEqual(LanguageDetection.primaryLanguage(in: "今天天气很好ですね"), "Chinese")
        XCTAssertEqual(LanguageDetection.primaryLanguage(in: "我们明天下午三点在会议室见，はい。"), "Chinese")
        XCTAssertEqual(LanguageDetection.primaryLanguage(in: "내일 GitHub Actions 배포 일정을 확인해 주세요."), "Korean")
        XCTAssertEqual(LanguageDetection.primaryLanguage(in: "Nous utilisons GitHub Actions et React Native pour déployer notre application."), "French")
        XCTAssertEqual(LanguageDetection.primaryLanguage(in: "Hi! ¿Puedes enviarme el documento actualizado antes de la reunión de mañana?"), "Spanish")
        XCTAssertNil(LanguageDetection.primaryLanguage(in: "12345"))
        XCTAssertNil(LanguageDetection.primaryLanguage(in: "https://example.com/library"))
        XCTAssertNil(LanguageDetection.primaryLanguage(in: "package.json"))
    }

    func testFixedTargetOnlyChangesForMatchingInputAndResetsAfterSession() async throws {
        let suiteName = "patter.test.fixed.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("zh-Hans", forKey: "screenTargetLanguage")
        defaults.set("Japanese", forKey: TranslationDirection.secondKey)
        let model = QuickTranslator(defaults: defaults, translate: { _, target, _, _, _ in target })
        model.source = ""
        model.target = "zh-Hans"
        model.show("图书馆周五开放，欢迎大家来借书。", origin: .typed)
        try await wait { model.output == "Japanese" }
        XCTAssertEqual(model.direction?.target, "Japanese")
        XCTAssertNil(defaults.string(forKey: "quickTarget"), "manual target is transient and not pinned permanently")
        model.input = "The library opens on Friday for every reader."
        model.edited()
        try await wait { model.output == "zh-Hans" }
        XCTAssertEqual(model.resolved("圖書館週五開放，歡迎大家來借書。").target, "zh-Hans")
        XCTAssertEqual(model.resolved("图书馆开放了。The library is open.").target, "zh-Hans")
        XCTAssertEqual(model.resolved("12345").target, "zh-Hans")

        model.target = "English"
        try await wait { !model.pending && !model.busy }
        XCTAssertEqual(model.resolved(model.input).target, "zh-Hans")
        XCTAssertEqual(model.resolved("Hello world!").target, "zh-Hans")
        XCTAssertEqual(model.resolved("I am fine.").target, "zh-Hans")
        XCTAssertEqual(model.resolved("I love you").target, "zh-Hans")
        XCTAssertEqual(model.resolved("Please check 接口文档 before Friday.").target, "zh-Hans")
        XCTAssertEqual(model.resolved("Bonjour tout le monde.").target, "English")
        XCTAssertEqual(model.resolved("图书馆开放了。").target, "English")
        XCTAssertEqual(model.resolved("帮我 check 一下这个 PR").target, "English")
        model.source = "en-US"
        XCTAssertEqual(model.resolved("OK").target, "zh-Hans")
        model.source = "Chinese"
        model.target = "zh-Hans"
        XCTAssertEqual(model.resolved("欢迎").target, "Japanese")
        XCTAssertEqual(model.resolved("歡迎").target, "zh-Hans")

        // Closing or clearing returns manual overrides back to Automatic.
        model.windowClosed()
        XCTAssertEqual(model.target, "")
        XCTAssertEqual(model.source, "")

        model.target = "French"
        model.input = ""
        model.edited()
        XCTAssertEqual(model.target, "", "clearing input text back to empty resets manual target to Automatic")
        model.clear()
    }

    func testAdaptiveTargetLearningWithMisclickRevertDraftDedupAndDecay() async throws {
        let suiteName = "patter.test.learning.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("zh-Hans", forKey: "screenTargetLanguage")

        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let model = QuickTranslator(
            defaults: defaults,
            translate: { text, target, _, _, _ in "\(text)->\(target)" },
            clock: { now }
        )

        // Default target for Chinese input starts as English.
        XCTAssertEqual(TranslationDirection.second(for: "zh-Hans", defaults, now: now), "English")
        XCTAssertEqual(model.resolved("今天我们需要检查 API 接口").target, "English")

        // 1st session: progressive typing of one draft + misclick French -> corrected to Japanese counts as 1 Japanese use.
        model.target = "Japanese"
        model.show("今天下午", origin: .typed)
        try await wait { model.output == "今天下午->Japanese" && !model.busy }
        model.input = "今天下午三点在会议室开会"
        model.edited()
        try await wait { model.output == "今天下午三点在会议室开会->Japanese" && !model.busy }
        // Simulate accidental switch to French then back to Japanese on the exact same text:
        model.target = "French"
        try await wait { model.output == "今天下午三点在会议室开会->French" && !model.busy }
        model.target = "Japanese"
        try await wait { model.output == "今天下午三点在会议室开会->Japanese" && !model.busy }
        model.windowClosed()
        XCTAssertEqual(model.target, "")
        XCTAssertEqual(TranslationDirection.second(for: "zh-Hans", defaults, now: now), "English", "1 manual use must not hijack default")

        // 2nd distinct session: still below threshold (2.0 < 2.5).
        model.target = "Japanese"
        model.show("请查收更新后的设计文档", origin: .typed)
        try await wait { model.output == "请查收更新后的设计文档->Japanese" && !model.busy }
        // Swap back-translation must not count as a manual preference for Chinese/Japanese.
        model.swap()
        try await wait { !model.busy && !model.pending }
        model.windowClosed()
        XCTAssertEqual(TranslationDirection.second(for: "zh-Hans", defaults, now: now), "English", "2 manual uses stay on English")

        // 3rd distinct session: crosses threshold (3.0 >= 2.5) -> Automatic mode learns Japanese!
        model.target = "Japanese"
        model.show("下周二我们准备发布新版本", origin: .typed)
        try await wait { model.output == "下周二我们准备发布新版本->Japanese" && !model.busy }
        model.windowClosed()
        XCTAssertEqual(model.target, "")
        XCTAssertEqual(TranslationDirection.second(for: "zh-Hans", defaults, now: now), "Japanese")

        // Now in Automatic mode (target == ""), mixed Chinese+English automatically points to Japanese,
        // while English input still translates back to zh-Hans!
        model.show("帮我 review 一下这个 PR 的代码", origin: .selection("Xcode"))
        try await wait { model.output == "帮我 review 一下这个 PR 的代码->Japanese" && !model.busy }
        XCTAssertEqual(model.direction?.target, "Japanese")
        XCTAssertEqual(
            TranslationDirection.resolve(
                "Please ask 张三 to review this pull request.",
                primary: "zh-Hans",
                second: TranslationDirection.second(for: "zh-Hans", defaults, now: now),
                defaults: defaults,
                now: now
            ).target,
            "zh-Hans"
        )

        // Exponential decay: 60 days later (~4.3 half-lives), 3 manual selections of Korean overtake decayed Japanese.
        now = now.addingTimeInterval(60 * 86_400)
        for phrase in ["第一条韩语测试消息", "第二条韩语测试消息", "第三条韩语测试消息"] {
            model.target = "Korean"
            model.show(phrase, origin: .typed)
            try await wait { model.output == "\(phrase)->Korean" && !model.busy }
            model.windowClosed()
        }
        XCTAssertEqual(TranslationDirection.second(for: "zh-Hans", defaults, now: now), "Korean")

        // Per-source foreign learning: repeatedly manually translating Japanese -> English teaches that pair
        // while keeping English -> zh-Hans and zh-Hans -> Korean independent.
        for jaPhrase in ["図書館は金曜日に開きます。", "明日の十時に会議室で会いましょう。", "新しい設計書を確認してください。"] {
            model.target = "English"
            model.show(jaPhrase, origin: .selection("Safari"))
            try await wait { model.output == "\(jaPhrase)->English" && !model.busy }
            model.windowClosed()
        }
        XCTAssertEqual(model.resolved("来週の月曜日にリリースします。").target, "English")
        XCTAssertEqual(model.resolved("The library opens on Friday.").target, "zh-Hans")
        XCTAssertEqual(model.resolved("下周一发布新版本").target, "Korean")
    }

    func testOldPartialsAndSwapCannotReplaceANewerTranslation() async throws {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: "quickTarget"), source = defaults.object(forKey: "quickSource")
        defer { defaults.set(saved, forKey: "quickTarget"); defaults.set(source, forKey: "quickSource") }
        var partials = [(String) -> Void]()
        let model = QuickTranslator { _, target, _, _, partial in
            partials.append(partial)
            if partials.count > 1 { try await Task.sleep(for: .seconds(5)) }
            return target
        }
        defer { model.clear() }
        model.source = ""
        model.target = "Japanese"
        model.show("The library opens on Friday.", origin: .typed)
        try await wait { model.output == "Japanese" }
        model.target = "French"
        try await wait { partials.count == 2 }
        guard partials.count == 2 else { return }
        partials[1]("La bibliothèque")
        try await wait { model.output == "La bibliothèque" }
        partials[0]("古い訳")
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(model.output, "La bibliothèque")
        model.swap()
        XCTAssertEqual(model.input, "The library opens on Friday.")
    }

    func testKeyCombinationsRoundTripAndNeedAModifier() throws {
        for action in ScreenShortcuts.Action.allCases {
            XCTAssertEqual(KeyCombination(stored: action.standard.stored), action.standard)
        }
        XCTAssertEqual(Set(ScreenShortcuts.Action.allCases.map(\.standard.stored)).count, ScreenShortcuts.Action.allCases.count)
        XCTAssertNil(KeyCombination(stored: ""))
        func press(_ flags: NSEvent.ModifierFlags) throws -> KeyCombination? {
            KeyCombination(event: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                                                 characters: "d", charactersIgnoringModifiers: "d", isARepeat: false, keyCode: UInt16(kVK_ANSI_D))))
        }
        XCTAssertNil(try press([])); XCTAssertNil(try press([.shift]))
        XCTAssertEqual(try press([.control, .option]), ScreenShortcuts.Action.quick.standard)
    }

    func testClipboardRefusesSecretsAndIsGivenBack() throws {
        let board = NSPasteboard(name: .init("patter-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents(); board.setString("Bonjour", forType: .string)
        XCTAssertEqual(try PasteboardExchange.text(board), "Bonjour")
        let saved = PasteboardExchange.snapshot(board)
        board.clearContents(); board.setString("borrowed", forType: .string)
        let change = board.changeCount
        PasteboardExchange.restore(saved, over: change, board)
        XCTAssertEqual(board.string(forType: .string), "Bonjour")
        board.clearContents(); board.setString("newer copy", forType: .string)
        PasteboardExchange.restore(saved, over: change, board)
        XCTAssertEqual(board.string(forType: .string), "newer copy", "something copied meanwhile is kept")
        board.clearContents(); board.setString("secret", forType: .string)
        board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        XCTAssertThrowsError(try PasteboardExchange.text(board))
    }

    func testReplacementKeepsTheSpacesAroundASelection() {
        XCTAssertEqual(SelectionAccess.keepingOuterWhitespace(of: "  Bonjour \n", "Hello"), "  Hello \n")
        XCTAssertEqual(SelectionAccess.keepingOuterWhitespace(of: "Bonjour", " Hello\n"), "Hello")
    }

    func testServiceRepliesWhileTheCallingAppWaits() throws {
        // The Simplified to Traditional conversion needs no model, but takes the same path across actors.
        let defaults = UserDefaults.standard, saved = defaults.string(forKey: "screenTargetLanguage")
        defaults.set("zh-Hant", forKey: "screenTargetLanguage")
        defer { if let saved { defaults.set(saved, forKey: "screenTargetLanguage") } else { defaults.removeObject(forKey: "screenTargetLanguage") } }
        let board = NSPasteboard(name: .init("patter-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents(); board.setString("  图书馆准备开门，读者可以借书。\n", forType: .string)
        var error: NSString = ""
        let began = Date()
        TranslationServices { _ in }.replaceSelection(board, userData: "", error: &error)
        XCTAssertEqual(board.string(forType: .string), "  圖書館準備開門，讀者可以借書。\n")
        XCTAssertEqual(error, "")
        XCTAssertLessThan(Date().timeIntervalSince(began), 5)
    }

    private func wait(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }

    func testOnlyTheLastTextIsShownAndRepeatsAreFree() async throws {
        var calls: [String] = []
        let model = QuickTranslator { text, target, _, _, _ in
            calls.append(text)
            if text == "slow" { try? await Task.sleep(for: .milliseconds(120)) }
            return "\(text) in \(target)"
        }
        model.show("slow", origin: .typed)
        try await wait { calls == ["slow"] }
        model.show("quick", origin: .clipboard)
        try await wait { !model.busy && model.output.hasPrefix("quick in ") }
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertTrue(model.output.hasPrefix("quick in "), "a late result does not replace a newer one")
        model.show("quick", origin: .typed)
        try await wait { model.output.hasPrefix("quick in ") && !model.busy }
        XCTAssertEqual(calls, ["slow", "quick"])
    }

    func testEditingDropsTheSelectionButOpeningDoesNot() async throws {
        let model = QuickTranslator { text, _, _, _, _ in text.uppercased() }
        model.show("bonjour", origin: .selection("Notes"))
        model.edited()
        XCTAssertEqual(model.origin, .selection("Notes"))
        model.input = "bonsoir"; model.edited()
        XCTAssertEqual(model.origin, .typed)
        try await wait { model.output == "BONSOIR" }
        model.input = String(repeating: "a", count: QuickTranslator.characterLimit + 1); model.refresh()
        XCTAssertNotNil(model.issue)
    }

    func testEditableDestinationSupportsOneClickReplaceAndInsert() async throws {
        var applied: [(InputDestination.Mode, String)] = []
        var shouldFail = false
        let model = QuickTranslator(
            translate: { text, _, _, _, _ in text.uppercased() },
            applyInput: { destination, text, _ in
                if shouldFail { throw SelectionIssue.readOnly }
                applied.append((destination.mode, text))
            }
        )

        // Read-only selection has no destination and cannot insert.
        model.show("bonjour", origin: .selection("Safari"), destination: nil)
        try await wait { model.output == "BONJOUR" && !model.busy }
        let readOnlyAttempt = await model.applyDestination()
        XCTAssertFalse(readOnlyAttempt)
        XCTAssertTrue(applied.isEmpty)

        // Editable selection (e.g. from Services "Translate with Patter" or ⌃⌥T in an input box) supports one-click replace.
        let editable = InputDestination(pid: 42, bundle: "com.apple.Notes", appName: "Notes",
                                        mode: .replaceSelection(source: "bonjour", axSelection: "bonjour"), element: nil)
        model.show("bonjour", origin: .selection("Notes"), app: "com.apple.Notes", destination: editable)
        try await wait { model.output == "BONJOUR" && !model.busy }
        XCTAssertEqual(model.destination?.replacesSelection, true)
        let replaced = await model.applyDestination()
        XCTAssertTrue(replaced)
        XCTAssertEqual(applied.count, 1)
        XCTAssertEqual(applied.first?.0, .replaceSelection(source: "bonjour", axSelection: "bonjour"))
        XCTAssertEqual(applied.first?.1, "BONJOUR")
        // Don't assume that an editor left the cursor there after replacing.
        XCTAssertNil(model.destination)
        let caret = FocusedInput(element: AXUIElementCreateApplication(getpid()), editable: true, settable: true, web: false,
                                 selectedText: nil, selectedRange: CFRange(location: 7, length: 0), bounds: nil)
        model.updateFocus((caret, editable.bundle, editable.pid, editable.appName))
        XCTAssertEqual(model.destination?.mode, .insertAtCursor)

        // Editing a draft must still replace exactly the original selection after translation finishes.
        model.show("salut", origin: .selection("Notes"), app: "com.apple.Notes",
                   destination: InputDestination(pid: 42, bundle: "com.apple.Notes", appName: "Notes",
                                                 mode: .replaceSelection(source: "salut", axSelection: "salut"), element: nil))
        try await wait { model.output == "SALUT" && !model.busy }
        model.input = "bonsoir"; model.edited()
        XCTAssertTrue(model.pending)
        XCTAssertEqual(model.destination?.mode, .replaceSelection(source: "salut", axSelection: "salut"))
        let staleAttempt = await model.applyDestination()
        XCTAssertFalse(staleAttempt, "must not insert stale translation while edit debounce is pending")
        try await wait { model.output == "BONSOIR" && !model.busy && !model.pending }
        let inserted = await model.applyDestination()
        XCTAssertTrue(inserted)
        XCTAssertEqual(applied.last?.0, .replaceSelection(source: "salut", axSelection: "salut"))
        XCTAssertEqual(applied.last?.1, "BONSOIR")
        XCTAssertNil(model.destination)
        model.updateFocus((caret, editable.bundle, editable.pid, editable.appName))
        XCTAssertEqual(model.destination?.mode, .insertAtCursor)

        // Underlying error is surfaced to the user without clearing the translation.
        shouldFail = true
        let failed = await model.applyDestination()
        XCTAssertFalse(failed)
        XCTAssertEqual(model.issue, SelectionIssue.readOnly.localizedDescription)
        XCTAssertNil(model.destination)
        XCTAssertTrue(model.resultReady, "Copy remains available when the field cannot be updated")
    }

    func testActionFollowsVerifiedFocusWithoutRetargetingASelection() async throws {
        let element = AXUIElementCreateApplication(getpid())
        func focus(_ text: String?, at location: Int = 4, editable: Bool = true, pid: pid_t = 42) -> SelectionSource.Focus {
            let input = FocusedInput(element: element, editable: editable, settable: true, web: false, selectedText: text,
                                     selectedRange: CFRange(location: location, length: text?.utf16.count ?? 0), bounds: nil)
            return (input, "fixture", pid, "Editor")
        }
        let model = QuickTranslator { text, _, _, _, _ in text.uppercased() }
        model.show("bonjour", origin: .typed)
        try await wait { model.resultReady }
        model.updateFocus((nil, "fixture", 42, "Editor"))
        XCTAssertNil(model.destination, "Knowing the app name is not enough")
        model.updateFocus(focus(nil, editable: false))
        XCTAssertNil(model.destination)
        model.updateFocus(focus("Hello"))
        XCTAssertTrue(model.destination?.replacesSelection == true)
        model.updateFocus(focus(nil))
        XCTAssertEqual(model.destination?.mode, .insertAtCursor)
        model.updateFocus(focus("other"))
        XCTAssertNil(model.destination)
        model.updateFocus(focus("Hello", at: 12))
        XCTAssertNil(model.destination)
        model.updateFocus(focus("Hello", pid: 54))
        XCTAssertNil(model.destination)
        model.updateFocus(focus("Hello"))
        XCTAssertTrue(model.destination?.replacesSelection == true)
        model.updateFocus(nil)
        XCTAssertNil(model.destination)
        XCTAssertTrue(model.resultReady)
    }

    @MainActor func testProgrammaticClearPreservesSelectionFailureWhenFieldObservesChange() {
        let model = QuickTranslator()
        model.input = "earlier draft"
        model.clear()
        model.report(SelectionIssue.protected)
        model.edited()
        XCTAssertEqual(model.issue, SelectionIssue.protected.localizedDescription)
        XCTAssertFalse(model.resultReady)
    }

    func testTheWindowStaysOnScreenAndClearOfTheSelection() {
        let area = CGRect(x: 0, y: 0, width: 1400, height: 900), card = CGSize(width: 460, height: 150)
        let below = QuickTranslateWindow.corner(for: card, near: CGRect(x: 300, y: 600, width: 80, height: 20), in: area)
        XCTAssertEqual(below, NSPoint(x: 300, y: 592))

        let low = CGRect(x: 1300, y: 60, width: 80, height: 20)
        let above = QuickTranslateWindow.corner(for: card, near: low, in: area)
        XCTAssertEqual(above, NSPoint(x: 932, y: 238), "opens above a selection near the bottom, inside the right edge")
        let grown = QuickTranslateWindow.regrown(above, bottom: above.y - card.height, height: 400, in: area)
        XCTAssertEqual(grown.y - 400, low.maxY + 8, "a longer translation grows away from the selection")

        XCTAssertEqual(QuickTranslateWindow.regrown(below, bottom: nil, height: 300, in: area), below)
        XCTAssertEqual(QuickTranslateWindow.regrown(NSPoint(x: 300, y: 350), bottom: nil, height: 500, in: area).y, 508, "stays on screen")
    }

    func testEditedTriggersImmediatePrewarmDuringDebounce() async throws {
        var prewarmed = [(String?, String?)]()
        let model = QuickTranslator(
            translate: { text, _, _, _, _ in text.uppercased() },
            prewarm: { app, target in prewarmed.append((app, target)) }
        )
        defer { model.clear() }
        model.target = "Japanese"
        model.input = "The library"
        model.edited()
        // Prewarm fires synchronously at keystroke time (t = 0 ms), before the 300 ms debounce elapses.
        XCTAssertEqual(prewarmed.count, 1)
        XCTAssertEqual(prewarmed.first?.1, "Japanese")
        XCTAssertTrue(model.pending)
        try await wait { model.output == "THE LIBRARY" && !model.busy }
    }
}
