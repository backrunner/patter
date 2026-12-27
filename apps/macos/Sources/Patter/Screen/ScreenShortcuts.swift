import AppKit
import Carbon
import SwiftUI

/// A key with modifiers, in the units Carbon registers.
struct KeyCombination: Hashable, Sendable {
    var key: UInt32
    var modifiers: UInt32

    init(key: Int, modifiers: Int) { self.key = UInt32(key); self.modifiers = UInt32(modifiers) }
    /// Nil without Control, Option or Command, which would swallow ordinary typing.
    init?(event: NSEvent) {
        let modifiers = event.modifierFlags.carbon
        guard modifiers & ~shiftKey != 0,
              !KeyboardLayout.title(for: event.keyCode).isEmpty,
              KeyboardLayout.keyEquivalent(for: event.keyCode) != nil else { return nil }
        self.init(key: Int(event.keyCode), modifiers: modifiers)
    }
    init?(stored: String) {
        let parts = stored.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let k = UInt32(parts[0]), let m = UInt32(parts[1]),
              k < 0xFFFF, m <= 0xFFFF,
              m & UInt32(controlKey | optionKey | cmdKey) != 0 else { return nil }
        key = k; modifiers = m
    }
    var stored: String { "\(key):\(modifiers)" }

    var title: String {
        var text = ""
        for (mask, symbol) in [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")] where modifiers & UInt32(mask) != 0 { text += symbol }
        return text + KeyboardLayout.title(for: UInt16(key))
    }

    var eventModifiers: SwiftUI.EventModifiers {
        var result: SwiftUI.EventModifiers = []
        if modifiers & UInt32(controlKey) != 0 { result.insert(.control) }
        if modifiers & UInt32(optionKey) != 0 { result.insert(.option) }
        if modifiers & UInt32(shiftKey) != 0 { result.insert(.shift) }
        if modifiers & UInt32(cmdKey) != 0 { result.insert(.command) }
        if KeyboardLayout.isKeypad(UInt16(key)) { result.insert(.numericPad) }
        return result
    }

    var keyEquivalent: KeyEquivalent? {
        KeyboardLayout.keyEquivalent(for: UInt16(key))
    }

    var keyboardShortcut: KeyboardShortcut? {
        guard let keyEquivalent else { return nil }
        return KeyboardShortcut(keyEquivalent, modifiers: eventModifiers, localization: .custom)
    }
}

enum KeyboardLayout {
    private static let functionKeys: [Int: Int] = [
        kVK_F1: 1, kVK_F2: 2, kVK_F3: 3, kVK_F4: 4, kVK_F5: 5, kVK_F6: 6, kVK_F7: 7, kVK_F8: 8, kVK_F9: 9, kVK_F10: 10,
        kVK_F11: 11, kVK_F12: 12, kVK_F13: 13, kVK_F14: 14, kVK_F15: 15, kVK_F16: 16, kVK_F17: 17, kVK_F18: 18, kVK_F19: 19, kVK_F20: 20,
    ]
    private static let keypadCharacters: [Int: (title: String, key: Character)] = [
        kVK_ANSI_Keypad0: ("Num 0", "0"), kVK_ANSI_Keypad1: ("Num 1", "1"), kVK_ANSI_Keypad2: ("Num 2", "2"),
        kVK_ANSI_Keypad3: ("Num 3", "3"), kVK_ANSI_Keypad4: ("Num 4", "4"), kVK_ANSI_Keypad5: ("Num 5", "5"),
        kVK_ANSI_Keypad6: ("Num 6", "6"), kVK_ANSI_Keypad7: ("Num 7", "7"), kVK_ANSI_Keypad8: ("Num 8", "8"),
        kVK_ANSI_Keypad9: ("Num 9", "9"), kVK_ANSI_KeypadDecimal: ("Num .", "."), kVK_ANSI_KeypadMultiply: ("Num *", "*"),
        kVK_ANSI_KeypadPlus: ("Num +", "+"), kVK_ANSI_KeypadDivide: ("Num /", "/"), kVK_ANSI_KeypadMinus: ("Num -", "-"),
        kVK_ANSI_KeypadEquals: ("Num =", "="), kVK_JIS_KeypadComma: ("Num ,", ","),
    ]
    private static let named: [Int: String] = {
        var map: [Int: String] = [
            kVK_Space: "␣", kVK_Return: "↩", kVK_ANSI_KeypadEnter: "⌤", kVK_ANSI_KeypadClear: "⌧",
            kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_Escape: "⎋",
            kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
            kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
            kVK_Help: "Help", kVK_JIS_Eisu: "英数", kVK_JIS_Kana: "かな", kVK_ContextualMenu: "Menu",
        ]
        for (code, index) in functionKeys { map[code] = "F\(index)" }
        for (code, entry) in keypadCharacters { map[code] = entry.title }
        return map
    }()
    static func title(for key: UInt16) -> String { named[Int(key)] ?? character(for: key).uppercased() }

