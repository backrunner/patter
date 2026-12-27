import AppKit
import Carbon

/// Something else that already responds to a key combination.
enum ShortcutConflict: Equatable {
    /// Another Patter global action.
    case action(ScreenShortcuts.Action)
    /// Another Patter in-window action.
    case windowAction(WindowShortcuts.Action)
    /// Multiple Patter in-window actions across different scopes.
    case windowActions([WindowShortcuts.Action])
    /// A shortcut from System Settings, by name when Patter knows it.
    case system(String?)
    /// Another app, by name unless macOS only reports that the keys are taken.
    case app(String?)
    /// A menu command or editing key that every app uses.
    case command(String)
    /// The character these keys type.
    case typing(String)

    var isPatterAction: Bool {
        switch self {
        case .action, .windowAction, .windowActions: true
        default: false
        }
    }

    var message: String {
        switch self {
        case .action(let other): l("Already used in Patter for “\(other.title)”.", "已用于 Patter 的「\(other.title)」。")
        case .windowAction(let other): l("Already used in Patter for “\(other.title)”.", "已用于 Patter 的「\(other.title)」。")
        case .windowActions(let actions):
            if let first = actions.first {
                actions.count == 1
                    ? l("Already used in Patter for “\(first.title)”.", "已用于 Patter 的「\(first.title)」。")
                    : l("Already used in Patter for “\(first.title)” and \(actions.count - 1) more.",
                        "已用于 Patter 的「\(first.title)」等 \(actions.count) 项功能。")
            } else {
                l("Already used in Patter.", "已用于 Patter 的其他功能。")
            }
        case .system(let name?): l("macOS uses these keys for \(name).", "macOS 已将这组按键用于「\(name)」。")
        case .system(nil): l("macOS uses these keys for one of its own shortcuts.", "macOS 自带的快捷键正在使用这组按键。")
        case .app(let name?): l("\(name) uses these keys too.", "\(name) 也在使用这组按键。")
        case .app(nil): l("Another app has reserved these keys.", "其他应用已占用这组按键。")
        case .command(let name): l("Apps use these keys for \(name), which would stop working.", "各应用用这组按键「\(name)」，设为快捷键后将失效。")
        case .typing(let character): l("These keys type “\(character)”, which you could no longer enter.", "这组按键用于输入“\(character)”，设置后将无法输入。")
        }
    }
}

/// A combination someone else uses, and what for.
struct NamedShortcut: Equatable, Sendable {
    let combination: KeyCombination
    let name: String?
}

/// Decides whether a combination is free. Its inputs are values, so tests need no real shortcuts.
struct ShortcutDetector {
    var assigned: [ScreenShortcuts.Action: KeyCombination] = [:]
    var windowAssigned: [WindowShortcuts.Action: KeyCombination] = [:]
    var system: [NamedShortcut] = []
    var apps: [NamedShortcut] = []
    /// Whether another process holds the keys exclusively.
    var claimed: (KeyCombination) -> Bool = { _ in false }

    func conflict(_ keys: KeyCombination, for action: ScreenShortcuts.Action) -> ShortcutConflict? {
        if let other = ScreenShortcuts.Action.allCases.first(where: { $0 != action && assigned[$0] == keys }) { return .action(other) }
        let windowMatches = WindowShortcuts.Action.allCases.filter { windowAssigned[$0] == keys }
        if windowMatches.count == 1, let only = windowMatches.first { return .windowAction(only) }
        if windowMatches.count > 1 { return .windowActions(windowMatches) }
        if let match = system.first(where: { $0.combination == keys }) { return .system(match.name) }
        if let match = apps.first(where: { $0.combination == keys }) { return .app(match.name) }
        if claimed(keys) { return .app(nil) }
        if let command = Self.command(keys) { return .command(command) }
        return Self.typed(keys).map { .typing($0) }
    }

