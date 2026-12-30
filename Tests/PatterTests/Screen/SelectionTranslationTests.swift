import AppKit
import ApplicationServices
import XCTest
@testable import Patter

final class SelectionTranslationTests: XCTestCase {
    func testMissingSelectionRepresentationCanUseCopyButKnownEmptyCaretCannot() {
        func read(role: String, length: Int?) throws -> String {
            try SelectionPolicy.read(focused: 0, traits: { index in
                .init(role: index == 0 ? role : kAXWindowRole, subrole: nil, protected: false)
            }, parent: { _ in 1 }, selectionLength: { length }, verifyFocus: {}, selected: { nil })
        }
        for length in [nil, 7] as [Int?] {
            XCTAssertThrowsError(try read(role: kAXTextAreaRole, length: length)) {
                XCTAssertEqual($0 as? SelectionIssue, .unsupported)
            }
        }
        XCTAssertThrowsError(try read(role: "AXWebArea", length: 0)) { XCTAssertEqual($0 as? SelectionIssue, .unsupported) }
        XCTAssertThrowsError(try read(role: kAXTextAreaRole, length: 0)) { XCTAssertEqual($0 as? SelectionIssue, .empty) }
    }

    @MainActor func testTypedInputUsesTheExactSelectionAndNeverOverwritesANewOne() throws {
        let element = AXUIElementCreateApplication(getpid())
        func input(_ text: String?, location: Int = 1, editable: Bool = true) -> FocusedInput {
            FocusedInput(element: element, editable: editable, settable: true, web: false, selectedText: text,
                         selectedRange: CFRange(location: location, length: text?.utf16.count ?? 0), bounds: nil)
        }
        func focus(_ input: FocusedInput) -> SelectionSource.Focus { (input, "fixture", getpid(), "Fixture") }
        let selected = input("Bonjour")
        let target = try XCTUnwrap(InputDestination.focused(focus(selected)))
        XCTAssertTrue(target.replacesSelection)
        XCTAssertNoThrow(try target.validate(selected))
        XCTAssertThrowsError(try target.validate(input("Bonjour", location: 8)))
        XCTAssertThrowsError(try target.validate(input("Bonsoir")))
        XCTAssertThrowsError(try target.validate(input(nil)))
        XCTAssertThrowsError(try target.validate(input("Bonjour", editable: false)))
        XCTAssertNil(InputDestination.focused(focus(selected), matching: "different service text"))
        XCTAssertNil(InputDestination.focused(focus(input(nil)), matching: "lost selection"))
        let cursor = try XCTUnwrap(InputDestination.focused(focus(input(nil))))
        XCTAssertFalse(cursor.replacesSelection)
        XCTAssertThrowsError(try cursor.validate(selected))
        for range in [nil, CFRange(location: -1, length: 0), CFRange(location: 0, length: 4)] as [CFRange?] {
            let uncertain = FocusedInput(element: element, editable: true, settable: true, web: false,
                                         selectedText: nil, selectedRange: range, bounds: nil)
            XCTAssertNil(InputDestination.focused(focus(uncertain)))
            XCTAssertThrowsError(try cursor.validate(uncertain))
        }
        XCTAssertNil(InputDestination.focused(focus(input(nil, editable: false))))
    }

    @MainActor func testControlledAppKitSelectionAndSecureControl() throws {
        let window = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 400,height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        let ordinary = NSTextView(frame: NSRect(x: 0,y: 40,width: 400,height: 70))
        let secure = NSSecureTextField(frame: NSRect(x: 0,y: 0,width: 400,height: 25))
        window.contentView?.addSubview(ordinary); window.contentView?.addSubview(secure)
        ordinary.string = "Leave this outside. Read only the library phrase. Leave the rest outside."
        ordinary.setSelectedRange((ordinary.string as NSString).range(of: "the library phrase"))
        let selected = try SelectionPolicy.read(focused: 0, traits: { index in
            .init(role: index == 0 ? ordinary.accessibilityRole()?.rawValue ?? "" : kAXWindowRole,
                  subrole: nil, protected: false)
        }, parent: { _ in 1 }, selectionLength: { ordinary.selectedRange().length }, verifyFocus: {},
        selected: { ordinary.accessibilitySelectedText() })
        XCTAssertEqual(selected, "the library phrase")

        secure.stringValue = "fixture password"
        let subrole = try XCTUnwrap(secure.cell?.accessibilitySubrole()?.rawValue)
        XCTAssertEqual(subrole, kAXSecureTextFieldSubrole)
        XCTAssertThrowsError(try SelectionPolicy.read(focused: 0, traits: { _ in
            .init(role: kAXTextFieldRole, subrole: subrole, protected: false)
        }, parent: { _ in nil }, selectionLength: { XCTFail("Read protected range"); return 1 }, verifyFocus: {},
        selected: { XCTFail("Read protected text"); return nil }))
    }

