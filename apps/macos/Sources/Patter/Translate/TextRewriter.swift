import AppKit
import ApplicationServices
import Carbon
import PatterLanguageKit
import SwiftUI

/// A selection that can be replaced later, once its translation is ready.
struct ReplaceableSelection {
    let text: String
    let pid: pid_t
    let bundle: String
    /// Nil when the app exposes no selection and the text came from its Copy command.
    let selected: SelectedText?
    let destination: InputDestination?
    /// Only use Copy/Paste alone when AX has no control to check. A read-only or
    /// mismatched control must not fall through to a blind paste.
    var pasteOnly = false
    var canRewrite: Bool { destination != nil || pasteOnly }
    var appName: String { NSRunningApplication(processIdentifier: pid)?.localizedName ?? bundle }
}

/// A verified editable control in another app that can receive a translated result in one click.
struct InputDestination {
    enum Mode: Equatable {
        /// Replace the selected `source` text; when `axSelection` is non-nil, verify AX still reports that selection.
        case replaceSelection(source: String, axSelection: String?)
        /// Insert at a cursor without overwriting a selection.
        case insertAtCursor
    }
    let pid: pid_t
    let bundle: String
    let appName: String
    var mode: Mode
    let element: AXUIElement?
    var range: CFRange?

    /// A typed translation also replaces the original selection, if there was one.
    /// For a service or Copy, never attach to a different selection in the same app.
    static func focused(_ focus: SelectionSource.Focus?, matching source: String? = nil) -> InputDestination? {
        guard let focus, let input = focus.input, input.editable else { return nil }
        let selected = input.selectedText.flatMap { $0.isEmpty ? nil : $0 }
        let mode: Mode
        if let source {
            guard selected == nil || selected == source, input.selectedRange?.length != 0 else { return nil }
            mode = .replaceSelection(source: source, axSelection: selected)
        } else if let selected {
            guard input.selectedRange?.length != 0 else { return nil }
            mode = .replaceSelection(source: selected, axSelection: selected)
        } else {
            // An app that reports neither a selection nor a caret is not an insertion target.
            guard input.hasCaret else { return nil }
            mode = .insertAtCursor
        }
        return InputDestination(pid: focus.pid, bundle: focus.bundle, appName: focus.name,
                                mode: mode, element: input.element, range: input.selectedRange)
    }

    func validate(_ input: FocusedInput) throws {
        guard input.editable else { throw SelectionIssue.readOnly }
        if let element, !CFEqual(input.element, element) { throw SelectionIssue.changed }
        switch mode {
        case let .replaceSelection(source, expected):
            if let range {
                guard let live = input.selectedRange, live.location == range.location,
                      live.length == range.length else { throw SelectionIssue.changed }
            }
            if expected != nil || input.selectedText?.isEmpty == false {
                guard input.selectedText == (expected ?? source) else { throw SelectionIssue.changed }
            }
            guard input.selectedRange?.length != 0 else { throw SelectionIssue.changed }
        case .insertAtCursor:
            // Never turn an insertion into an overwrite when the user selects something later.
            guard input.hasCaret else { throw SelectionIssue.changed }
        }
    }

    var replacesSelection: Bool {
        if case .replaceSelection = mode { return true }
        return false
    }
}

@MainActor
enum SelectionAccess {
    /// Accessibility first. Apps without it answer their own Copy command.
    static func grab(_ source: SelectionSource, excluded: Set<String>) async throws -> ReplaceableSelection {
        let app = try source.permittedApplication(excluded: excluded)
        do {
            let (selection, bundle, pid) = try await source.select(excluded: excluded)
            let destination = selection.editable ? InputDestination(
                pid: pid, bundle: bundle, appName: app.name,
                mode: .replaceSelection(source: selection.text, axSelection: selection.text),
                element: selection.element, range: selection.range
            ) : nil
            return ReplaceableSelection(text: selection.text, pid: pid, bundle: bundle, selected: selection, destination: destination)
        } catch SelectionIssue.unsupported {
            try Task.checkCancellation()
            // Editors that copy the entire line when nothing is selected usually append a newline.
            let copied = try await PasteboardExchange.copySelection(from: app.pid)
            let focus = try await source.inspectFocus(excluded: excluded)
            guard focus.pid == app.pid, NSWorkspace.shared.frontmostApplication?.processIdentifier == app.pid else {
                throw SelectionIssue.changed
            }
            let hasRange = (focus.input?.selectedRange?.length ?? 0) > 0
            guard let text = copied, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  hasRange || !text.hasSuffix("\n") || text.dropLast().contains("\n") else {
                throw hasRange ? SelectionIssue.unsupported : .empty
            }
            guard text.utf8.count <= 65_536 else { throw SelectionIssue.tooLong }
            return ReplaceableSelection(text: text, pid: app.pid, bundle: app.bundle, selected: nil,
                                        destination: .focused(focus, matching: text), pasteOnly: focus.input == nil)
        }
    }

