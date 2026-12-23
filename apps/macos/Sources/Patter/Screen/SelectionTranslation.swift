import AppKit
import ApplicationServices
import Carbon

enum SelectionIssue: LocalizedError {
    case permission, blocked, protected, empty, changed, unsupported, tooLong, readOnly
    var errorDescription: String? {
        switch self {
        case .permission: return l("Allow Patter in Accessibility to translate selected text. Region and image translation are also available.",
                                   "请在「辅助功能」中允许 Patter 读取选中文字。你也可以使用框选翻译或打开图片。")
        case .blocked: return l("This application is excluded from translation.", "此应用已被排除，无法翻译其选区。")
        case .protected: return l("This field protects its contents.", "此输入区域保护其内容。")
        case .empty: return l("Select text in the source app, then try again.", "请在来源应用中选中文字，然后重试。")
        case .changed: return l("The active app or selection changed. Select the text again.", "前台应用或选区已变化，请重新选择。")
        case .unsupported: return l("This app does not expose a readable selection. Try region translation.", "此应用没有提供可读取的选区，可以使用框选翻译。")
        case .readOnly: return l("This text can't be edited. Its translation was not inserted.", "此处文字无法编辑，未插入译文。")
        case .tooLong: return l("Select a shorter passage to translate.", "选中文字过长，请分段翻译。")
        }
    }
}

/// Only the supplied selected-text reader may access content, after walking
/// role/protection metadata. There is no accessor for a field's full value.
enum SelectionPolicy {
    struct Traits {
        let role: String
        let subrole: String?
        let protected: Bool
    }
    static func checkSource(bundle: String, pid: pid_t, excluded: Set<String>) throws {
        guard !bundle.isEmpty, pid > 0 else { throw SelectionIssue.unsupported }
        if ScreenReader.excludes(bundle: bundle, pid: pid, rules: excluded) { throw SelectionIssue.blocked }
    }
    static func read<Element>(focused: Element, traits: (Element) throws -> Traits, parent: (Element) throws -> Element?,
                              selectionLength: () throws -> Int?, verifyFocus: () throws -> Void,
                              selected: () throws -> String?) throws -> String {
        var element = focused
        var foundBoundary = false
        for _ in 0..<24 {
            let metadata = try traits(element)
            let types = [metadata.role, metadata.subrole ?? ""].joined().lowercased()
            if metadata.protected || types.contains("password") || types.contains("securetextfield") { throw SelectionIssue.protected }
            if metadata.role == kAXWindowRole || metadata.role == kAXApplicationRole { foundBoundary = true; break }
            guard let next = try parent(element) else { throw SelectionIssue.unsupported }
            element = next
        }
        guard foundBoundary else { throw SelectionIssue.unsupported }
        if let length = try selectionLength() {
            guard length > 0 else { throw SelectionIssue.empty }
            guard length <= 32_768 else { throw SelectionIssue.tooLong }
        }
        try verifyFocus()
        guard let value = try selected(), !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SelectionIssue.empty }
        guard value.utf8.count <= 65_536 else { throw SelectionIssue.tooLong }
        try verifyFocus()
        return value
    }
}

@MainActor
final class SelectionSource: ObservableObject {
    @Published private(set) var name: String?
    private var lastExternal: NSRunningApplication?
    private var activation: NSObjectProtocol?
    init() {
        remember(NSWorkspace.shared.frontmostApplication)
        activation = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.remember(app) }
        }
    }
    deinit { if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) } }
    private func remember(_ app: NSRunningApplication?) {
        guard let app, app.processIdentifier != getpid() else { return }
        lastExternal = app.activationPolicy == .regular ? app : nil
        name = lastExternal?.localizedName
    }
    private var candidate: NSRunningApplication? {
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() {
            return front.activationPolicy == .regular ? front : nil
        }
        return lastExternal
    }
    func read(excluded: Set<String>) async throws -> (text: String, source: String, pid: pid_t) {
        let (selection, source, pid) = try await select(excluded: excluded)
        return (selection.text, source, pid)
    }
    /// The frontmost regular app, if the user allows Patter to read from it.
    func permittedApplication(excluded: Set<String>) throws -> (bundle: String, pid: pid_t, name: String) {
        guard let app = candidate, let source = app.bundleIdentifier, !app.isTerminated else { throw SelectionIssue.empty }
        try SelectionPolicy.checkSource(bundle: source, pid: app.processIdentifier, excluded: excluded)
        return (source, app.processIdentifier, app.localizedName ?? source)
    }
    func select(excluded: Set<String>) async throws -> (selection: SelectedText, source: String, pid: pid_t) {
        guard let app = candidate, let source = app.bundleIdentifier, !app.isTerminated else { throw SelectionIssue.empty }
        let pid = app.processIdentifier
        try SelectionPolicy.checkSource(bundle: source, pid: pid, excluded: excluded)
        guard AXIsProcessTrusted() else { throw SelectionIssue.permission }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() {
            NSApp.yieldActivation(to: app)
            guard app.activate() else { throw SelectionIssue.changed }
            for _ in 0..<20 where NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() {
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, !app.isTerminated else { throw SelectionIssue.changed }
        let reading = Task.detached(priority: .userInitiated) { try SelectedTextReader.selection(pid: pid) }
        let selection = try await withTaskCancellationHandler { try await reading.value } onCancel: { reading.cancel() }
        try Task.checkCancellation()
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, !app.isTerminated else { throw SelectionIssue.changed }
        return (selection, source, pid)
    }
    /// Shows the system's own explanation the first time, with a button to its settings.
    static func requestAccess() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }
    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") { NSWorkspace.shared.open(url) }
    }
}

