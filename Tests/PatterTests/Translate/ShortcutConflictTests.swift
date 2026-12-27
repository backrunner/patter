import AppKit
import Carbon
import SwiftUI
import XCTest
@testable import Patter

@MainActor final class ShortcutConflictTests: XCTestCase {
    private let free = KeyCombination(key: kVK_ANSI_D, modifiers: controlKey | optionKey)

    private func row(_ key: Int, _ modifiers: Int, enabled: Bool = true) -> [String: Any] {
        [kHISymbolicHotKeyCode as String: key, kHISymbolicHotKeyModifiers as String: modifiers, kHISymbolicHotKeyEnabled as String: enabled]
    }

    func testReportsWhoUsesTheKeys() {
        var detector = ShortcutDetector(assigned: [.quick: free, .selection: ScreenShortcuts.Action.selection.standard])
        XCTAssertNil(detector.conflict(free, for: .quick), "An action doesn't conflict with itself")
        XCTAssertEqual(detector.conflict(free, for: .region), .action(.quick))
        detector.apps = [NamedShortcut(combination: free, name: "Rectangle")]
        XCTAssertEqual(detector.conflict(free, for: .quick), .app("Rectangle"))
        detector.system = [NamedShortcut(combination: free, name: nil)]
        XCTAssertEqual(detector.conflict(free, for: .quick), .system(nil))
        detector = ShortcutDetector(claimed: { $0 == self.free })
        XCTAssertEqual(detector.conflict(free, for: .quick), .app(nil))
    }

    func testWarnsBeforeTakingCopyOrACharacter() {
        let detector = ShortcutDetector()
        func conflict(_ key: Int, _ modifiers: Int) -> ShortcutConflict? { detector.conflict(KeyCombination(key: key, modifiers: modifiers), for: .quick) }
        guard case .command = conflict(kVK_ANSI_C, cmdKey) else { return XCTFail("⌘C is Copy everywhere") }
        guard case .command = conflict(kVK_LeftArrow, optionKey) else { return XCTFail("⌥← moves by word") }
        guard case .typing = conflict(kVK_ANSI_S, optionKey) else { return XCTFail("⌥S types ß") }
        XCTAssertNil(conflict(kVK_F5, optionKey), "Function keys type nothing")
        XCTAssertNil(conflict(kVK_ANSI_C, cmdKey | controlKey))
        for action in ScreenShortcuts.Action.allCases { XCTAssertNil(detector.conflict(action.standard, for: action)) }
    }

    func testReadsActiveSystemShortcutsAndTheirNames() {
        let rows = [row(kVK_Space, cmdKey), row(kVK_ANSI_D, cmdKey | optionKey, enabled: false), row(0xFFFF, 0),
                    row(kVK_ANSI_C, 1 << 17), row(kVK_LeftArrow, controlKey | 1 << 17), row(kVK_ANSI_J, controlKey | optionKey)]
        let flags = NSEvent.ModifierFlags([.control, .option]).rawValue
        let saved: [String: Any] = ["190": ["enabled": true, "value": ["parameters": [106, kVK_ANSI_J, Int(flags)], "type": "standard"]]]
        let found = SystemShortcuts.parse(rows, saved: saved)
        XCTAssertEqual(found.map(\.combination), [KeyCombination(key: kVK_Space, modifiers: cmdKey), KeyCombination(key: kVK_LeftArrow, modifiers: controlKey),
                                                  KeyCombination(key: kVK_ANSI_J, modifiers: controlKey | optionKey)])
        XCTAssertTrue(found.allSatisfy { $0.name != nil })
        XCTAssertFalse(SystemShortcuts.current().isEmpty, "macOS always has some of its own")
    }

