import AppKit

/// The two entries Patter adds to every app's Services menu. macOS passes the selection in and
/// puts the reply back, so these work without the Accessibility permission.
@MainActor
final class TranslationServices: NSObject {
    private let show: (String) -> Void
    init(show: @escaping (String) -> Void) { self.show = show }

    @objc func translateSelection(_ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        guard let text = pasteboard.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        show(text)
    }

    @objc func replaceSelection(_ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        guard let text = pasteboard.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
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
            pasteboard.clearContents()
            pasteboard.setString(SelectionAccess.keepingOuterWhitespace(of: text, translation), forType: .string)
        case .failure(let failure): error.pointee = failure.localizedDescription as NSString
        case nil:
            task.cancel()
            error.pointee = l("The translation took too long.", "翻译超时。") as NSString
        }
    }
}
