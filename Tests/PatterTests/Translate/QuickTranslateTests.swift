import AppKit
import Carbon
import XCTest
@testable import Patter

@MainActor
final class QuickTranslateTests: XCTestCase {
    func testDirectionFollowsTheTwoLanguagesOfTheUser() {
        func target(_ text: String, _ primary: String, _ second: String) -> String { TranslationDirection.resolve(text, primary: primary, second: second).target }
        XCTAssertEqual(target("The library opens on Friday for every reader.", "zh-Hans", "English"), "zh-Hans")
        XCTAssertEqual(target("图书馆周五开放，欢迎大家来借书。", "zh-Hans", "English"), "English")
        XCTAssertEqual(target("圖書館週五開放，歡迎大家來借書。", "zh-Hans", "English"), "zh-Hans", "the other written form is converted")
        XCTAssertEqual(target("図書館は金曜日に開きます。", "zh-Hans", "English"), "zh-Hans")
        XCTAssertEqual(target("The library opens on Friday for every reader.", "English", "Japanese"), "Japanese")
        XCTAssertNotEqual(TranslationDirection.defaultSecond(for: "English"), "English")
        XCTAssertEqual(TranslationDirection.defaultSecond(for: "zh-Hans"), "English")
    }

    func testFixedTargetOnlyChangesForMatchingInput() async throws {
        let defaults = UserDefaults.standard
        let keys = ["screenTargetLanguage", TranslationDirection.secondKey, "quickSource", "quickTarget"]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        defaults.set("zh-Hans", forKey: keys[0])
        defaults.set("Japanese", forKey: keys[1])
        let model = QuickTranslator { _, target, _, _, _ in target }
        model.source = ""
        model.target = "zh-Hans"
        model.show("图书馆周五开放，欢迎大家来借书。", origin: .typed)
        try await wait { model.output == "Japanese" }
        XCTAssertEqual(model.direction?.target, "Japanese")
        XCTAssertEqual(defaults.string(forKey: "quickTarget"), "zh-Hans")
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
        XCTAssertEqual(model.resolved("Bonjour tout le monde.").target, "English")
        XCTAssertEqual(model.resolved("图书馆开放了。").target, "English")
        model.source = "en-US"
        XCTAssertEqual(model.resolved("OK").target, "zh-Hans")
        model.source = "Chinese"
        model.target = "zh-Hans"
        XCTAssertEqual(model.resolved("欢迎").target, "Japanese")
        XCTAssertEqual(model.resolved("歡迎").target, "zh-Hans")
        model.clear()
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
        // After replacing once (e.g. when pinned), subsequent inputs insert at the cursor.
        XCTAssertEqual(model.destination?.mode, .insertAtCursor)

        // Editing text in the popup preserves the editable destination as cursor-insertion and blocks stale output while debouncing.
        model.show("salut", origin: .selection("Notes"), app: "com.apple.Notes",
                   destination: InputDestination(pid: 42, bundle: "com.apple.Notes", appName: "Notes",
                                                 mode: .replaceSelection(source: "salut", axSelection: "salut"), element: nil))
        try await wait { model.output == "SALUT" && !model.busy }
        model.input = "bonsoir"; model.edited()
        XCTAssertTrue(model.pending)
        XCTAssertEqual(model.destination?.mode, .insertAtCursor)
        let staleAttempt = await model.applyDestination()
        XCTAssertFalse(staleAttempt, "must not insert stale translation while edit debounce is pending")
        try await wait { model.output == "BONSOIR" && !model.busy && !model.pending }
        let inserted = await model.applyDestination()
        XCTAssertTrue(inserted)
        XCTAssertEqual(applied.last?.0, .insertAtCursor)
        XCTAssertEqual(applied.last?.1, "BONSOIR")

        // Underlying error is surfaced to the user without clearing the translation.
        shouldFail = true
        let failed = await model.applyDestination()
        XCTAssertFalse(failed)
        XCTAssertEqual(model.issue, SelectionIssue.readOnly.localizedDescription)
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
}
