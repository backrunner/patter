import AppKit
import Carbon
import SwiftUI
import XCTest
@testable import Patter

@MainActor
final class TranslationActionTests: XCTestCase {
    /// An AppKit field in the test process exercises the actual shortcut and edit, even without cross-app AX access.
    func testCommandReturnTracksSelectionCaretAndCopyOnlyOnPageAndInPanel() async throws {
        let key = "windowShortcut." + WindowShortcuts.Action.applyTranslation.rawValue
        let stored = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.set(stored, forKey: key) }
        for floating in [false, true] {
            let editor = NSTextView()
            editor.string = "Start. Bonjour. End."
            editor.setSelectedRange((editor.string as NSString).range(of: "Bonjour"))
            let model = QuickTranslator(translate: { _, _, _, _, _ in "Hello" }, applyInput: { destination, value, _ in
                XCTAssertEqual(destination.replacesSelection, editor.selectedRange().length > 0)
                editor.insertText(value, replacementRange: editor.selectedRange())
            })
            let destination = InputDestination(pid: getpid(), bundle: "fixture", appName: "Example editor",
                                               mode: .replaceSelection(source: "Bonjour", axSelection: "Bonjour"), element: nil)
            model.show("Bonjour", origin: .selection("Example editor"), destination: destination)
            for _ in 0..<100 where !model.resultReady { try await Task.sleep(for: .milliseconds(10)) }
            var calls = 0
            let apply: () -> Void = {
                calls += 1
                Task { _ = await model.applyDestination() }
            }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 350),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            if floating {
                window.contentView = NSHostingView(rootView: QuickTranslateWindow.makeContent(
                    model: model, window: .init(replace: apply), onConnections: {}))
            } else {
                window.contentView = NSHostingView(rootView: QuickTranslateView(model: model, onApply: apply))
            }
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                                                       timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                       characters: "\r", charactersIgnoringModifiers: "\r",
                                                       isARepeat: false, keyCode: UInt16(kVK_Return)))
            XCTAssertTrue(window.performKeyEquivalent(with: event))
            for _ in 0..<50 where editor.string.contains("Bonjour") { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(editor.string, "Start. Hello. End.")

            editor.string = "Start. . End."
            editor.setSelectedRange(NSRange(location: 7, length: 0))
            model.show("Bonjour", origin: .typed)
            model.updateFocus((nil, "fixture", getpid(), "Example editor"))
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertTrue(model.resultReady)
            XCTAssertFalse(window.performKeyEquivalent(with: event), "Copy only must remove the input shortcut too")
            XCTAssertEqual(calls, 1)

            let caret = FocusedInput(element: AXUIElementCreateApplication(getpid()), editable: true, settable: true,
                                     web: false, selectedText: nil, selectedRange: CFRange(location: 7, length: 0), bounds: nil)
            model.updateFocus((caret, "fixture", getpid(), "Example editor"))
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertTrue(window.performKeyEquivalent(with: event))
            for _ in 0..<50 where !editor.string.contains("Hello") { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(calls, 2)
            XCTAssertEqual(editor.string, "Start. Hello. End.")
        }
    }
}