    func testReadsShortcutsThatOtherAppsSave() throws {
        let flags = Int(NSEvent.ModifierFlags([.control, .option]).rawValue)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func save(_ values: [String: Any], _ id: String) throws {
            try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0).write(to: folder.appending(path: id + ".plist"))
        }
        try save(["KeyboardShortcuts_open": #"{"carbonKeyCode":2,"carbonModifiers":6144}"#, "KeyboardShortcuts_off": false, "KeyboardShortcuts_bad": "{"], "test.library")
        // One default moved, one removed, the rest implied.
        try save(["alternateDefaultShortcuts": true, "firstThird": ["keyCode": kVK_ANSI_9, "modifierFlags": flags], "lastTwoThirds": [String: Any]()], "com.knollsoft.Rectangle")
        let found = AppShortcuts.current([.init(bundleID: "test.library", name: "Library"), .init(bundleID: "com.knollsoft.Rectangle", name: "Rectangle"),
                                          .init(bundleID: "test.missing", name: "Missing"), .init(bundleID: "../test.library", name: "Outside")], folder: folder)
        func users(_ key: Int) -> [String?] { found.filter { $0.combination == KeyCombination(key: key, modifiers: controlKey | optionKey) }.map(\.name) }
        XCTAssertEqual(users(kVK_ANSI_D), ["Library"])
        XCTAssertEqual(users(kVK_ANSI_9), ["Rectangle"])
        XCTAssertEqual(users(kVK_ANSI_T), [])
        XCTAssertEqual(users(kVK_ANSI_E), ["Rectangle"])
        XCTAssertFalse(found.contains { $0.name == "Outside" })
        // Rectangle's other set of defaults leaves Patter's keys alone.
        XCTAssertTrue(AppShortcuts.parse([:], bundleID: "com.knollsoft.Rectangle").isEmpty)
    }

    func testSuggestsFreeKeysForEveryDefaultRectangleTakes() {
        let taken = AppShortcuts.parse(["alternateDefaultShortcuts": true], bundleID: "com.knollsoft.Rectangle").map { NamedShortcut(combination: $0, name: "Rectangle") }
        let detector = ShortcutDetector(assigned: Dictionary(uniqueKeysWithValues: ScreenShortcuts.Action.allCases.map { ($0, $0.standard) }), apps: taken)
        for action in ScreenShortcuts.Action.allCases {
            XCTAssertEqual(detector.conflict(action.standard, for: action), .app("Rectangle"))
            let keys = detector.suggestion(for: action)
            XCTAssertEqual(keys?.key, action.standard.key)
            XCTAssertNil(keys.flatMap { detector.conflict($0, for: action) })
        }
    }

    func testSeesReservedKeysOnlyWhileTheyAreHeld() throws {
        // Unlikely keys, so the test never takes one somebody is using.
        let keys = KeyCombination(key: kVK_F19, modifiers: controlKey | optionKey | cmdKey | shiftKey)
        XCTAssertFalse(ScreenShortcuts.isClaimed(keys))
        var own: EventHotKeyRef?
        XCTAssertEqual(RegisterEventHotKey(keys.key, keys.modifiers, EventHotKeyID(signature: 1, id: 1), GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &own), noErr)
        XCTAssertTrue(ScreenShortcuts.isClaimed(keys))
        UnregisterEventHotKey(try XCTUnwrap(own))
        XCTAssertFalse(ScreenShortcuts.isClaimed(keys))
    }

    func testRecordingWaitsForADecisionOnTakenKeys() throws {
        let defaults = UserDefaults.standard, names = ScreenShortcuts.Action.allCases.map { "shortcut." + $0.rawValue }
        let before = names.map { defaults.string(forKey: $0) }
        defer { for (name, value) in zip(names, before) { defaults.set(value, forKey: name) } }
        ScreenShortcuts.restoreDefaults()
        let recorder = ShortcutRecorder { ShortcutDetector(assigned: Dictionary(uniqueKeysWithValues: ScreenShortcuts.Action.allCases.compactMap { action in action.combination.map { (action, $0) } })) }
        func press(_ key: Int, _ flags: NSEvent.ModifierFlags) throws {
            recorder.press(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                                          characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(key))))
        }
        recorder.start(.region)
        XCTAssertTrue(ScreenShortcuts.isRecording)
        try press(kVK_ANSI_D, [.control, .option])
        XCTAssertEqual(recorder.pending?.conflict, .action(.quick))
        XCTAssertEqual(ScreenShortcuts.Action.region.combination, ScreenShortcuts.Action.region.standard, "Nothing is saved yet")
        XCTAssertEqual(ScreenShortcuts.Action.quick.combination, free, "The other action keeps its keys")
        recorder.stop()
        XCTAssertFalse(ScreenShortcuts.isRecording)
        XCTAssertEqual(ScreenShortcuts.Action.quick.combination, free)

