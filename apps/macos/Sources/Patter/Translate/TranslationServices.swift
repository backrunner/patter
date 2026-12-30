import AppKit

/// Entries in the macOS Services menu. macOS passes the selection in and
/// puts the reply back, so these work without the Accessibility permission.
@MainActor
final class TranslationServices: NSObject {
    private let show: (String) -> Void
    private let image: (TranslationImage) -> Void
    private let blocked: () -> Set<String>
    init(blocked: @escaping () -> Set<String> = { [] }, image: @escaping (TranslationImage) -> Void = { _ in }, show: @escaping (String) -> Void) {
        self.image = image
        self.show = show
        self.blocked = blocked
    }

    private func allowed(_ error: AutoreleasingUnsafeMutablePointer<NSString>) -> Bool {
        if let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier,
           ScreenReader.excludes(bundle: bundle, pid: app.processIdentifier, rules: blocked()) {
            error.pointee = SelectionIssue.blocked.localizedDescription as NSString
            return false
        }
        return true
    }

    @objc func translateImage(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        guard allowed(error) else { return }
        do {
            guard let source = try TranslationImage.pasted(pasteboard) else { throw TranslationImage.missing }
            image(source)
        } catch let failure { error.pointee = failure.localizedDescription as NSString }
    }

    @objc func translateSelection(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        guard allowed(error), let text = try? PasteboardExchange.text(pasteboard), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        show(text)
    }

    @objc func replaceSelection(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        guard allowed(error), let text = try? PasteboardExchange.text(pasteboard), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let primary = TranslationDirection.primary()
        let direction = TranslationDirection.resolve(text, primary: primary, second: TranslationDirection.second(for: primary))
        var outcome: Result<String, Error>?
        let task = Task { @MainActor in
            do { outcome = .success(try await TextTranslationService.shared.translate(text, to: direction.target)) }
            catch { outcome = .failure(error) }
        }
        // The calling app waits for this method to return. Info.plist gives it 60 seconds.
        let deadline = Date().addingTimeInterval(55)
        while outcome == nil, Date() < deadline { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
        switch outcome {
        case .success(let translation):
            guard !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                error.pointee = l("Missing translation.", "缺少译文。") as NSString
                return
            }
            pasteboard.clearContents()
            pasteboard.setString(SelectionAccess.keepingOuterWhitespace(of: text, translation), forType: .string)
        case .failure(let failure): error.pointee = failure.localizedDescription as NSString
        case nil:
            task.cancel()
            error.pointee = l("The translation took too long.", "翻译超时。") as NSString
        }
    }
}
