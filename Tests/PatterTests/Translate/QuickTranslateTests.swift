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
}