    func conflict(_ keys: KeyCombination, for action: WindowShortcuts.Action, globalEnabled: Bool = true) -> ShortcutConflict? {
        if let other = WindowShortcuts.Action.allCases.first(where: { $0 != action && $0.scope == action.scope && windowAssigned[$0] == keys }) {
            return .windowAction(other)
        }
        if globalEnabled, let other = ScreenShortcuts.Action.allCases.first(where: { assigned[$0] == keys }) {
            return .action(other)
        }
        if let match = system.first(where: { $0.combination == keys }) { return .system(match.name) }
        if let match = apps.first(where: { $0.combination == keys }) { return .app(match.name) }
        if claimed(keys) { return .app(nil) }
        if let command = Self.command(keys, textEditing: action.scope == .quickTranslate) { return .command(command) }
        return Self.typed(keys).map { .typing($0) }
    }

    /// The same key with modifiers nobody uses, keeping close to the current ones.
    func suggestion(for action: ScreenShortcuts.Action) -> KeyCombination? {
        let key = Int((assigned[action] ?? action.standard).key)
        return [controlKey | optionKey, controlKey | optionKey | shiftKey, controlKey | optionKey | cmdKey,
                controlKey | shiftKey | cmdKey, optionKey | shiftKey | cmdKey]
            .map { KeyCombination(key: key, modifiers: $0) }
            .first { conflict($0, for: action) == nil }
    }

    func suggestion(for action: WindowShortcuts.Action, globalEnabled: Bool = true) -> KeyCombination? {
        let key = Int((windowAssigned[action] ?? action.standard).key)
        return [cmdKey, cmdKey | shiftKey, optionKey | cmdKey, controlKey | cmdKey,
                controlKey | optionKey, controlKey | optionKey | shiftKey, controlKey | shiftKey | cmdKey, optionKey | shiftKey | cmdKey]
            .map { KeyCombination(key: key, modifiers: $0) }
            .first { conflict($0, for: action, globalEnabled: globalEnabled) == nil }
    }

    private static func command(_ keys: KeyCombination, textEditing: Bool = true) -> String? {
        let modifiers = Int(keys.modifiers)
        let editing = [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Delete, kVK_ForwardDelete]
        if textEditing, modifiers & controlKey == 0, editing.contains(Int(keys.key)) { return l("moving or deleting in text", "移动光标或删除文字") }
        guard modifiers == cmdKey || modifiers == cmdKey | shiftKey else { return nil }
        if Int(keys.key) == kVK_Tab { return l("switching apps", "切换应用") }
        let shifted = modifiers & shiftKey != 0
        switch KeyboardLayout.character(for: UInt16(keys.key)).lowercased() {
        case "c" where !shifted: return l("Copy", "复制")
        case "v": return l("Paste", "粘贴")
        case "x" where !shifted: return l("Cut", "剪切")
        case "z": return shifted ? l("Redo", "重做") : l("Undo", "撤销")
        case "a" where !shifted: return l("Select All", "全选")
        case "s": return l("Save", "保存")
        case "w": return l("Close", "关闭")
        case "q": return shifted ? l("Log Out", "退出登录") : l("Quit", "退出应用")
        case "n": return l("New", "新建")
        case "o" where !shifted: return l("Open", "打开")
        case "p" where !shifted: return l("Print", "打印")
        case "f" where !shifted: return l("Find", "查找")
        case "g": return l("Find Next", "查找下一个")
        case "t": return l("New Tab", "新建标签页")
        case "r" where !shifted: return l("Reload", "刷新")
        case "h" where !shifted: return l("Hide", "隐藏应用")
        case "m" where !shifted: return l("Minimize", "最小化窗口")
        case "," where !shifted: return l("Settings", "打开设置")
        default: return nil
        }
    }

    /// Option, alone or with Shift, types symbols and accents.
    private static func typed(_ keys: KeyCombination) -> String? {
        let modifiers = Int(keys.modifiers)
        guard modifiers == optionKey || modifiers == optionKey | shiftKey else { return nil }
        let character = KeyboardLayout.character(for: UInt16(keys.key), modifiers: modifiers)
        guard let scalar = character.unicodeScalars.first, !CharacterSet.controlCharacters.contains(scalar),
              !(0xF700...0xF8FF).contains(scalar.value) || scalar.value == 0xF8FF else { return nil }
        return character == " " || character == "\u{A0}" ? l("space", "空格") : character
    }
}

