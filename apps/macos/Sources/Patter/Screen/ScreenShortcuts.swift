import AppKit
import Carbon
import SwiftUI

/// A key with modifiers, in the units Carbon registers.
struct KeyCombination: Equatable {
    var key: UInt32
    var modifiers: UInt32

    init(key: Int, modifiers: Int) { self.key = UInt32(key); self.modifiers = UInt32(modifiers) }
    /// Nil without Control, Option or Command, which would swallow ordinary typing.
    init?(event: NSEvent) {
        let flags = event.modifierFlags
        var modifiers = 0
        if flags.contains(.control) { modifiers |= controlKey }
        if flags.contains(.option) { modifiers |= optionKey }
        if flags.contains(.command) { modifiers |= cmdKey }
        guard modifiers != 0 else { return nil }
        if flags.contains(.shift) { modifiers |= shiftKey }
        self.init(key: Int(event.keyCode), modifiers: modifiers)
    }
    init?(stored: String) {
        let parts = stored.split(separator: ":").compactMap { UInt32($0) }
        guard parts.count == 2 else { return nil }
        key = parts[0]; modifiers = parts[1]
    }
    var stored: String { "\(key):\(modifiers)" }

    var title: String {
        var text = ""
        for (mask, symbol) in [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")] where modifiers & UInt32(mask) != 0 { text += symbol }
        return text + KeyboardLayout.title(for: UInt16(key))
    }
}

enum KeyboardLayout {
    private static let named: [Int: String] = [
        kVK_Space: "␣", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_Escape: "⎋",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]
    static func title(for key: UInt16) -> String { named[Int(key)] ?? character(for: key).uppercased() }

    static func character(for key: UInt16) -> String {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return "" }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { bytes in
            guard let layout = bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return "" }
            var dead: UInt32 = 0, length = 0
            var characters = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(layout, key, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                        OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &length, &characters)
            return status == noErr ? String(utf16CodeUnits: characters, count: length) : ""
        }
    }
    /// The key that types `letter`, so ⌘C and ⌘V also work on Dvorak and similar layouts.
    static func key(typing letter: String, fallback: Int) -> UInt16 {
        (UInt16(0)..<128).first { character(for: $0) == letter } ?? UInt16(fallback)
    }
}

/// Registers explicit key combinations without installing an event tap.
@MainActor
final class ScreenShortcuts {
    nonisolated static let didChange = Notification.Name("app.patter.screen-shortcuts")
    static let enabledKey = "screenShortcutsEnabled"
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    enum Action: String, CaseIterable, Identifiable {
        case quick, selection, rewrite, region, display
        var id: Self { self }
        var title: String {
            switch self {
            case .quick: l("Open quick translate", "打开快速翻译")
            case .selection: l("Translate selection or clipboard", "翻译选中文字或剪贴板")
            case .rewrite: l("Replace selection with its translation", "将选中文字替换为译文")
            case .region: l("Translate a screen region", "框选翻译")
            case .display: l("Translate the display", "全屏快译")
            }
        }
        var standard: KeyCombination {
            let key = switch self {
            case .quick: kVK_ANSI_D
            case .selection: kVK_ANSI_T
            case .rewrite: kVK_ANSI_E
            case .region: kVK_ANSI_R
            case .display: kVK_ANSI_F
            }
            return KeyCombination(key: key, modifiers: controlKey | optionKey)
        }
        private var key: String { "shortcut." + rawValue }
        /// Nil when the user removed the shortcut.
        var combination: KeyCombination? {
            guard let saved = UserDefaults.standard.string(forKey: key) else { return standard }
            return KeyCombination(stored: saved)
        }
        func save(_ combination: KeyCombination?) {
            if combination == standard { UserDefaults.standard.removeObject(forKey: key) }
            else { UserDefaults.standard.set(combination?.stored ?? "", forKey: key) }
            NotificationCenter.default.post(name: ScreenShortcuts.didChange, object: nil)
        }
    }

    private var handler: EventHandlerRef?
    private var hotKeys: [EventHotKeyRef] = []
    /// Actions whose keys another app already holds.
    private(set) static var unavailable = Set<Action>()
    /// True while ShortcutsSection is capturing a new keystroke so Carbon does not swallow active hotkeys.
    fileprivate static var isRecording = false
    private let perform: (Action) -> Void
    init(perform: @escaping (Action) -> Void) { self.perform = perform }
    deinit {
        for reference in hotKeys { UnregisterEventHotKey(reference) }
        if let handler { RemoveEventHandler(handler) }
    }

