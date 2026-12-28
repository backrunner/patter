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
}

/// A verified editable control in another app that can receive a translated result in one click.
struct InputDestination {
    enum Mode: Equatable {
        /// Replace the selected `source` text; when `axSelection` is non-nil, verify AX still reports that selection.
        case replaceSelection(source: String, axSelection: String?)
        /// Insert at the active cursor or current selection of the editable control.
        case insertAtCursor
    }
    let pid: pid_t
    let bundle: String
    let appName: String
    var mode: Mode
    let element: AXUIElement?

    var replacesSelection: Bool {
        if case .replaceSelection = mode { return true }
        return false
    }
}

@MainActor
enum SelectionAccess {
    /// Accessibility first. Apps without it answer their own Copy command.
    static func grab(_ source: SelectionSource, excluded: Set<String>) async throws -> ReplaceableSelection {
        do {
            let (selection, bundle, pid) = try await source.select(excluded: excluded)
            return ReplaceableSelection(text: selection.text, pid: pid, bundle: bundle, selected: selection)
        } catch SelectionIssue.unsupported {
            let app = try source.permittedApplication(excluded: excluded)
            // Editors that copy the whole line when nothing is selected end a single line with a line break.
            guard let text = try await PasteboardExchange.copySelection(from: app.pid),
                  !text.hasSuffix("\n") || text.dropLast().contains("\n"),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SelectionIssue.empty }
            guard text.utf8.count <= 65_536 else { throw SelectionIssue.tooLong }
            return ReplaceableSelection(text: text, pid: app.pid, bundle: app.bundle, selected: nil)
        }
    }

    /// Replaces the selection only while it is still the text that was translated.
    static func replace(_ selection: ReplaceableSelection, with translation: String) async throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == selection.pid else { throw SelectionIssue.changed }
        guard let selected = selection.selected else {
            guard try await PasteboardExchange.copySelection(from: selection.pid) == selection.text else { throw SelectionIssue.changed }
            try await PasteboardExchange.paste(translation, into: selection.pid)
            return
        }
        guard selected.editable else { throw SelectionIssue.readOnly }
        func current() async -> String? { await Task.detached { SelectedTextReader.selectedText(selected.element) }.value }
        guard await current() == selection.text else { throw SelectionIssue.changed }
        func replaced(within milliseconds: Int) async -> Bool {
            for _ in 0..<(milliseconds / 25) {
                if await current() != selection.text { return true }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return false
        }
        if selected.settable, !selected.web {
            let accepted = await Task.detached {
                AXUIElementSetAttributeValue(selected.element, kAXSelectedTextAttribute as CFString, translation as CFString) == .success
            }.value
            if accepted, await replaced(within: 300) { return }
        }
        try await PasteboardExchange.paste(translation, into: selection.pid)
        guard await replaced(within: 500) else { throw SelectionIssue.readOnly }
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
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == destination.pid else { throw SelectionIssue.changed }
        let live = try await Task.detached(priority: .userInitiated) {
            try SelectedTextReader.focusedInput(pid: destination.pid)
        }.value
        guard live.editable else { throw SelectionIssue.readOnly }

        let textToInsert: String
        switch destination.mode {
        case let .replaceSelection(source, axSelection):
            if let expected = destination.element, !CFEqual(live.element, expected) { throw SelectionIssue.changed }
            if let axSelection {
                guard live.selectedText == axSelection else { throw SelectionIssue.changed }
            }
            textToInsert = keepingOuterWhitespace(of: source, translation)
            if textToInsert == source { return }
        case .insertAtCursor:
            textToInsert = translation
        }

        let beforeRange = live.selectedRange
        let beforeCount = await Task.detached { SelectedTextReader.characterCount(live.element) }.value
        let beforeSelected = live.selectedText

        func verifyDirectWrite(within milliseconds: Int) async -> Bool {
            for _ in 0..<(milliseconds / 25) {
                let changed = await Task.detached { () -> Bool in
                    if let beforeSelected, !beforeSelected.isEmpty {
                        return SelectedTextReader.selectedText(live.element) != beforeSelected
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

        if live.settable, !live.web {
            let accepted = await Task.detached {
                AXUIElementSetAttributeValue(live.element, kAXSelectedTextAttribute as CFString, textToInsert as CFString) == .success
            }.value
            if accepted, await verifyDirectWrite(within: 300) { return }
        }

        try await PasteboardExchange.paste(textToInsert, into: destination.pid)
        if case let .replaceSelection(_, .some(axSelection)) = destination.mode, beforeSelected == axSelection {
            for _ in 0..<20 {
                let currentSelected = await Task.detached { SelectedTextReader.selectedText(live.element) }.value
                if currentSelected != axSelection { return }
                try? await Task.sleep(for: .milliseconds(25))
            }
            throw SelectionIssue.readOnly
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
                if let selected = selection.selected, !selected.editable { throw SelectionIssue.readOnly }
                let primary = TranslationDirection.primary()
                let direction = TranslationDirection.resolve(selection.text, primary: primary, second: TranslationDirection.second(for: primary))
                let bounds = selection.selected?.bounds
                notice.show(l("Translating to ", "正在译为") + PatterLanguages.title(for: direction.target) + "…", working: true, near: bounds)
                let translation = try await TextTranslationService.shared.translate(selection.text, to: direction.target, source: selection.bundle)
                try Task.checkCancellation()
                let result = SelectionAccess.keepingOuterWhitespace(of: selection.text, translation)
                if result != selection.text { try await SelectionAccess.replace(selection, with: result) }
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
