import AppKit
import Carbon

/// A key with modifiers, in the units Carbon registers.
struct KeyCombination: Hashable, Sendable {
    var key: UInt32
    var modifiers: UInt32

    init(key: Int, modifiers: Int) { self.key = UInt32(key); self.modifiers = UInt32(modifiers) }
    /// Nil without Control, Option or Command, which would swallow ordinary typing.
    init?(event: NSEvent) {
        let modifiers = event.modifierFlags.carbon
        guard modifiers & ~shiftKey != 0 else { return nil }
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

    /// `modifiers` are Carbon's; without them this is the key's own label.
    static func character(for key: UInt16, modifiers: Int = 0) -> String {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return "" }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { bytes in
            guard let layout = bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return "" }
            var dead: UInt32 = 0, length = 0
            var characters = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(layout, key, UInt16(kUCKeyActionDisplay), UInt32(modifiers >> 8) & 0xFF, UInt32(LMGetKbdType()),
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
        fileprivate var key: String { "shortcut." + rawValue }
        var isCustom: Bool { UserDefaults.standard.object(forKey: key) != nil }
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
    /// Keys Patter holds now, and the ones among them that another process reserved first.
    private static var registered = Set<KeyCombination>()
    private static var reserved = Set<KeyCombination>()
    private static var suspension: UnsafeMutableRawPointer?

    /// While the user records new keys, neither Patter nor (with Accessibility) macOS acts on them.
    /// macOS ends the suspension by itself if Patter quits or loses focus.
    static var isRecording = false {
        didSet {
            guard isRecording != oldValue else { return }
            if isRecording { suspension = PushSymbolicHotKeyMode(OptionBits(kHIHotKeyModeAllDisabled)) }
            else if let token = suspension { PopSymbolicHotKeyMode(token); suspension = nil }
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }

    /// Whether another process reserved these keys. An app that registers them without reserving
    /// them stays invisible to this check; `AppShortcuts` covers the ones it can.
    static func isClaimed(_ keys: KeyCombination) -> Bool {
        if registered.contains(keys) { return reserved.contains(keys) }
        var reference: EventHotKeyRef?
        let code = RegisterEventHotKey(keys.key, keys.modifiers, EventHotKeyID(signature: 0x50745472, id: 0), GetApplicationEventTarget(),
                                       OptionBits(kEventHotKeyExclusive), &reference)
        if let reference { UnregisterEventHotKey(reference) }
        return code == OSStatus(eventHotKeyExistsErr)
    }

    static func restoreDefaults() {
        for action in Action.allCases { UserDefaults.standard.removeObject(forKey: action.key) }
        NotificationCenter.default.post(name: didChange, object: nil)
    }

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
        guard installed == noErr else { return }
        for (index, action) in Action.allCases.enumerated() {
            guard let combination = action.combination else { continue }
            let claimed = Self.isClaimed(combination)
            var reference: EventHotKeyRef?
            let id = EventHotKeyID(signature: 0x50745472, id: UInt32(index + 1))
            let code = RegisterEventHotKey(combination.key, combination.modifiers, id, GetApplicationEventTarget(), 0, &reference)
            guard code == noErr, let reference else { continue }
            hotKeys.append(reference)
            Self.registered.insert(combination)
            if claimed { Self.reserved.insert(combination) }
        }
    }
    func invalidate() {
        for reference in hotKeys { UnregisterEventHotKey(reference) }
        hotKeys.removeAll()
        Self.registered = []; Self.reserved = []
        if let handler { RemoveEventHandler(handler); self.handler = nil }
    }
}
