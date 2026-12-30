import AppKit
import Carbon

/// Borrows the clipboard for apps that expose no editable selection, then gives it back.
@MainActor
enum PasteboardExchange {
    // Password managers mark secrets with this type. https://nspasteboard.org
    private static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    static func checkPrivacy(_ pasteboard: NSPasteboard) throws {
        if pasteboard.types?.contains(concealed) == true ||
            pasteboard.pasteboardItems?.contains(where: { $0.types.contains(concealed) }) == true { throw SelectionIssue.protected }
    }

    /// Services and rich-text editors may offer only an attributed selection.
    static func text(_ pasteboard: NSPasteboard = .general) throws -> String? {
        try checkPrivacy(pasteboard)
        if let text = pasteboard.string(forType: .string) { return text }
        if let data = pasteboard.data(forType: .rtf) { return NSAttributedString(rtf: data, documentAttributes: nil)?.string }
        if let data = pasteboard.data(forType: .rtfd) { return NSAttributedString(rtfd: data, documentAttributes: nil)?.string }
        return nil
    }

    static func snapshot(_ pasteboard: NSPasteboard = .general) -> [NSPasteboardItem] {
        (pasteboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        }
    }
    /// Does nothing when something else was copied in the meantime.
    static func restore(_ items: [NSPasteboardItem], over change: Int, _ pasteboard: NSPasteboard = .general) {
        guard pasteboard.changeCount == change else { return }
        pasteboard.clearContents()
        if !items.isEmpty { pasteboard.writeObjects(items) }
    }

    private static func checkTarget(_ pid: pid_t) throws {
        try Task.checkCancellation()
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { throw SelectionIssue.changed }
        guard AXIsProcessTrusted() else { throw SelectionIssue.permission }
        guard !IsSecureEventInputEnabled() else { throw SelectionIssue.protected }
    }

    /// Asks the app to copy its selection. Nil when nothing was selected.
    static func copySelection(from pid: pid_t) async throws -> String? {
        try checkTarget(pid)
        let pasteboard = NSPasteboard.general
        try checkPrivacy(pasteboard)
        let saved = snapshot()
        let before = pasteboard.changeCount
        try checkTarget(pid)
        press("c", fallback: kVK_ANSI_C, pid: pid)
        // Once Copy is posted, finish restoring the borrowed board even on cancellation.
        for _ in 0..<27 where pasteboard.changeCount == before {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(15)) { continuation.resume() }
            }
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { throw SelectionIssue.changed }
        guard pasteboard.changeCount != before else { return nil }
        let change = pasteboard.changeCount
        defer { restore(saved, over: change) }
        try checkTarget(pid)
        return try text()
    }

    static func paste(_ text: String, into pid: pid_t) async throws {
        try checkTarget(pid)
        let pasteboard = NSPasteboard.general
        try checkPrivacy(pasteboard)
        let saved = snapshot()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(), forType: transient)
        try checkTarget(pid)
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            restore(saved, over: pasteboard.changeCount)
            throw SelectionIssue.unsupported
        }
        let change = pasteboard.changeCount
        press("v", fallback: kVK_ANSI_V, pid: pid)
        // Apps read the clipboard after the key event returns. Restoring too early pastes the old contents;
        // wait uncancelled so task cancellation right after Cmd+V never restores the old clipboard prematurely.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(450)) { continuation.resume() }
        }
        restore(saved, over: change)
    }

    private static func press(_ letter: String, fallback: Int, pid: pid_t) {
        let source = CGEventSource(stateID: .privateState)
        let key = KeyboardLayout.key(typing: letter, fallback: fallback)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
            event?.flags = .maskCommand
            event?.postToPid(pid)
        }
    }
}