    func testProtectedAncestorEmptyLimitLostFocusAndMissingBoundaryFailBeforeContentRead() {
        func run(_ mode: String) throws -> String {
            try SelectionPolicy.read(focused: 0, traits: { i in
                .init(role: i == 1 ? kAXWindowRole : kAXTextAreaRole, subrole: nil, protected: i == 1 && mode == "ancestor")
            }, parent: { _ in mode == "noBoundary" ? nil : 1 },
            selectionLength: { mode == "empty" ? 0 : mode == "tooLong" ? 50_000 : 3 },
            verifyFocus: { if mode == "changed" { throw SelectionIssue.changed } },
            selected: { XCTFail("Read text for \(mode)"); return nil })
        }
        for scenario in ["ancestor","noBoundary","empty","tooLong","changed"] {
            XCTAssertThrowsError(try run(scenario))
        }
        XCTAssertThrowsError(try SelectionPolicy.checkSource(bundle: "com.example.Private.Helper", pid: 18, excluded: ["com.example.Private"]))
        XCTAssertThrowsError(try SelectionPolicy.checkSource(bundle: "com.example.Other", pid: 18, excluded: ["pid:18@123"]))
        XCTAssertNoThrow(try SelectionPolicy.checkSource(bundle: "com.example.Reader", pid: 19, excluded: ["com.example.Private"]))
    }

    func testChangedFocusAfterReadDiscardsText() {
        var checks = 0
        XCTAssertThrowsError(try SelectionPolicy.read(focused: 0, traits: { _ in
            .init(role: kAXWindowRole, subrole: nil, protected: false)
        }, parent: { _ in nil }, selectionLength: { nil }, verifyFocus: {
            checks += 1; if checks == 2 { throw SelectionIssue.changed }
        }, selected: { "selected fixture" }))
        XCTAssertEqual(checks, 2)
    }

    @MainActor func testAssessFocusDistinguishesEditableAndReadOnlyControls() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let editableView = NSTextView(frame: NSRect(x: 0, y: 140, width: 400, height: 40))
        editableView.isEditable = true; editableView.isSelectable = true

        let readOnlyView = NSTextView(frame: NSRect(x: 0, y: 100, width: 400, height: 40))
        readOnlyView.isEditable = false; readOnlyView.isSelectable = true

        let editableField = NSTextField(frame: NSRect(x: 0, y: 70, width: 200, height: 24))
        editableField.isEditable = true; editableField.isSelectable = true; editableField.isEnabled = true

        let readOnlyField = NSTextField(labelWithString: "Read only label")
        readOnlyField.isSelectable = true

        let disabledField = NSTextField(frame: NSRect(x: 200, y: 70, width: 200, height: 24))
        disabledField.isEditable = true; disabledField.isEnabled = false

        let slider = NSSlider(value: 0.5, minValue: 0, maxValue: 1, target: nil, action: nil)
        for view in [editableView, readOnlyView, editableField, readOnlyField, disabledField, slider] as [NSView] {
            window.contentView?.addSubview(view)
        }

        func checkAppKit(_ role: String, enabled: Bool = true, settable: Bool, valueSettable: Bool) throws -> SelectionPolicy.FocusAssessment {
            try SelectionPolicy.assessFocus(focused: 0, traits: { index in
                index == 0
                    ? .init(role: role, subrole: nil, protected: false, enabled: enabled,
                            selectedTextSettable: settable, valueSettable: valueSettable)
                    : .init(role: kAXWindowRole, subrole: nil, protected: false)
            }, parent: { _ in 1 })
        }