    /// Both the immediate shortcut and the preview use the same selection checks.
    static func replace(_ selection: ReplaceableSelection, with translation: String, excluded: Set<String>) async throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == selection.pid else { throw SelectionIssue.changed }
        if let destination = selection.destination {
            try await apply(destination, translation: translation, excluded: excluded)
        } else {
            guard selection.pasteOnly else { throw SelectionIssue.readOnly }
            try SelectionPolicy.checkSource(bundle: selection.bundle, pid: selection.pid, excluded: excluded)
            guard try await PasteboardExchange.copySelection(from: selection.pid) == selection.text else { throw SelectionIssue.changed }
            try await PasteboardExchange.paste(translation, into: selection.pid)
        }
    }

    /// Inserts or replaces text inside a verified editable control from the floating translation popup.
    static func apply(_ destination: InputDestination, translation: String, excluded: Set<String> = []) async throws {
        try SelectionPolicy.checkSource(bundle: destination.bundle, pid: destination.pid, excluded: excluded)
        guard AXIsProcessTrusted() else { throw SelectionIssue.permission }
        guard !IsSecureEventInputEnabled() else { throw SelectionIssue.protected }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid(),
           let app = NSRunningApplication(processIdentifier: destination.pid), !app.isTerminated {
            NSApp.yieldActivation(to: app)
            _ = app.activate()
            for _ in 0..<20 where NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() {
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
        guard let active = NSWorkspace.shared.frontmostApplication, active.processIdentifier == destination.pid,
              active.bundleIdentifier == destination.bundle else { throw SelectionIssue.changed }
        let live = try await Task.detached(priority: .userInitiated) {
            try SelectedTextReader.focusedInput(pid: destination.pid)
        }.value
        try destination.validate(live)
        try Task.checkCancellation()

        let textToInsert: String
        switch destination.mode {
        case let .replaceSelection(source, axSelection):
            if axSelection == nil, live.selectedText?.isEmpty != false {
                guard try await PasteboardExchange.copySelection(from: destination.pid) == source else { throw SelectionIssue.changed }
            }
            textToInsert = keepingOuterWhitespace(of: source, translation)
            if textToInsert == source { return }
        case .insertAtCursor:
            textToInsert = translation
        }

        let beforeRange = live.selectedRange
        let beforeCount = beforeRange == nil ? await Task.detached { SelectedTextReader.characterCount(live.element) }.value : nil
        let beforeSelected = live.selectedText

        func verifyDirectWrite(within milliseconds: Int) async -> Bool {
            for _ in 0..<(milliseconds / 25) {
                let changed = await Task.detached { () -> Bool in
                    if let beforeSelected, !beforeSelected.isEmpty {
                        return SelectedTextReader.selectedText(live.element, range: SelectedTextReader.selectedRange(live.element)) != beforeSelected
                    }
                    if let beforeRange, let nowRange = SelectedTextReader.selectedRange(live.element),
                       nowRange.location != beforeRange.location || nowRange.length != beforeRange.length {
                        return true
                    }
                    if let beforeCount, let nowCount = SelectedTextReader.characterCount(live.element), nowCount != beforeCount {
                        return true
                    }
                    return false
                }.value
                if changed { return true }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return false
        }

        try Task.checkCancellation()
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == destination.pid,
              !IsSecureEventInputEnabled() else { throw SelectionIssue.changed }
        if live.settable, !live.web {
            let accepted = await Task.detached {
                AXUIElementSetAttributeValue(live.element, kAXSelectedTextAttribute as CFString, textToInsert as CFString) == .success
            }.value
            if accepted {
                // An accepted write can take time to surface. A second paste could duplicate it.
                guard await verifyDirectWrite(within: 300) else { throw SelectionIssue.readOnly }
                return
            }
        }

        // A field may change while AX is rejecting a write, or while Copy is being verified.
        let current = try await Task.detached(priority: .userInitiated) {
            try SelectedTextReader.focusedInput(pid: destination.pid)
        }.value
        try destination.validate(current)
        try await PasteboardExchange.paste(textToInsert, into: destination.pid)
        if destination.replacesSelection, beforeSelected != nil || beforeRange != nil {
            guard await verifyDirectWrite(within: 500) else { throw SelectionIssue.readOnly }
        }
    }

    static func keepingOuterWhitespace(of source: String, _ translation: String) -> String {
        let leading = source.prefix(while: \.isWhitespace), trailing = source.reversed().prefix(while: \.isWhitespace).reversed()
        return leading + translation.trimmingCharacters(in: .whitespacesAndNewlines) + String(trailing)
    }
}

/// One key: translate the selected text in any app and put the result in its place.
@MainActor
final class TextRewriter {
    private var task: Task<Void, Never>?
    private let notice = RewriteNotice()

    func rewrite(_ source: SelectionSource, excluded: Set<String>) {
        // Pressing the key again while it works cancels.
        if let task { task.cancel(); self.task = nil; notice.dismiss(); return }
        TextTranslationService.prewarm(target: TranslationDirection.primary())
        task = Task {
            do {
                let selection = try await SelectionAccess.grab(source, excluded: excluded)
                guard selection.canRewrite else { throw SelectionIssue.readOnly }
                let primary = TranslationDirection.primary()
                let direction = TranslationDirection.resolve(selection.text, primary: primary, second: TranslationDirection.second(for: primary))
                let bounds = selection.selected?.bounds
                notice.show(l("Translating to ", "正在译为") + PatterLanguages.title(for: direction.target) + "…", working: true, near: bounds)
                let translation = try await TextTranslationService.shared.translate(selection.text, to: direction.target, source: selection.bundle)
                try Task.checkCancellation()
                guard !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw PatterError(l("Missing translation.", "缺少译文。"))
                }
                let result = SelectionAccess.keepingOuterWhitespace(of: selection.text, translation)
                if result != selection.text { try await SelectionAccess.replace(selection, with: result, excluded: excluded) }
                notice.show(l("Replaced · ⌘Z to undo", "已替换 · ⌘Z 可撤销"), symbol: "checkmark.circle.fill", near: bounds, seconds: 1.4)
            } catch is CancellationError {
                notice.dismiss()
            } catch {
                guard !Task.isCancelled else { return }
                if case SelectionIssue.permission = error { SystemPrivacy.accessibility.requestIfNeeded() }
                notice.show(error.localizedDescription, symbol: "exclamationmark.triangle.fill", near: nil, seconds: 4)
            }
            if !Task.isCancelled { task = nil }
        }
    }
    func stop() { task?.cancel(); task = nil; notice.dismiss() }
}

/// A small status line beside the text. It never takes focus or clicks.
@MainActor
private final class RewriteNotice {
    private var panel: NSPanel?
    private var generation = 0

    func show(_ message: String, symbol: String? = nil, working: Bool = false, near bounds: CGRect?, seconds: Double? = nil) {
        generation += 1
        let token = generation
        let content = NSHostingView(rootView: HStack(spacing: 7) {
            if working { ProgressView().controlSize(.small) }
            if let symbol { Image(systemName: symbol).foregroundStyle(symbol.hasPrefix("check") ? .green : .orange) }
            Text(message).font(.callout).lineLimit(3)
        }
        .padding(.horizontal, 12).padding(.vertical, 8).frame(maxWidth: 360)
        .fixedSize(horizontal: false, vertical: true)
        .glassSurface(in: RoundedRectangle(cornerRadius: 12, style: .continuous)).padding(6))
        let size = content.fittingSize
        let anchor = bounds.map { NSPoint(x: $0.minX, y: $0.minY) } ?? NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main
        let area = screen?.visibleFrame ?? .zero
        let origin = NSPoint(x: min(max(area.minX + 4, anchor.x), area.maxX - size.width - 4),
                             y: min(max(area.minY + 4, anchor.y - size.height - 4), area.maxY - size.height - 4))
        let panel = self.panel ?? {
            let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = .statusBar
            panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
            panel.ignoresMouseEvents = true; panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            self.panel = panel
            return panel
        }()
        panel.contentView = content
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        guard let seconds else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if self?.generation == token { self?.dismiss() }
        }
    }
    func dismiss() { generation += 1; panel?.orderOut(nil) }
}