    static func isKeypad(_ key: UInt16) -> Bool {
        let code = Int(key)
        return code == kVK_ANSI_KeypadEnter || code == kVK_ANSI_KeypadClear || keypadCharacters[code] != nil
    }

    static func isTextNavigationOrDelete(_ key: Int) -> Bool {
        switch key {
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
             kVK_Delete, kVK_ForwardDelete, kVK_Home, kVK_End:
            return true
        default:
            return false
        }
    }

    static func keyEquivalent(for key: UInt16) -> KeyEquivalent? {
        switch Int(key) {
        case kVK_Return, kVK_ANSI_KeypadEnter: return .return
        case kVK_Tab: return .tab
        case kVK_Space: return .space
        case kVK_Delete: return .delete
        case kVK_ForwardDelete: return .deleteForward
        case kVK_Escape: return .escape
        case kVK_LeftArrow: return .leftArrow
        case kVK_RightArrow: return .rightArrow
        case kVK_UpArrow: return .upArrow
        case kVK_DownArrow: return .downArrow
        case kVK_Home: return .home
        case kVK_End: return .end
        case kVK_PageUp: return .pageUp
        case kVK_PageDown: return .pageDown
        case kVK_ANSI_KeypadClear: return .clear
        case kVK_Help:
            return UnicodeScalar(NSHelpFunctionKey).map { KeyEquivalent(Character($0)) }
        case kVK_ContextualMenu:
            return UnicodeScalar(NSMenuFunctionKey).map { KeyEquivalent(Character($0)) }
        default:
            if let entry = keypadCharacters[Int(key)] {
                return KeyEquivalent(entry.key)
            }
            if let index = functionKeys[Int(key)], let scalar = UnicodeScalar(NSF1FunctionKey + index - 1) {
                return KeyEquivalent(Character(scalar))
            }
            guard let char = character(for: key).lowercased().first else { return nil }
            return KeyEquivalent(char)
        }
    }