    func configure(enabled: Bool) {
        invalidate()
        guard enabled, !Self.isRecording else { return }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, user in
            guard let event, let user else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr, id.signature == 0x50745472,
                  Action.allCases.indices.contains(Int(id.id) - 1) else {
                return OSStatus(eventNotHandledErr)
            }
            let owner = Unmanaged<ScreenShortcuts>.fromOpaque(user).takeUnretainedValue()
            let action = Action.allCases[Int(id.id) - 1]
            Task { @MainActor in owner.perform(action) }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard installed == noErr else { Self.unavailable = Set(Action.allCases); return }
        for (index, action) in Action.allCases.enumerated() {
            guard let combination = action.combination else { continue }
            var reference: EventHotKeyRef?
            let id = EventHotKeyID(signature: 0x50745472, id: UInt32(index + 1))
            let code = RegisterEventHotKey(combination.key, combination.modifiers, id, GetApplicationEventTarget(), 0, &reference)
            if code == noErr, let reference { hotKeys.append(reference) } else { Self.unavailable.insert(action) }
        }
    }
    func invalidate() {
        for reference in hotKeys { UnregisterEventHotKey(reference) }
        hotKeys.removeAll()
        Self.unavailable = []
        if let handler { RemoveEventHandler(handler); self.handler = nil }
    }
}

/// One row per action: click the keys, press new ones. Delete removes the shortcut, Escape keeps it.
struct ShortcutsSection: View {
    @AppStorage(ScreenShortcuts.enabledKey) private var enabled = true
    @State private var recording: ScreenShortcuts.Action?
    @State private var combinations: [ScreenShortcuts.Action: KeyCombination] = [:]
    @State private var unavailable = Set<ScreenShortcuts.Action>()
    @State private var monitor: Any?

    var body: some View {
        Section {
            Toggle(l("Global shortcuts", "全局快捷键"), isOn: $enabled)
                .onChange(of: enabled) { _, _ in stop(); NotificationCenter.default.post(name: ScreenShortcuts.didChange, object: nil) }
            ForEach(ScreenShortcuts.Action.allCases) { action in
                LabeledContent {
                    Button { recording == action ? stop() : record(action) } label: {
                        Text(recording == action ? l("Press keys…", "请按下按键…") : combinations[action]?.title ?? l("None", "无"))
                            .monospaced(recording != action).frame(minWidth: 84)
                    }
                    .accessibilityLabel(l("Change shortcut", "更改快捷键") + " · " + action.title)
                } label: {
                    SettingsLabel(title: action.title,
                                  detail: unavailable.contains(action) ? l("Another app uses these keys.", "其他应用正在使用这组按键。") : nil)
                }
            }
            .disabled(!enabled)
        } header: { Text(l("Shortcuts", "快捷键")) }
          footer: { SettingsFooter(l("Click a shortcut to change it. Press Delete to remove it.", "点击快捷键即可更改，按 Delete 键清除。")) }
        .onAppear(perform: reload)
        .onDisappear(perform: stop)
        .onReceive(NotificationCenter.default.publisher(for: ScreenShortcuts.didChange).receive(on: DispatchQueue.main)) { _ in reload() }
    }

    private func reload() {
        combinations = Dictionary(uniqueKeysWithValues: ScreenShortcuts.Action.allCases.compactMap { action in action.combination.map { (action, $0) } })
        unavailable = ScreenShortcuts.unavailable
    }
    private func record(_ action: ScreenShortcuts.Action) {
        stop(notify: false)
        recording = action
        ScreenShortcuts.isRecording = true
        NotificationCenter.default.post(name: ScreenShortcuts.didChange, object: nil)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == UInt16(kVK_Escape) { stop(); return nil }
            if [UInt16(kVK_Delete), UInt16(kVK_ForwardDelete)].contains(event.keyCode), event.modifierFlags.isDisjoint(with: [.control, .option, .command]) {
                stop(notify: false); action.save(nil); return nil
            }
            guard let combination = KeyCombination(event: event) else { NSSound.beep(); return nil }
            stop(notify: false)
            // Two actions can't share keys; the newer choice wins.
            for other in ScreenShortcuts.Action.allCases where other != action && other.combination == combination { other.save(nil) }
            action.save(combination)
            return nil
        }
    }
    private func stop() { stop(notify: true) }
    private func stop(notify: Bool) {
        let wasRecording = ScreenShortcuts.isRecording
        ScreenShortcuts.isRecording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = nil
        if notify && wasRecording {
            NotificationCenter.default.post(name: ScreenShortcuts.didChange, object: nil)
        }
    }
}