        XCTAssertTrue(try checkAppKit(editableView.accessibilityRole()?.rawValue ?? kAXTextAreaRole,
                                      settable: editableView.isEditable, valueSettable: editableView.isEditable).editable)
        XCTAssertFalse(try checkAppKit(readOnlyView.accessibilityRole()?.rawValue ?? kAXTextAreaRole,
                                       settable: readOnlyView.isEditable, valueSettable: readOnlyView.isEditable).editable)
        XCTAssertTrue(try checkAppKit(editableField.accessibilityRole()?.rawValue ?? kAXTextFieldRole,
                                      enabled: editableField.isEnabled, settable: editableField.isEditable, valueSettable: editableField.isEditable).editable)
        XCTAssertFalse(try checkAppKit(readOnlyField.accessibilityRole()?.rawValue ?? kAXStaticTextRole,
                                       settable: readOnlyField.isEditable, valueSettable: readOnlyField.isEditable).editable)
        XCTAssertFalse(try checkAppKit(disabledField.accessibilityRole()?.rawValue ?? kAXTextFieldRole,
                                       enabled: disabledField.isEnabled, settable: true, valueSettable: true).editable)
        XCTAssertFalse(try checkAppKit(slider.accessibilityRole()?.rawValue ?? kAXSliderRole,
                                       settable: false, valueSettable: true).editable, "non-text value controls are not text inputs")

        // Web hierarchies: read-only article, <input>, <input readonly>, contenteditable, and contenteditable="false" islands.
        func checkWeb(_ chain: [SelectionPolicy.Traits]) throws -> SelectionPolicy.FocusAssessment {
            try SelectionPolicy.assessFocus(focused: 0, traits: { chain[$0] }, parent: { $0 + 1 < chain.count ? $0 + 1 : nil })
        }
        let webWindow = SelectionPolicy.Traits(role: kAXWindowRole, subrole: nil, protected: false)
        let readOnlyPage = SelectionPolicy.Traits(role: "AXWebArea", subrole: nil, protected: false, editable: false)

        XCTAssertEqual(try checkWeb([
            .init(role: kAXStaticTextRole, subrole: nil, protected: false),
            readOnlyPage, webWindow,
        ]), .init(editable: false, web: true))

        XCTAssertEqual(try checkWeb([
            .init(role: kAXTextFieldRole, subrole: nil, protected: false, valueSettable: true),
            readOnlyPage, webWindow,
        ]), .init(editable: true, web: true))

        XCTAssertEqual(try checkWeb([
            .init(role: kAXTextFieldRole, subrole: nil, protected: false, editable: false, selectedTextSettable: false, valueSettable: false),
            readOnlyPage, webWindow,
        ]), .init(editable: false, web: true))

        XCTAssertEqual(try checkWeb([
            .init(role: kAXStaticTextRole, subrole: nil, protected: false),
            .init(role: kAXGroupRole, subrole: nil, protected: false, editable: true),
            readOnlyPage, webWindow,
        ]), .init(editable: true, web: true), "contenteditable ancestor makes inner text editable")

        XCTAssertEqual(try checkWeb([
            .init(role: kAXStaticTextRole, subrole: nil, protected: false),
            .init(role: kAXGroupRole, subrole: nil, protected: false, editable: false),
            .init(role: kAXGroupRole, subrole: nil, protected: false, editable: true),
            readOnlyPage, webWindow,
        ]), .init(editable: false, web: true), "contenteditable=false island overrides outer editor")

        XCTAssertEqual(try checkWeb([
            .init(role: kAXButtonRole, subrole: nil, protected: false),
            .init(role: kAXGroupRole, subrole: nil, protected: false, editable: true),
            readOnlyPage, webWindow,
        ]), .init(editable: false, web: true), "buttons inside rich editors are not text inputs")