/// Text the user selected and the control that holds it.
struct SelectedText: @unchecked Sendable {
    let text: String
    let element: AXUIElement
    /// The control accepts a replacement for its selection through Accessibility.
    let settable: Bool
    /// Web pages only notice edits that arrive as input events.
    let web: Bool
    /// Screen position in AppKit coordinates.
    let bounds: CGRect?
}

enum SelectedTextReader {
    static func read(pid: pid_t) throws -> String { try selection(pid: pid).text }

    static func selection(pid: pid_t) throws -> SelectedText {
        guard AXIsProcessTrusted() else { throw SelectionIssue.permission }
        guard !IsSecureEventInputEnabled() else { throw SelectionIssue.protected }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        func attribute(_ element: AXUIElement, _ name: String) throws -> CFTypeRef? {
            try Task.checkCancellation()
            var value: CFTypeRef?
            switch AXUIElementCopyAttributeValue(element, name as CFString, &value) {
            case .success: return value
            case .noValue, .attributeUnsupported: return nil
            case .apiDisabled: throw SelectionIssue.permission
            case .invalidUIElement: throw SelectionIssue.changed
            default: throw SelectionIssue.unsupported
            }
        }
        func element(_ value: CFTypeRef?) throws -> AXUIElement {
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { throw SelectionIssue.unsupported }
            let object = value as! AXUIElement
            var owner: pid_t = 0
            guard AXUIElementGetPid(object, &owner) == .success, owner == pid else { throw SelectionIssue.changed }
            return object
        }
        let focused = try element(attribute(app, kAXFocusedUIElementAttribute))
        var web = false
        let text = try SelectionPolicy.read(focused: focused, traits: { item in
            guard let role = try attribute(item, kAXRoleAttribute) as? String else { throw SelectionIssue.unsupported }
            let subrole = try attribute(item, kAXSubroleAttribute) as? String
            if role == "AXWebArea" { web = true }
            let protected = try attribute(item, "AXProtectedContent") as? Bool ?? false
            return .init(role: role, subrole: subrole, protected: protected)
        }, parent: { try element(attribute($0, kAXParentAttribute)) }, selectionLength: {
            guard let value = try attribute(focused, kAXSelectedTextRangeAttribute) else { return nil }
            guard CFGetTypeID(value) == AXValueGetTypeID() else { throw SelectionIssue.unsupported }
            var range = CFRange()
            guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0 else { throw SelectionIssue.empty }
            return range.length
        }, verifyFocus: {
            guard !IsSecureEventInputEnabled() else { throw SelectionIssue.protected }
            guard try attribute(app, kAXFrontmostAttribute) as? Bool == true,
                  CFEqual(try element(attribute(app, kAXFocusedUIElementAttribute)), focused) else { throw SelectionIssue.changed }
        }, selected: { try attribute(focused, kAXSelectedTextAttribute) as? String })
        var settable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(focused, kAXSelectedTextAttribute as CFString, &settable)
        return SelectedText(text: text, element: focused, settable: settable.boolValue, web: web, bounds: bounds(of: focused))
    }

    private static func bounds(of element: AXUIElement) -> CGRect? {
        var range: CFTypeRef?, value: CFTypeRef?, rect = CGRect.zero
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range) == .success, let range,
              AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString, range, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetValue(value as! AXValue, .cgRect, &rect),
              rect.width > 0, rect.height > 0 else { return nil }
        // Accessibility measures down from the top of the primary display.
        rect.origin.y = CGDisplayBounds(CGMainDisplayID()).height - rect.maxY
        return rect
    }

    static func selectedText(_ element: AXUIElement) -> String? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &value) == .success ? value as? String : nil
    }
}
