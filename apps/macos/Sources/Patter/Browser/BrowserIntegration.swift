import AppKit
import CaptureKit
import CryptoKit
import Darwin

enum BrowserIntegration {
    static let hostName = "app.patter.chrome"
    static let origin = "chrome-extension://jaiikgpdodnpbamlkgbndjmgiblffmml/"
    static let support = URL.applicationSupportDirectory.appending(path: "Patter")
    static let extensionFolder = support.appending(path: "ChromeExtension")
    static let manifest = URL.applicationSupportDirectory
        .appending(path: "Google/Chrome/NativeMessagingHosts/" + hostName + ".json")
    static let bundled = Bundle.main.bundleURL.appending(path: "Contents/Resources/ChromeExtension")
    private static let notificationScope = SHA256.hash(data: Data(support.standardizedFileURL.path.utf8))
        .prefix(8).map { String(format: "%02x", $0) }.joined()
    static let stopNotification = Notification.Name("app.patter.mac.stopChromeSessions." + notificationScope)
    static let activityNotification = Notification.Name("app.patter.mac.chromeActivityChanged." + notificationScope)
    static let tabRequestNotification = Notification.Name("app.patter.mac.chromeTabRequested." + notificationScope)
    static let shortcutsNotification = Notification.Name("app.patter.mac.chromeShortcutsChanged." + notificationScope)
    static func stopSessions() {
        DistributedNotificationCenter.default().postNotificationName(stopNotification, object: nil, userInfo: nil, deliverImmediately: true)
    }
    static func announceActivity() {
        DistributedNotificationCenter.default().postNotificationName(activityNotification, object: nil, userInfo: nil, deliverImmediately: true)
    }
    static func requestTab() {
        DistributedNotificationCenter.default().postNotificationName(tabRequestNotification, object: nil, userInfo: nil, deliverImmediately: true)
    }
    static func announceShortcuts() {
        DistributedNotificationCenter.default().postNotificationName(shortcutsNotification, object: nil, userInfo: nil, deliverImmediately: true)
    }

    private struct Registration: Codable {
        var name: String
        var description: String
        var path: String
        var type: String
        var allowed_origins: [String]
    }
    private static func registered() -> Registration? {
        guard let data = try? Data(contentsOf: manifest), let registration = try? JSONDecoder().decode(Registration.self, from: data),
              registration.name == hostName, registration.type == "stdio", registration.allowed_origins == [origin] else { return nil }
        return registration
    }
    static var enabled: Bool {
        guard let path = Bundle.main.executableURL?.path, registered()?.path == path else { return false }
        return (try? FileManager.default.destinationOfSymbolicLink(atPath: extensionFolder.path)) == bundled.path
    }
    static func enable() throws {
        let fm = FileManager.default
        guard let executable = Bundle.main.executableURL, fm.fileExists(atPath: bundled.appending(path: "manifest.json").path) else {
            throw PatterError(l("Open the packaged Patter app to enable Chrome.", "请从应用程序包打开 Patter 再启用 Chrome。"))
        }
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        if fm.fileExists(atPath: manifest.path), registered() == nil {
            throw PatterError(l("A different native host already uses this name.", "同名原生宿主已经存在。"))
        }
        if let existing = try? fm.destinationOfSymbolicLink(atPath: extensionFolder.path) {
            if existing != bundled.path { try fm.removeItem(at: extensionFolder) }
        }
        if (try? fm.destinationOfSymbolicLink(atPath: extensionFolder.path)) == nil {
            try fm.createSymbolicLink(at: extensionFolder, withDestinationURL: bundled)
        }
        let settings = Registration(name: hostName, description: "Patter translation and captions", path: executable.path,
                                    type: "stdio", allowed_origins: [origin])
        try fm.createDirectory(at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(settings).write(to: manifest, options: .atomic)
    }
    static func disable() throws {
        let fm = FileManager.default
        if registered() != nil { try fm.removeItem(at: manifest) }
        stopSessions()
        if (try? fm.destinationOfSymbolicLink(atPath: extensionFolder.path)) != nil { try fm.removeItem(at: extensionFolder) }
        UserDefaults.standard.removeObject(forKey: BrowserShortcuts.defaultsKey)
    }
}

/// Shortcuts reported by the Chrome extension from `chrome.commands.getAll()`.
enum BrowserShortcuts {
    enum Command: String, CaseIterable, Identifiable {
        case page = "translate-page"
        case selection = "translate-selection"
        case rewrite = "rewrite-selection"

        var id: Self { self }
        var title: String {
            switch self {
            case .page: l("Translate the page", "翻译网页")
            case .selection: l("Translate the selection", "翻译选中文字")
            case .rewrite: l("Replace the selection", "替换选中文字")
            }
        }
        var standard: String {
            switch self {
            case .page: "⌥A"
            case .selection: "⌥S"
            case .rewrite: "⌥D"
            }
        }
    }

    static let defaultsKey = "chromeShortcuts.v1"

    /// Recorded shortcuts keyed by command, or nil before Chrome has connected.
    static func synced(from defaults: UserDefaults = .standard) -> [Command: String]? {
        guard let raw = defaults.dictionary(forKey: defaultsKey) as? [String: String] else { return nil }
        var result: [Command: String] = [:]
        for command in Command.allCases {
            result[command] = format(raw[command.rawValue] ?? "")
        }
        return result
    }