        recorder.start(.region)
        try press(kVK_ANSI_D, [.control, .option])
        recorder.accept()
        XCTAssertEqual(ScreenShortcuts.Action.region.combination, free)
        XCTAssertNil(ScreenShortcuts.Action.quick.combination)

        recorder.start(.quick)
        try press(kVK_ANSI_9, [.control, .option, .shift])
        XCTAssertNil(recorder.action, "Free keys are saved at once")
        XCTAssertEqual(ScreenShortcuts.Action.quick.combination, KeyCombination(key: kVK_ANSI_9, modifiers: controlKey | optionKey | shiftKey))
        recorder.start(.quick)
        try press(kVK_Delete, [])
        XCTAssertNil(ScreenShortcuts.Action.quick.combination)
    }

    func testWindowShortcutsRoundTripFormatHelpAndHaveNoDefaultConflicts() {
        let globalAssigned = Dictionary(uniqueKeysWithValues: ScreenShortcuts.Action.allCases.map { ($0, $0.standard) })
        let windowAssigned = Dictionary(uniqueKeysWithValues: WindowShortcuts.Action.allCases.map { ($0, $0.standard) })
        let detector = ShortcutDetector(assigned: globalAssigned, windowAssigned: windowAssigned)

        for action in WindowShortcuts.Action.allCases {
            XCTAssertEqual(KeyCombination(stored: action.standard.stored), action.standard)
            XCTAssertNotNil(action.standard.keyboardShortcut, "\(action.rawValue) must map to SwiftUI KeyboardShortcut")
            XCTAssertNil(detector.conflict(action.standard, for: action, globalEnabled: true), "\(action.rawValue) default should not conflict")
        }
        for action in ScreenShortcuts.Action.allCases {
            XCTAssertNil(detector.conflict(action.standard, for: action), "\(action.rawValue) default should not conflict with window defaults")
        }
        let custom = KeyCombination(key: kVK_ANSI_K, modifiers: optionKey | cmdKey)
        XCTAssertTrue(WindowShortcuts.Action.copyTranslation.help("Copy", "复制", keys: custom).contains(custom.title))
        let removed: KeyCombination? = nil
        let plain = WindowShortcuts.Action.copyTranslation.help("Copy", "复制", keys: removed)
        XCTAssertFalse(plain.contains("(") || plain.contains("（"))
    }

    func testWindowShortcutConflictsRespectScopesAndMoveAcrossGlobalAndWindowActions() throws {
        let defaults = UserDefaults.standard
        let globalNames = ScreenShortcuts.Action.allCases.map { "shortcut." + $0.rawValue }
        let windowNames = WindowShortcuts.Action.allCases.map { "windowShortcut." + $0.rawValue }
        let allNames = globalNames + windowNames
        let before = allNames.map { defaults.string(forKey: $0) }
        defer { for (name, value) in zip(allNames, before) { defaults.set(value, forKey: name) } }

        ScreenShortcuts.restoreDefaults()
        WindowShortcuts.restoreDefaults()

        func makeDetector() -> ShortcutDetector {
            ShortcutDetector(
                assigned: Dictionary(uniqueKeysWithValues: ScreenShortcuts.Action.allCases.compactMap { a in a.combination.map { (a, $0) } }),
                windowAssigned: Dictionary(uniqueKeysWithValues: WindowShortcuts.Action.allCases.compactMap { a in a.combination.map { (a, $0) } })
            )
        }

        // Same-scope clash in Documents (⌘← vs ⌘→), while cross-scope ⌘↩ stays conflict-free.
        var detector = makeDetector()
        XCTAssertEqual(detector.conflict(WindowShortcuts.Action.nextPage.standard, for: .previousPage), .windowAction(.nextPage))
        XCTAssertNil(detector.conflict(WindowShortcuts.Action.toggleCaptions.standard, for: .applyTranslation))

        // Global vs Window clash only when global shortcuts are enabled (for the window side), and always from the global side.
        XCTAssertEqual(detector.conflict(ScreenShortcuts.Action.quick.standard, for: .copyTranslation, globalEnabled: true), .action(.quick))
        XCTAssertNil(detector.conflict(ScreenShortcuts.Action.quick.standard, for: .copyTranslation, globalEnabled: false))
        XCTAssertEqual(detector.conflict(WindowShortcuts.Action.copyTranslation.standard, for: .quick), .windowAction(.copyTranslation))

        let recorder = ShortcutRecorder(detector: makeDetector, globalEnabled: { true })
        func press(_ key: Int, _ flags: NSEvent.ModifierFlags) throws {
            recorder.press(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                                          characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(key))))
        }

        // Recording a global key onto a window action prompts Move Here and transfers ownership on accept.
        recorder.start(.copyTranslation)
        XCTAssertEqual(recorder.windowAction, .copyTranslation)
        try press(kVK_ANSI_D, [.control, .option])
        XCTAssertEqual(recorder.pending?.conflict, .action(.quick))
        recorder.accept()
        XCTAssertEqual(WindowShortcuts.Action.copyTranslation.combination, free)
        XCTAssertNil(ScreenShortcuts.Action.quick.combination)

        // Delete removes the window shortcut; restoreDefaults brings back the standard binding.
        recorder.start(.copyTranslation)
        try press(kVK_Delete, [])
        XCTAssertNil(WindowShortcuts.Action.copyTranslation.combination)
        XCTAssertTrue(WindowShortcuts.Action.copyTranslation.isCustom)

        WindowShortcuts.restoreDefaults()
        ScreenShortcuts.restoreDefaults()
        XCTAssertFalse(WindowShortcuts.Action.copyTranslation.isCustom)
        XCTAssertEqual(WindowShortcuts.Action.copyTranslation.combination, WindowShortcuts.Action.copyTranslation.standard)
    }

    func testWindowShortcutModifierRespondsToLiveChangesRemovalAndDisabledState() throws {
        let defaults = UserDefaults.standard
        let keyName = "windowShortcut." + WindowShortcuts.Action.copyTranslation.rawValue
        let saved = defaults.string(forKey: keyName)
        defer { defaults.set(saved, forKey: keyName) }
        WindowShortcuts.restoreDefaults()

        final class Box: ObservableObject {
            @Published var disabled = false
            var count = 0
        }
        struct Fixture: View {
            @ObservedObject var box: Box
            var body: some View {
                Button("Copy") { box.count += 1 }
                    .windowShortcut(.copyTranslation) { box.count += 1 }
                    .disabled(box.disabled)
            }
        }

        let box = Box()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Fixture(box: box))
        window.layoutIfNeeded()
        defer { window.close() }

        func pump() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            window.layoutIfNeeded()
        }
        func send(_ keyCode: Int, _ char: String, _ flags: NSEvent.ModifierFlags) throws -> Bool {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                                       windowNumber: window.windowNumber, context: nil,
                                                       characters: char, charactersIgnoringModifiers: char,
                                                       isARepeat: false, keyCode: UInt16(keyCode)))
            return window.performKeyEquivalent(with: event)
        }

        pump()
        XCTAssertTrue(try send(kVK_ANSI_C, "c", [.command, .shift]))
        XCTAssertEqual(box.count, 1)

        // Live change to ⌥⌘K disables ⇧⌘C and activates ⌥⌘K.
        WindowShortcuts.Action.copyTranslation.save(KeyCombination(key: kVK_ANSI_K, modifiers: optionKey | cmdKey))
        pump()
        XCTAssertFalse(try send(kVK_ANSI_C, "c", [.command, .shift]))
        XCTAssertEqual(box.count, 1)
        XCTAssertTrue(try send(kVK_ANSI_K, "k", [.option, .command]))
        XCTAssertEqual(box.count, 2)

        // Disabled button ignores the custom shortcut.
        box.disabled = true
        pump()
        XCTAssertFalse(try send(kVK_ANSI_K, "k", [.option, .command]))
        XCTAssertEqual(box.count, 2)

        // Re-enabling and then removing the shortcut leaves no key equivalent active.
        box.disabled = false
        WindowShortcuts.Action.copyTranslation.save(nil)
        pump()
        XCTAssertFalse(try send(kVK_ANSI_K, "k", [.option, .command]))
        XCTAssertEqual(box.count, 2)
    }

    func testStoredValidationKeypadSeparationAndControlCharacterSafety() {
        // Malformed or unmodified stored combinations are rejected so bare typing keys can never be registered.
        for invalid in ["", "2", "2:0", "2:\(shiftKey)", "2:bad:0", "99999:\(cmdKey)", "2:99999"] {
            XCTAssertNil(KeyCombination(stored: invalid), "Must reject \(invalid)")
        }

        // Keypad keys carry .numericPad and distinct labels, while regular keys do not.
        let regularReturn = KeyCombination(key: kVK_Return, modifiers: cmdKey)
        let keypadEnter = KeyCombination(key: kVK_ANSI_KeypadEnter, modifiers: cmdKey)
        XCTAssertFalse(regularReturn.eventModifiers.contains(.numericPad))
        XCTAssertTrue(keypadEnter.eventModifiers.contains(.numericPad))
        XCTAssertNotEqual(regularReturn.title, keypadEnter.title)

        let regularOne = KeyCombination(key: kVK_ANSI_1, modifiers: cmdKey)
        let keypadOne = KeyCombination(key: kVK_ANSI_Keypad1, modifiers: cmdKey)
        XCTAssertFalse(regularOne.eventModifiers.contains(.numericPad))
        XCTAssertTrue(keypadOne.eventModifiers.contains(.numericPad))
        XCTAssertEqual(keypadOne.title, "⌘Num 1")

        // Keys for which UCKeyTranslate produces control characters render clean labels instead.
        for code in [kVK_ANSI_KeypadClear, kVK_Help, kVK_ContextualMenu] {
            let title = KeyboardLayout.title(for: UInt16(code))
            XCTAssertFalse(title.isEmpty)
            XCTAssertFalse(title.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) })
        }
    }

    func testMoveHereClearsAllMultiScopeOwnersShiftDeleteDoesNotRemoveAndResolveAllBatches() throws {
        let defaults = UserDefaults.standard
        let allNames = ScreenShortcuts.Action.allCases.map { "shortcut." + $0.rawValue }
            + WindowShortcuts.Action.allCases.map { "windowShortcut." + $0.rawValue }
        let before = allNames.map { defaults.string(forKey: $0) }
        defer { for (name, value) in zip(allNames, before) { defaults.set(value, forKey: name) } }

        ScreenShortcuts.restoreDefaults()
        WindowShortcuts.restoreDefaults()

        let conflicts = ShortcutConflicts()
        XCTAssertFalse(conflicts.hasConflicts)

        let recorder = ShortcutRecorder(detector: { conflicts.detector }, globalEnabled: { true })
        func press(_ key: Int, _ flags: NSEvent.ModifierFlags) throws {
            recorder.press(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                                          characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(key))))
        }

        // Shift+Delete must not delete the shortcut; only unmodified Delete removes it.
        recorder.start(.quick)
        try press(kVK_Delete, [.shift])
        XCTAssertEqual(recorder.action, .quick, "Shift+Delete beeps and stays in recording mode")
        XCTAssertEqual(ScreenShortcuts.Action.quick.combination, ScreenShortcuts.Action.quick.standard)
        recorder.stop()

        // Moving default ⌘↩ (shared by applyTranslation, toggleCaptions, captureRegion) onto global .quick clears all 3.
        recorder.start(.quick)
        try press(kVK_Return, [.command])
        XCTAssertEqual(recorder.pending?.conflict, .windowActions([.applyTranslation, .toggleCaptions, .captureRegion]))
        recorder.accept()
        XCTAssertEqual(ScreenShortcuts.Action.quick.combination, KeyCombination(key: kVK_Return, modifiers: cmdKey))
        XCTAssertNil(WindowShortcuts.Action.applyTranslation.combination)
        XCTAssertNil(WindowShortcuts.Action.toggleCaptions.combination)
        XCTAssertNil(WindowShortcuts.Action.captureRegion.combination)
        XCTAssertFalse(conflicts.hasConflicts, "Move Here must leave zero residual conflicts")

        // Create a mutual clash between .quick and .copyTranslation, then verify resolveAll fixes it in 1 notification without over-mutating.
        ScreenShortcuts.restoreDefaults()
        WindowShortcuts.restoreDefaults()
        WindowShortcuts.Action.copyTranslation.save(ScreenShortcuts.Action.quick.standard)
        XCTAssertTrue(conflicts.hasConflicts)
        XCTAssertEqual(conflicts.totalCount, 2)

        var notifications = 0
        let token = NotificationCenter.default.addObserver(forName: ScreenShortcuts.didChange, object: nil, queue: .main) { _ in
            notifications += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        conflicts.resolveAll()
        XCTAssertEqual(notifications, 1, "resolveAll should post a single batch notification")
        XCTAssertFalse(conflicts.hasConflicts)
        XCTAssertEqual(WindowShortcuts.Action.copyTranslation.combination, ScreenShortcuts.Action.quick.standard,
                       "Once .quick moved to free keys, .copyTranslation no longer conflicted and keeps its keys")
    }

    func testWindowShortcutProbeHandlesOptionOnlyRepeatSuppressionIMEAndTextNavigation() throws {
        final class FakeKeyWindow: NSWindow {
            var activeKey = true
            override var isKeyWindow: Bool { activeKey }
            override var isVisible: Bool { activeKey }
        }

        let window = FakeKeyWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 100))
        let receiver = WindowShortcutProbe.Receiver(frame: .zero)
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 30))
        content.addSubview(receiver)
        content.addSubview(editor)
        window.contentView = content

        var fired = 0
        receiver.perform = { fired += 1 }
        receiver.enabled = true

        func keyEvent(_ code: Int, _ flags: NSEvent.ModifierFlags, repeat isRepeat: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil,
                                           characters: "", charactersIgnoringModifiers: "",
                                           isARepeat: isRepeat, keyCode: UInt16(code)))
        }

        // Option-only shortcut fires and swallows initial press, swallows repeat without re-firing when allowsRepeat is false.
        receiver.combination = KeyCombination(key: kVK_ANSI_K, modifiers: optionKey)
        receiver.allowsRepeat = false
        XCTAssertNil(receiver.handle(try keyEvent(kVK_ANSI_K, [.option])))
        XCTAssertEqual(fired, 1)
        XCTAssertNil(receiver.handle(try keyEvent(kVK_ANSI_K, [.option], repeat: true)), "Repeat is still swallowed")
        XCTAssertEqual(fired, 1, "Non-repeatable action must not thrash on key repeat")

        // Repeatable action (PDF paging) fires on repeat.
        receiver.allowsRepeat = true
        XCTAssertNil(receiver.handle(try keyEvent(kVK_ANSI_K, [.option], repeat: true)))
        XCTAssertEqual(fired, 2)

        // Inactive / non-key window passes event through untouched.
        window.activeKey = false
        XCTAssertNotNil(receiver.handle(try keyEvent(kVK_ANSI_K, [.option])))
        XCTAssertEqual(fired, 2)
        window.activeKey = true

        // Active IME composition (marked text) passes event through untouched.
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertNotNil(receiver.handle(try keyEvent(kVK_ANSI_K, [.option])))
        XCTAssertEqual(fired, 2)
        editor.unmarkText()

        // Focused text editor receives ⌘← when yieldsTextNavigation is true (e.g. Page number field in Documents),
        // while non-navigation shortcuts (e.g. ⌘↩) still fire.
        receiver.yieldsTextNavigation = true
        receiver.combination = KeyCombination(key: kVK_LeftArrow, modifiers: cmdKey)
        XCTAssertNotNil(receiver.handle(try keyEvent(kVK_LeftArrow, [.command])))
        XCTAssertEqual(fired, 2)

        receiver.combination = KeyCombination(key: kVK_Return, modifiers: cmdKey)
        XCTAssertNil(receiver.handle(try keyEvent(kVK_Return, [.command])))
        XCTAssertEqual(fired, 3)

        // Recorder stops and passes events through when its host window is no longer key.
        let recorder = ShortcutRecorder()
        recorder.hostWindow = window
        recorder.start(.copyTranslation)
        XCTAssertTrue(ScreenShortcuts.isRecording)
        window.activeKey = false
        let stray = try keyEvent(kVK_Delete, [])
        XCTAssertNotNil(recorder.handleEventFromMonitorForTesting(stray), "Non-key recorder must stop and pass event through")
        XCTAssertFalse(ScreenShortcuts.isRecording)
        XCTAssertEqual(WindowShortcuts.Action.copyTranslation.combination, WindowShortcuts.Action.copyTranslation.standard)
    }
}