/// Shortcuts from System Settings → Keyboard.
enum SystemShortcuts {
    private static let modifierMask = cmdKey | shiftKey | optionKey | controlKey
    private static let globe = 1 << 17
    /// Keys that carry the Fn flag even when Fn isn't held.
    private static let functionKeys: Set<Int> = [
        kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete, kVK_Help,
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
        kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    ]

    static func current() -> [NamedShortcut] {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let rows = list?.takeRetainedValue() as? [[String: Any]] else { return [] }
        let saved = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, "com.apple.symbolichotkeys" as CFString) as? [String: Any]
        return parse(rows, saved: saved ?? [:])
    }

    /// `rows` say which keys are active; `saved` says what the ones the user has touched are for.
    static func parse(_ rows: [[String: Any]], saved: [String: Any]) -> [NamedShortcut] {
        var names = standardNames
        for (id, entry) in saved {
            guard let name = Int(id).flatMap(name), let entry = entry as? [String: Any], (entry["enabled"] as? NSNumber)?.boolValue == true,
                  let value = entry["value"] as? [String: Any], let numbers = value["parameters"] as? [NSNumber], numbers.count == 3 else { continue }
            let flags = NSEvent.ModifierFlags(rawValue: numbers[2].uintValue)
            names[KeyCombination(key: numbers[1].intValue, modifiers: flags.carbon)] = name
        }
        return rows.compactMap { row in
            guard (row[kHISymbolicHotKeyEnabled as String] as? NSNumber)?.boolValue == true,
                  let key = (row[kHISymbolicHotKeyCode as String] as? NSNumber)?.intValue, (0..<0xFFFF).contains(key),
                  let modifiers = (row[kHISymbolicHotKeyModifiers as String] as? NSNumber)?.intValue,
                  modifiers & globe == 0 || functionKeys.contains(key) else { return nil }
            let keys = KeyCombination(key: key, modifiers: modifiers & modifierMask)
            return NamedShortcut(combination: keys, name: names[keys])
        }
    }

    private static let standardNames: [KeyCombination: String] = {
        var names: [KeyCombination: String] = [:]
        for (id, key, modifiers) in [
            (64, kVK_Space, cmdKey), (65, kVK_Space, cmdKey | optionKey), (60, kVK_Space, controlKey), (61, kVK_Space, controlKey | optionKey),
            (32, kVK_UpArrow, controlKey), (33, kVK_DownArrow, controlKey), (79, kVK_LeftArrow, controlKey), (81, kVK_RightArrow, controlKey),
            (28, kVK_ANSI_3, cmdKey | shiftKey), (29, kVK_ANSI_3, cmdKey | shiftKey | controlKey), (30, kVK_ANSI_4, cmdKey | shiftKey),
            (31, kVK_ANSI_4, cmdKey | shiftKey | controlKey), (184, kVK_ANSI_5, cmdKey | shiftKey), (52, kVK_ANSI_D, cmdKey | optionKey),
            (27, kVK_ANSI_Grave, cmdKey),
        ] { names[KeyCombination(key: key, modifiers: modifiers)] = name(id) }
        return names
    }()

    private static func name(_ id: Int) -> String? {
        switch id {
        case 27: l("switching windows", "切换窗口")
        case 28...31, 184: l("screenshots", "截屏")
        case 32, 34: l("Mission Control", "调度中心")
        case 33, 35: l("app windows", "应用程序窗口")
        case 36, 37: l("Show Desktop", "显示桌面")
        case 52: l("hiding the Dock", "隐藏程序坞")
        case 59: "VoiceOver"
        case 60, 61: l("switching input sources", "切换输入法")
        case 64: l("Spotlight", "聚焦搜索")
        case 65: l("Finder search", "访达搜索")
        case 79...82, 118...133: l("switching Spaces", "切换空间")
        case 160: l("Launchpad", "启动台")
        case 163: l("Notification Center", "通知中心")
        case 164: l("Dictation", "听写")
        case 175: l("Do Not Disturb", "勿扰模式")
        case 190: l("Quick Note", "快速备忘录")
        default: nil
        }
    }
}

