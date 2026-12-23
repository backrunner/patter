import AppKit
import Carbon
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
}
