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
        var enabled: Bool = true
        var editable: Bool? = nil
        var selectedTextSettable: Bool = false
        var valueSettable: Bool = false
    }
    struct FocusAssessment: Equatable {
        let editable: Bool
        let web: Bool
    }
    private static let nonTextRoles: Set<String> = [
        kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole,
        kAXSliderRole, kAXIncrementorRole, kAXColorWellRole,
        kAXMenuRole, kAXMenuItemRole, kAXMenuBarRole, kAXMenuBarItemRole,
    ]
    private static let textRoles: Set<String> = [
        kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField",
    ]
    static func checkSource(bundle: String, pid: pid_t, excluded: Set<String>) throws {
        guard !bundle.isEmpty, pid > 0 else { throw SelectionIssue.unsupported }
        if ScreenReader.excludes(bundle: bundle, pid: pid, rules: excluded) { throw SelectionIssue.blocked }
    }
    static func assessFocus<Element>(focused: Element, traits: (Element) throws -> Traits,
                                     parent: (Element) throws -> Element?) throws -> FocusAssessment {
        var element = focused
        var foundBoundary = false
        var web = false
        var focusTraits: Traits?
        var nearestEditable: Bool?
        for depth in 0..<24 {
            let metadata = try traits(element)
            if depth == 0 { focusTraits = metadata }
            let types = [metadata.role, metadata.subrole ?? ""].joined().lowercased()
            if metadata.protected || types.contains("password") || types.contains("securetextfield") { throw SelectionIssue.protected }
            if metadata.role == kAXWindowRole || metadata.role == kAXApplicationRole { foundBoundary = true; break }
            if !web, nearestEditable == nil, let explicit = metadata.editable { nearestEditable = explicit }
            if metadata.role == "AXWebArea" { web = true }
            guard let next = try parent(element) else { throw SelectionIssue.unsupported }
            element = next
        }
        guard foundBoundary, let focus = focusTraits else { throw SelectionIssue.unsupported }
        guard focus.enabled, !nonTextRoles.contains(focus.role) else {
            return FocusAssessment(editable: false, web: web)
        }
        if focus.selectedTextSettable { return FocusAssessment(editable: true, web: web) }
        if let ownEditable = focus.editable { return FocusAssessment(editable: ownEditable, web: web) }
        let isTextControl = textRoles.contains(focus.role) || focus.subrole == kAXSearchFieldSubrole
        if isTextControl { return FocusAssessment(editable: focus.valueSettable, web: web) }
        return FocusAssessment(editable: nearestEditable ?? false, web: web)
    }
    static func read<Element>(focused: Element, traits: (Element) throws -> Traits, parent: (Element) throws -> Element?,
                              selectionLength: () throws -> Int?, verifyFocus: () throws -> Void,
                              selected: () throws -> String?) throws -> String {
        try readWithAssessment(focused: focused, traits: traits, parent: parent,
                               selectionLength: selectionLength, verifyFocus: verifyFocus, selected: selected).text
    }
    static func readWithAssessment<Element>(focused: Element, traits: (Element) throws -> Traits, parent: (Element) throws -> Element?,
                                            selectionLength: () throws -> Int?, verifyFocus: () throws -> Void,
                                            selected: () throws -> String?) throws -> (text: String, assessment: FocusAssessment) {
        let assessment = try assessFocus(focused: focused, traits: traits, parent: parent)
        if let length = try selectionLength() {
            guard length > 0 else { throw SelectionIssue.empty }
            guard length <= 32_768 else { throw SelectionIssue.tooLong }
        }
        try verifyFocus()
        guard let value = try selected(), !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SelectionIssue.empty }
        guard value.utf8.count <= 65_536 else { throw SelectionIssue.tooLong }
        try verifyFocus()
        return (value, assessment)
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
    /// Yields activation back to the target app when Patter itself became frontmost (e.g. from the menu bar popover).
    func yieldToCandidateIfFrontmost() async {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid(),
              let app = candidate, !app.isTerminated else { return }
        NSApp.yieldActivation(to: app)
        guard app.activate() else { return }
        for _ in 0..<20 where NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }
    /// Inspects the focused control of the active (or last active) regular app without requiring a selection.
    func inspectFocus(excluded: Set<String>, yieldIfSelfFrontmost: Bool = false) async throws -> (input: FocusedInput?, bundle: String, pid: pid_t, name: String) {
        let app = try permittedApplication(excluded: excluded)
        if yieldIfSelfFrontmost { await yieldToCandidateIfFrontmost() }
        guard AXIsProcessTrusted() else { return (nil, app.bundle, app.pid, app.name) }
        guard !IsSecureEventInputEnabled() else { throw SelectionIssue.protected }
        let pid = app.pid
        let reading = Task.detached(priority: .userInitiated) { try SelectedTextReader.focusedInput(pid: pid) }
        do {
            let input = try await withTaskCancellationHandler { try await reading.value } onCancel: { reading.cancel() }
            try Task.checkCancellation()
            return (input, app.bundle, app.pid, app.name)
        } catch SelectionIssue.protected {
            throw SelectionIssue.protected
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return (nil, app.bundle, app.pid, app.name)
        }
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
    /// The control is in an editable state and can accept text input.
    let editable: Bool
    /// The control accepts a replacement for its selection through Accessibility.
    let settable: Bool
    /// Web pages only notice edits that arrive as input events.
    let web: Bool
    /// Screen position in AppKit coordinates.
    let bounds: CGRect?
}