/// Shortcuts of running apps. macOS doesn't list them, so this reads the two formats most
/// shortcut libraries save, plus the defaults of window managers that share Patter's keys.
/// Only key codes are read, and nothing is kept.
enum AppShortcuts {
    struct Application: Equatable, Sendable { let bundleID: String; let name: String }

    static func current(_ applications: [Application], folder: URL = .libraryDirectory.appending(path: "Preferences")) -> [NamedShortcut] {
        applications.flatMap { app -> [NamedShortcut] in
            // A bundle ID never holds a path separator; anything else must not leave the folder.
            guard !app.bundleID.contains("/") else { return [] }
            let file = folder.appending(path: app.bundleID + ".plist")
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            let saved = size > 0 && size < 4_000_000
                ? (try? Data(contentsOf: file)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
                : nil
            return parse(saved ?? [:], bundleID: app.bundleID).map { NamedShortcut(combination: $0, name: app.name) }
        }
    }

    static func parse(_ saved: [String: Any], bundleID: String) -> [KeyCombination] {
        let prefix = "KeyboardShortcuts_"
        var found = saved.compactMap { key, value -> KeyCombination? in
            if key.hasPrefix(prefix) {
                guard let text = value as? String, let entry = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                      let code = entry["carbonKeyCode"] as? Int, let modifiers = entry["carbonModifiers"] as? Int else { return nil }
                return combination(code, modifiers)
            }
            guard let entry = value as? [String: Any], let code = (entry["keyCode"] as? NSNumber)?.intValue,
                  let flags = (entry["modifierFlags"] as? NSNumber)?.uintValue else { return nil }
            return combination(code, NSEvent.ModifierFlags(rawValue: flags).carbon)
        }
        // Rectangle saves only what the user changed, and an entry for a removed shortcut.
        let magnet = bundleID == "com.crowdcafe.windowmagnet"
        if magnet || bundleID == "com.knollsoft.Rectangle" && (saved["alternateDefaultShortcuts"] as? NSNumber)?.boolValue == true {
            found += windowKeys.filter { magnet || saved[$0.key] == nil }.compactMap { combination($0.value, controlKey | optionKey) }
        }
        return found
    }

    private static func combination(_ key: Int, _ modifiers: Int) -> KeyCombination? {
        guard (0..<0xFFFF).contains(key), modifiers > 0, modifiers <= 0xFFFF else { return nil }
        return KeyCombination(key: key, modifiers: modifiers)
    }

    /// Control-Option defaults that Rectangle shares with Magnet, under Rectangle's names.
    private static let windowKeys = [
        "leftHalf": kVK_LeftArrow, "rightHalf": kVK_RightArrow, "topHalf": kVK_UpArrow, "bottomHalf": kVK_DownArrow,
        "topLeft": kVK_ANSI_U, "topRight": kVK_ANSI_I, "bottomLeft": kVK_ANSI_J, "bottomRight": kVK_ANSI_K,
        "firstThird": kVK_ANSI_D, "firstTwoThirds": kVK_ANSI_E, "centerThird": kVK_ANSI_F, "centerTwoThirds": kVK_ANSI_R,
        "lastTwoThirds": kVK_ANSI_T, "lastThird": kVK_ANSI_G, "maximize": kVK_Return, "center": kVK_ANSI_C, "restore": kVK_Delete,
    ]
}

/// The conflicts of Patter's current shortcuts, kept up to date for every window that shows them.
@MainActor
final class ShortcutConflicts: ObservableObject {
    static let shared = ShortcutConflicts()
    @Published private(set) var found: [ScreenShortcuts.Action: ShortcutConflict] = [:]
    @Published private(set) var windowFound: [WindowShortcuts.Action: ShortcutConflict] = [:]
    var hasConflicts: Bool { !found.isEmpty || !windowFound.isEmpty }
    var totalCount: Int { found.count + windowFound.count }
    private var apps: [NamedShortcut] = []
    private var scan: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var changeObserver: NSObjectProtocol?