    /// `modifiers` are Carbon's; without them this is the key's own label.
    static func character(for key: UInt16, modifiers: Int = 0) -> String {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return "" }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        let translated: String = data.withUnsafeBytes { bytes in
            guard let layout = bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return "" }
            var dead: UInt32 = 0, length = 0
            var characters = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(layout, key, UInt16(kUCKeyActionDisplay), UInt32(modifiers >> 8) & 0xFF, UInt32(LMGetKbdType()),
                                        OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &length, &characters)
            return status == noErr ? String(utf16CodeUnits: characters, count: length) : ""
        }
        if translated.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) { return "" }
        return translated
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
        func save(_ combination: KeyCombination?, notify: Bool = true) {
            if combination == standard { UserDefaults.standard.removeObject(forKey: key) }
            else { UserDefaults.standard.set(combination?.stored ?? "", forKey: key) }
            if notify { NotificationCenter.default.post(name: ScreenShortcuts.didChange, object: nil) }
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

    static func restoreDefaults(notify: Bool = true) {
        for action in Action.allCases { UserDefaults.standard.removeObject(forKey: action.key) }
        if notify { NotificationCenter.default.post(name: didChange, object: nil) }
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

/// Customizable shortcuts scoped to Patter's own windows and panels.
enum WindowShortcuts {
    enum Scope: Equatable, Sendable {
        case quickTranslate, captions, screen, documents
    }

    enum Action: String, CaseIterable, Identifiable, Sendable {
        case copyTranslation
        case applyTranslation
        case toggleCaptions
        case captureRegion
        case previousPage
        case nextPage

        var id: Self { self }

        var scope: Scope {
            switch self {
            case .copyTranslation, .applyTranslation: .quickTranslate
            case .toggleCaptions: .captions
            case .captureRegion: .screen
            case .previousPage, .nextPage: .documents
            }
        }

        var title: String {
            switch self {
            case .copyTranslation: l("Copy translation", "复制译文")
            case .applyTranslation: l("Insert or replace with translation", "插入译文或替换原文")
            case .toggleCaptions: l("Start or stop captions", "开始或停止字幕")
            case .captureRegion: l("Select region", "框选翻译")
            case .previousPage: l("Previous page", "上一页")
            case .nextPage: l("Next page", "下一页")
            }
        }

        var detail: String {
            switch self {
            case .copyTranslation: l("In Quick Translate and the Translate page", "在快速翻译小窗和「翻译」页中")
            case .applyTranslation: l("Sends the translation from Quick Translate to the focused field", "从快速翻译小窗将译文填入当前输入框")
            case .toggleCaptions: l("In the menu bar panel and Live Captions", "在菜单栏面板和「实时字幕」页中")
            case .captureRegion: l("Starts region capture on the Screen Translation page", "在「屏幕翻译」页发起框选")
            case .previousPage: l("While reading a multi-page PDF in Documents", "在「文档翻译」页查看多页 PDF 时")
            case .nextPage: l("While reading a multi-page PDF in Documents", "在「文档翻译」页查看多页 PDF 时")
            }
        }

        var icon: String {
            switch self {
            case .copyTranslation: "doc.on.doc"
            case .applyTranslation: "arrow.turn.down.left"
            case .toggleCaptions: "waveform"
            case .captureRegion: "viewfinder"
            case .previousPage: "chevron.left"
            case .nextPage: "chevron.right"
            }
        }

        var standard: KeyCombination {
            switch self {
            case .copyTranslation:
                KeyCombination(key: Int(KeyboardLayout.key(typing: "c", fallback: kVK_ANSI_C)), modifiers: cmdKey | shiftKey)
            case .applyTranslation, .toggleCaptions, .captureRegion:
                KeyCombination(key: kVK_Return, modifiers: cmdKey)
            case .previousPage:
                KeyCombination(key: kVK_LeftArrow, modifiers: cmdKey)
            case .nextPage:
                KeyCombination(key: kVK_RightArrow, modifiers: cmdKey)
            }
        }

        var allowsRepeat: Bool {
            self == .previousPage || self == .nextPage
        }

        var yieldsTextNavigationToEditor: Bool {
            scope != .quickTranslate
        }

        fileprivate var key: String { "windowShortcut." + rawValue }
        var isCustom: Bool { UserDefaults.standard.object(forKey: key) != nil }
        /// Nil when the user removed the shortcut.
        var combination: KeyCombination? {
            guard let saved = UserDefaults.standard.string(forKey: key) else { return standard }
            return KeyCombination(stored: saved)
        }
        func save(_ combination: KeyCombination?, notify: Bool = true) {
            if combination == standard { UserDefaults.standard.removeObject(forKey: key) }
            else { UserDefaults.standard.set(combination?.stored ?? "", forKey: key) }
            if notify { NotificationCenter.default.post(name: ScreenShortcuts.didChange, object: nil) }
        }

        /// Appends the active shortcut in parentheses, or omits it when the shortcut is removed.
        func help(_ en: String, _ zh: String, keys: KeyCombination?? = nil) -> String {
            let resolved = keys ?? combination
            return help(en, zh, title: resolved?.title)
        }

        func help(_ en: String, _ zh: String, title: String?) -> String {
            guard let title, !title.isEmpty else { return l(en, zh) }
            return l("\(en) (\(title))", "\(zh)（\(title)）")
        }
    }

    static func restoreDefaults(notify: Bool = true) {
        for action in Action.allCases { UserDefaults.standard.removeObject(forKey: action.key) }
        if notify { NotificationCenter.default.post(name: ScreenShortcuts.didChange, object: nil) }
    }
}

extension View {
    /// Binds a customizable in-window shortcut, updating live and respecting `.disabled(...)` placed outside it.
    func windowShortcut(_ action: WindowShortcuts.Action, perform: @escaping () -> Void) -> some View {
        modifier(WindowShortcutModifier(action: action, perform: perform))
    }
}

private struct WindowShortcutModifier: ViewModifier {
    let action: WindowShortcuts.Action
    let perform: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var combination: KeyCombination?
    @State private var shortcut: KeyboardShortcut?
    @State private var recording = ScreenShortcuts.isRecording

    init(action: WindowShortcuts.Action, perform: @escaping () -> Void) {
        self.action = action
        self.perform = perform
        let initial = action.combination
        _combination = State(initialValue: initial)
        _shortcut = State(initialValue: initial?.keyboardShortcut)
    }

    func body(content: Content) -> some View {
        content
            .keyboardShortcut(recording ? nil : shortcut)
            .background(
                WindowShortcutProbe(
                    combination: combination,
                    enabled: isEnabled && !recording,
                    allowsRepeat: action.allowsRepeat,
                    yieldsTextNavigation: action.yieldsTextNavigationToEditor,
                    perform: perform
                )
                .frame(width: 0, height: 0).accessibilityHidden(true)
            )
            .onReceive(NotificationCenter.default.publisher(for: ScreenShortcuts.didChange).receive(on: DispatchQueue.main)) { _ in
                let updated = action.combination
                combination = updated
                shortcut = updated?.keyboardShortcut
                recording = ScreenShortcuts.isRecording
            }
    }
}

struct WindowShortcutProbe: NSViewRepresentable {
    final class Receiver: NSView {
        var combination: KeyCombination?
        var enabled = true
        var allowsRepeat = false
        var yieldsTextNavigation = false
        var perform: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            syncMonitor()
        }

        func handle(_ event: NSEvent) -> NSEvent? {
            guard enabled, !ScreenShortcuts.isRecording,
                  !isHiddenOrHasHiddenAncestor,
                  let target = combination,
                  let host = window, host.isVisible, host.isKeyWindow, host.attachedSheet == nil,
                  KeyCombination(event: event) == target else {
                return event
            }
            if let client = host.firstResponder as? NSTextInputClient, client.hasMarkedText() {
                return event
            }
            if yieldsTextNavigation, host.firstResponder is NSTextView,
               target.modifiers & UInt32(controlKey) == 0,
               KeyboardLayout.isTextNavigationOrDelete(Int(target.key)) {
                return event
            }
            if !event.isARepeat || allowsRepeat {
                perform?()
            }
            return nil
        }

        func syncMonitor() {
            if window != nil, combination != nil, enabled {
                guard monitor == nil else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    self?.handle(event) ?? event
                }
            } else if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }

    let combination: KeyCombination?
    let enabled: Bool
    let allowsRepeat: Bool
    let yieldsTextNavigation: Bool
    let perform: () -> Void

    func makeNSView(context: Context) -> Receiver {
        let view = Receiver(frame: .zero)
        view.combination = combination
        view.enabled = enabled
        view.allowsRepeat = allowsRepeat
        view.yieldsTextNavigation = yieldsTextNavigation
        view.perform = perform
        return view
    }

    func updateNSView(_ nsView: Receiver, context: Context) {
        nsView.combination = combination
        nsView.enabled = enabled
        nsView.allowsRepeat = allowsRepeat
        nsView.yieldsTextNavigation = yieldsTextNavigation
        nsView.perform = perform
        nsView.syncMonitor()
    }

    static func dismantleNSView(_ nsView: Receiver, coordinator: ()) {
        nsView.enabled = false
        nsView.syncMonitor()
    }
}