/// The focused control in another app, whether or not text is currently selected.
struct FocusedInput: @unchecked Sendable {
    let element: AXUIElement
    let editable: Bool
    let settable: Bool
    let web: Bool
    let selectedText: String?
    let selectedRange: CFRange?
    let bounds: CGRect?
}

enum SelectedTextReader {
    private static let menuRoles: Set<String> = [kAXMenuRole, kAXMenuItemRole, kAXMenuBarRole, kAXMenuBarItemRole]

    static func read(pid: pid_t) throws -> String { try selection(pid: pid).text }

    private static func attribute(_ element: AXUIElement, _ name: String) throws -> CFTypeRef? {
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

    private static func axElement(_ value: CFTypeRef?, pid: pid_t) throws -> AXUIElement {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { throw SelectionIssue.unsupported }
        let object = value as! AXUIElement
        var owner: pid_t = 0
        guard AXUIElementGetPid(object, &owner) == .success, owner == pid else { throw SelectionIssue.changed }
        return object
    }

    private static func isSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    private static func traits(of item: AXUIElement, isFocused: Bool) throws -> SelectionPolicy.Traits {
        guard let role = try attribute(item, kAXRoleAttribute) as? String else { throw SelectionIssue.unsupported }
        let subrole = try attribute(item, kAXSubroleAttribute) as? String
        let protected = try attribute(item, "AXProtectedContent") as? Bool ?? false
        let enabled = (try attribute(item, kAXEnabledAttribute) as? Bool) ?? true
        let editable = try attribute(item, "AXEditable") as? Bool
        return .init(
            role: role, subrole: subrole, protected: protected, enabled: enabled, editable: editable,
            selectedTextSettable: isFocused ? isSettable(item, kAXSelectedTextAttribute) : false,
            valueSettable: isFocused ? isSettable(item, kAXValueAttribute) : false
        )
    }

    /// Resolves the focused control, waiting briefly if a Services/context menu is closing or if
    /// a Chromium/Electron app needs `AXManualAccessibility` enabled to expose its focused field.
    private static func resolveFocused(app: AXUIElement, pid: pid_t) throws -> AXUIElement {
        func currentFocus() throws -> (element: AXUIElement?, role: String?) {
            try Task.checkCancellation()
            let raw: CFTypeRef?
            do { raw = try attribute(app, kAXFocusedUIElementAttribute) }
            catch SelectionIssue.permission { throw SelectionIssue.permission }
            catch is CancellationError { throw CancellationError() }
            catch { return (nil, nil) }
            guard let el = try? axElement(raw, pid: pid) else { return (nil, nil) }
            let role = (try? attribute(el, kAXRoleAttribute)) as? String
            return (el, role)
        }
        var current = try currentFocus()
        for _ in 0..<5 {
            guard let role = current.role, menuRoles.contains(role) else { break }
            try Task.checkCancellation()
            Thread.sleep(forTimeInterval: 0.03)
            current = try currentFocus()
        }
        if current.element == nil || current.role == kAXApplicationRole || current.role == kAXWindowRole {
            if (try? attribute(app, "AXManualAccessibility")) as? Bool == false {
                _ = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                for _ in 0..<6 {
                    try Task.checkCancellation()
                    Thread.sleep(forTimeInterval: 0.025)
                    current = try currentFocus()
                    if let role = current.role, role != kAXApplicationRole, role != kAXWindowRole { break }
                }
            }
        }
        guard let focused = current.element else { throw SelectionIssue.unsupported }
        return focused
    }

    static func focusedInput(pid: pid_t) throws -> FocusedInput {
        guard AXIsProcessTrusted() else { throw SelectionIssue.permission }
        guard !IsSecureEventInputEnabled() else { throw SelectionIssue.protected }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let focused = try resolveFocused(app: app, pid: pid)
        let assessment = try SelectionPolicy.assessFocus(
            focused: focused,
            traits: { try traits(of: $0, isFocused: CFEqual($0, focused)) },
            parent: { try axElement(attribute($0, kAXParentAttribute), pid: pid) }
        )
        guard !IsSecureEventInputEnabled() else { throw SelectionIssue.protected }
        guard CFEqual(try axElement(attribute(app, kAXFocusedUIElementAttribute), pid: pid), focused) else {
            throw SelectionIssue.changed
        }
        let range = selectedRange(focused)
        var text: String?
        if let raw = (try? attribute(focused, kAXSelectedTextAttribute)) as? String, raw.utf8.count <= 65_536 {
            text = raw
        }
        guard !IsSecureEventInputEnabled() else { throw SelectionIssue.protected }
        let settable = isSettable(focused, kAXSelectedTextAttribute)
        return FocusedInput(
            element: focused, editable: assessment.editable, settable: settable,
            web: assessment.web, selectedText: text, selectedRange: range, bounds: bounds(of: focused)
        )
    }

    static func selection(pid: pid_t) throws -> SelectedText {
        guard AXIsProcessTrusted() else { throw SelectionIssue.permission }
        guard !IsSecureEventInputEnabled() else { throw SelectionIssue.protected }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let focused = try resolveFocused(app: app, pid: pid)
        let (text, assessment) = try SelectionPolicy.readWithAssessment(
            focused: focused,
            traits: { try traits(of: $0, isFocused: CFEqual($0, focused)) },
            parent: { try axElement(attribute($0, kAXParentAttribute), pid: pid) },
            selectionLength: {
                guard let value = try attribute(focused, kAXSelectedTextRangeAttribute) else { return nil }
                guard CFGetTypeID(value) == AXValueGetTypeID() else { throw SelectionIssue.unsupported }
                var range = CFRange()
                guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0 else { throw SelectionIssue.empty }
                return range.length
            },
            verifyFocus: {
                guard !IsSecureEventInputEnabled() else { throw SelectionIssue.protected }
                guard try attribute(app, kAXFrontmostAttribute) as? Bool == true,
                      CFEqual(try axElement(attribute(app, kAXFocusedUIElementAttribute), pid: pid), focused) else { throw SelectionIssue.changed }
            },
            selected: { try attribute(focused, kAXSelectedTextAttribute) as? String }
        )
        let settable = isSettable(focused, kAXSelectedTextAttribute)
        return SelectedText(text: text, element: focused, editable: assessment.editable,
                            settable: settable, web: assessment.web, bounds: bounds(of: focused))
    }

    private static func bounds(of element: AXUIElement) -> CGRect? {
        var range: CFTypeRef?, value: CFTypeRef?, rect = CGRect.zero
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range) == .success, let range,
              AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString, range, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetValue(value as! AXValue, .cgRect, &rect),
              rect.width >= 0, rect.height > 0 else { return nil }
        // Accessibility measures down from the top of the primary display.
        rect.origin.y = CGDisplayBounds(CGMainDisplayID()).height - rect.maxY
        return rect
    }

    static func selectedText(_ element: AXUIElement) -> String? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &value) == .success ? value as? String : nil
    }

    static func selectedRange(_ element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?, range = CFRange()
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0 else { return nil }
        return range
    }

    static func characterCount(_ element: AXUIElement) -> Int? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &value) == .success else { return nil }
        return (value as? NSNumber)?.intValue
    }
}