        XCTAssertEqual(try checkWeb([
            .init(role: kAXTextFieldRole, subrole: nil, protected: false, valueSettable: false),
            .init(role: kAXGroupRole, subrole: nil, protected: false, editable: true),
            readOnlyPage, webWindow,
        ]), .init(editable: false, web: true), "readonly <input> inside contenteditable stays readonly")
    }

    @MainActor func testAXTransportTargetsOnlyOwnedWindowWhenAlreadyTrusted() async throws {
        guard AXIsProcessTrusted() else {
            XCTAssertThrowsError(try SelectedTextReader.read(pid: getpid())) { error in
                guard case SelectionIssue.permission = error else { XCTFail("Expected accessibility permission status"); return }
            }
            throw XCTSkip("Accessibility permission is absent. The denial path was verified without prompting.")
        }
        guard let path = ProcessInfo.processInfo.environment["PATTER_AX_FIXTURE"] else {
            throw XCTSkip("Run bench/ui/selected-text to launch the isolated AX fixture.")
        }
        let dir = URL(fileURLWithPath: path)
        let pid = try XCTUnwrap(pid_t(try String(contentsOf: dir.appending(path: "pid"), encoding: .utf8)))
        let owned = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
        let bundle = dir.appending(path: "PatterSelectionFixture.app").resolvingSymlinksInPath()
        XCTAssertEqual(owned.bundleIdentifier, "app.patter.qa.selection")
        guard owned.bundleURL?.resolvingSymlinksInPath().path == bundle.path else { return XCTFail("Unexpected fixture process") }
        func stage(_ value: String) async throws {
            try value.write(to: dir.appending(path: "command"), atomically: true, encoding: .utf8)
            for _ in 0..<60 {
                if (try? String(contentsOf: dir.appending(path: "ready"), encoding: .utf8)) == value && owned.isActive { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw SelectionIssue.changed
        }
        func waitForText(_ expected: String) async throws {
            for _ in 0..<20 {
                if (try? String(contentsOf: dir.appending(path: "text"), encoding: .utf8)) == expected { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(try? String(contentsOf: dir.appending(path: "text"), encoding: .utf8), expected)
        }

        try await stage("ordinary")
        let hasSelection = try await Task.detached { try SelectedTextReader.hasSelection(pid: pid) }.value
        XCTAssertTrue(hasSelection)
        let selected = try await Task.detached { try SelectedTextReader.selection(pid: pid) }.value
        XCTAssertEqual(selected.text, "The library opens on Friday.")
        XCTAssertTrue(selected.editable)
        let replaceDest = InputDestination(pid: pid, bundle: "app.patter.qa.selection", appName: "Fixture",
                                           mode: .replaceSelection(source: selected.text, axSelection: selected.text),
                                           element: selected.element)
        try await SelectionAccess.apply(replaceDest, translation: "图书馆周五开放。")
        try await waitForText("Outside before. 图书馆周五开放。 Outside after.")

        // Deselecting text after capturing a selection must refuse replacement instead of inserting a duplicate.
        try await stage("cursor")
        let hasCaretSelection = try await Task.detached { try SelectedTextReader.hasSelection(pid: pid) }.value
        XCTAssertFalse(hasCaretSelection)
        do {
            try await SelectionAccess.apply(replaceDest, translation: "Should not insert")
            XCTFail("Expected SelectionIssue.changed when selection was cleared")
        } catch SelectionIssue.changed {}

        let cursorFocus = try await Task.detached { try SelectedTextReader.focusedInput(pid: pid) }.value
        XCTAssertTrue(cursorFocus.editable)
        let insertDest = InputDestination(pid: pid, bundle: "app.patter.qa.selection", appName: "Fixture",
                                          mode: .insertAtCursor, element: cursorFocus.element)
        try await SelectionAccess.apply(insertDest, translation: "Inserted phrase. ")
        try await waitForText("Outside before. Inserted phrase. The library opens on Friday. Outside after.")

        try await stage("readonly")
        let readOnlySelection = try await Task.detached { try SelectedTextReader.selection(pid: pid) }.value
        XCTAssertEqual(readOnlySelection.text, "The library opens on Friday.")
        XCTAssertFalse(readOnlySelection.editable)
        let readOnlyFocus = try await Task.detached { try SelectedTextReader.focusedInput(pid: pid) }.value
        XCTAssertFalse(readOnlyFocus.editable)

        try await stage("secure")
        let protectedSelection = await Task.detached { try? SelectedTextReader.hasSelection(pid: pid) }.value
        XCTAssertNotEqual(protectedSelection, true)
        do {
            _ = try await Task.detached { try SelectedTextReader.read(pid: pid) }.value
            XCTFail("Secure AX control was read")
        } catch SelectionIssue.protected {}
        try await stage("empty")
        do {
            _ = try await Task.detached { try SelectedTextReader.read(pid: pid) }.value
            XCTFail("An empty selection returned content")
        } catch SelectionIssue.empty {}

    }
}