    /// Saves shortcuts reported by the extension and notifies open settings windows when they change.
    static func record(_ payload: [String: String]?, defaults: UserDefaults = .standard, notify: Bool = true) {
        guard let payload else { return }
        if defaults === UserDefaults.standard,
           defaults.volatileDomain(forName: UserDefaults.argumentDomain)[defaultsKey] != nil {
            return
        }
        var clean: [String: String] = [:]
        for command in Command.allCases {
            guard let value = payload[command.rawValue], value.utf8.count <= 64 else { continue }
            clean[command.rawValue] = value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !clean.isEmpty else { return }
        let existing = defaults.dictionary(forKey: defaultsKey) as? [String: String]
        var merged = existing ?? [:]
        for (key, value) in clean { merged[key] = value }
        guard merged != existing else { return }
        defaults.set(merged, forKey: defaultsKey)
        if defaults === UserDefaults.standard { defaults.synchronize() }
        if notify { BrowserIntegration.announceShortcuts() }
    }

    /// Normalizes textual modifiers such as `Alt+Shift+S` into macOS symbols while keeping native strings like `⌥A` or `⌥+` intact.
    static func format(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.contains("+") else { return trimmed }
        let modifierTokens: [String]
        let keyPart: String
        if trimmed.hasSuffix("++") {
            let prefix = String(trimmed.dropLast(2))
            modifierTokens = prefix.split(separator: "+").map(String.init)
            guard !modifierTokens.isEmpty else { return trimmed }
            keyPart = "+"
        } else {
            let parts = trimmed.split(separator: "+").map(String.init)
            guard parts.count >= 2, let last = parts.last else { return trimmed }
            modifierTokens = Array(parts.dropLast())
            keyPart = last
        }
        var control = false, option = false, shift = false, command = false
        for token in modifierTokens {
            switch token.lowercased() {
            case "ctrl", "control", "macctrl": control = true
            case "alt", "option", "opt": option = true
            case "shift": shift = true
            case "cmd", "command", "meta": command = true
            default: return trimmed
            }
        }
        var out = ""
        if control { out += "⌃" }
        if option { out += "⌥" }
        if shift { out += "⇧" }
        if command { out += "⌘" }
        let special: [String: String] = [
            "space": "␣", "enter": "↩", "return": "↩", "tab": "⇥",
            "backspace": "⌫", "delete": "⌦", "esc": "⎋", "escape": "⎋",
            "left": "←", "right": "→", "up": "↑", "down": "↓",
            "arrowleft": "←", "arrowright": "→", "arrowup": "↑", "arrowdown": "↓",
            "comma": ",", "period": ".", "plus": "+",
        ]
        let key = special[keyPart.lowercased()] ?? (keyPart.count == 1 ? keyPart.uppercased() : keyPart)
        return out + key
    }
}

/// Shared leases allow several tab sessions. Process capture requires exclusive access.
/// File descriptors release the lease when Chrome or the Patter application exits.
final class BrowserCaptureLease {
    private let fd: Int32
    private init(exclusive: Bool, directory: URL, name: String = ".chrome-audio.lock") throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appending(path: name).path
        let file = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if flock(file, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) != 0 {
            let code = errno; Darwin.close(file)
            if code == EWOULDBLOCK {
                throw PatterError(exclusive
                    ? l("Stop Chrome tab captions before capturing the Chrome process.", "请先停止 Chrome 标签页字幕，再捕获 Chrome 进程。")
                    : l("Stop Chrome process capture in Patter before starting tab captions.", "请先在 Patter 停止 Chrome 进程捕获，再启用标签页字幕。"))
            }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        fd = file
    }
    static func acquireNative(in directory: URL = BrowserIntegration.support) throws -> BrowserCaptureLease {
        try BrowserCaptureLease(exclusive: true, directory: directory)
    }
    static func acquireTab(in directory: URL = BrowserIntegration.support) throws -> BrowserCaptureLease {
        try BrowserCaptureLease(exclusive: false, directory: directory)
    }
    /// Captions the user starts for a tab outrank a capture of Chrome that started by itself.
    /// Ask Patter to give way. It keeps a capture the user started, and then this fails as before.
    static func claimTab(in directory: URL = BrowserIntegration.support, request: () -> Void = BrowserIntegration.requestTab) throws -> BrowserCaptureLease {
        if let lease = try? acquireTab(in: directory) { return lease }
        request()
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.05)
            if let lease = try? acquireTab(in: directory) { return lease }
        }
        return try acquireTab(in: directory)
    }
    static func session() throws -> BrowserCaptureLease {
        try BrowserCaptureLease(exclusive: false, directory: BrowserIntegration.support, name: ".chrome-session.lock")
    }
    static var hasOpenSessions: Bool {
        let fd = Darwin.open(BrowserIntegration.support.appending(path: ".chrome-session.lock").path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        return flock(fd, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }
    static func isChrome(_ source: AudioProcessSource) -> Bool {
        let id = AudioSourceCatalog.policyIdentity(source) ?? source.bundleID
        return id == "com.google.Chrome" || id.hasPrefix("com.google.Chrome.")
    }
    deinit { Darwin.close(fd) }
}