    /// `apps` stands in for running apps in previews.
    init(apps: [NamedShortcut] = []) {
        self.apps = apps
        refresh()
        changeObserver = NotificationCenter.default.addObserver(forName: ScreenShortcuts.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    deinit {
        scan?.cancel()
        if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) }
    }

    /// Check again now and once running apps have been read. The first call starts following apps
    /// as they open and quit, and System Settings changes once the user returns.
    func update() {
        refresh()
        rescan()
        guard observers.isEmpty else { return }
        let work = NSWorkspace.shared.notificationCenter
        for (center, name) in [(work, NSWorkspace.didLaunchApplicationNotification), (work, NSWorkspace.didTerminateApplicationNotification),
                               (NotificationCenter.default, NSApplication.didBecomeActiveNotification)] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.rescan() }
            })
        }
    }

    var detector: ShortcutDetector {
        ShortcutDetector(
            assigned: Dictionary(uniqueKeysWithValues: ScreenShortcuts.Action.allCases.compactMap { action in action.combination.map { (action, $0) } }),
            windowAssigned: Dictionary(uniqueKeysWithValues: WindowShortcuts.Action.allCases.compactMap { action in action.combination.map { (action, $0) } }),
            system: SystemShortcuts.current(), apps: apps, claimed: ScreenShortcuts.isClaimed
        )
    }

    private func refresh() {
        let enabled = ScreenShortcuts.enabled
        let current = detector
        var next: [ScreenShortcuts.Action: ShortcutConflict] = [:]
        if enabled {
            for (action, keys) in current.assigned { next[action] = current.conflict(keys, for: action) }
        }
        var nextWindow: [WindowShortcuts.Action: ShortcutConflict] = [:]
        for (action, keys) in current.windowAssigned {
            nextWindow[action] = current.conflict(keys, for: action, globalEnabled: enabled)
        }
        if next != found { found = next }
        if nextWindow != windowFound { windowFound = nextWindow }
    }

    /// Give every conflicting action free keys in a single batch notification.
    func resolveAll() {
        let enabled = ScreenShortcuts.enabled
        var current = detector
        var changed = false
        if enabled {
            for action in ScreenShortcuts.Action.allCases {
                guard let existing = current.assigned[action], current.conflict(existing, for: action) != nil,
                      let keys = current.suggestion(for: action) else { continue }
                current.assigned[action] = keys
                action.save(keys, notify: false)
                changed = true
            }
        }
        for action in WindowShortcuts.Action.allCases {
            guard let existing = current.windowAssigned[action],
                  current.conflict(existing, for: action, globalEnabled: enabled) != nil,
                  let keys = current.suggestion(for: action, globalEnabled: enabled) else { continue }
            current.windowAssigned[action] = keys
            action.save(keys, notify: false)
            changed = true
        }
        if changed {
            refresh()
            NotificationCenter.default.post(name: ScreenShortcuts.didChange, object: nil)
        }
    }

    private func rescan() {
        scan?.cancel()
        let applications = NSWorkspace.shared.runningApplications.compactMap { app -> AppShortcuts.Application? in
            guard app.processIdentifier != getpid(), app.activationPolicy != .prohibited, let id = app.bundleIdentifier else { return nil }
            return .init(bundleID: id, name: app.localizedName ?? id)
        }
        scan = Task {
            // A new app needs a moment to save its first shortcuts; several may open together.
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let list = await Task.detached(priority: .utility) { AppShortcuts.current(applications) }.value
            guard !Task.isCancelled else { return }
            apps = list
            refresh()
        }
    }
}

extension NSEvent.ModifierFlags {
    var carbon: Int {
        (contains(.control) ? controlKey : 0) | (contains(.option) ? optionKey : 0) | (contains(.shift) ? shiftKey : 0) | (contains(.command) ? cmdKey : 0)
    }
}
