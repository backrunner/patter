import AppKit
import Combine
import PatterLanguageKit
import SwiftUI

/// The state behind the quick window and the Translate page.
@MainActor
final class QuickTranslator: ObservableObject {
    enum Origin: Equatable { case typed, selection(String), clipboard }

    @Published var input = ""
    @Published private(set) var output = ""
    @Published private(set) var direction: TranslationDirection?
    @Published private(set) var busy = false
    @Published private(set) var pending = false
    @Published private(set) var issue: String?
    @Published private(set) var needsAccessibility = false
    @Published private(set) var origin = Origin.typed
    @Published private(set) var engine: TranslationEngineSummary?
    @Published private(set) var destination: InputDestination?
    /// Counts how often the window asked for the cursor to be in the text field.
    @Published private(set) var focusRequests = 0
    /// Empty means detect.
    @Published var source = UserDefaults.standard.string(forKey: "quickSource") ?? "" {
        didSet { UserDefaults.standard.set(source, forKey: "quickSource"); refresh() }
    }
    /// Empty means follow the user's two languages.
    @Published var target = UserDefaults.standard.string(forKey: "quickTarget") ?? "" {
        didSet { UserDefaults.standard.set(target, forKey: "quickTarget"); refresh() }
    }

    static let characterLimit = 20_000
    private struct Key: Hashable { let text: String, source: String, target: String, engine: String }
    private var remembered: [Key: String] = [:]
    private var rememberedOrder: [Key] = []
    private var task: Task<Void, Never>?
    private var sourceApp: String?
    private var translated: String?
    let translate: (String, String, String?, String?, @escaping (String) -> Void) async throws -> String
    let applyInput: (InputDestination, String, Set<String>) async throws -> Void

    init(translate: @escaping (String, String, String?, String?, @escaping (String) -> Void) async throws -> String = { text, target, language, app, partial in
        try await TextTranslationService.shared.translate(text, to: target, source: app, from: language, onPartial: partial)
    }, applyInput: @escaping (InputDestination, String, Set<String>) async throws -> Void = { destination, text, excluded in
        try await SelectionAccess.apply(destination, translation: text, excluded: excluded)
    }) {
        self.translate = translate
        self.applyInput = applyInput
    }

    func resolved(_ text: String) -> TranslationDirection {
        let primary = TranslationDirection.primary()
        if !target.isEmpty { return .init(source: source.isEmpty ? TranslationDirection.resolve(text, primary: target, second: target).source : source, target: target) }
        if !source.isEmpty {
            let same = LanguageDetection.languageName(source) == LanguageDetection.languageName(primary)
            return .init(source: source, target: same ? TranslationDirection.second(for: primary) : primary)
        }
        return TranslationDirection.resolve(text, primary: primary, second: TranslationDirection.second(for: primary))
    }

    func show(_ text: String, origin: Origin, app: String? = nil, destination: InputDestination? = nil) {
        task?.cancel()
        self.origin = origin
        sourceApp = app ?? destination?.bundle
        self.destination = destination
        needsAccessibility = false
        pending = false
        output = ""; issue = nil; translated = nil
        input = text
        refresh()
    }
    func setDestination(_ destination: InputDestination?) {
        self.destination = destination
        if let destination, sourceApp == nil {
            sourceApp = destination.bundle
            refreshEngine()
        }
    }
    func report(_ error: Error) {
        task?.cancel()
        busy = false; pending = false; output = ""; direction = nil
        if case SelectionIssue.permission = error { needsAccessibility = true }
        issue = error.localizedDescription
    }
    func note(accessibility: Bool) { needsAccessibility = accessibility }

    /// Wait for a pause in typing. Each request to a paid service costs tokens, so wait longer there.
    func edited() {
        guard input != translated else { return }
        if destination != nil { destination?.mode = .insertAtCursor }
        if origin != .typed { origin = .typed; sourceApp = destination?.bundle }
        needsAccessibility = false
        schedule(after: engine?.exposure == .thirdParty ? .milliseconds(800) : .milliseconds(300))
    }
    func requestFocus() { focusRequests += 1 }
    func refresh() { schedule(after: .zero) }
    func refreshEngine() { engine = TranslationEngineSummary.current(source: sourceApp) }

    func swap() {
        guard let direction else { return }
        let next = output.isEmpty ? input : output
        let from = direction.target, to = direction.source ?? TranslationDirection.second(for: direction.target)
        task?.cancel()
        // Both setters refresh. Only the last request survives, after the text is in place.
        input = next
        source = from
        target = PatterLanguages.targets.first { LanguageDetection.languageName($0.key) == LanguageDetection.languageName(to) }?.key ?? to
    }

    func applyDestination(excluded: Set<String> = []) async -> Bool {
        guard let current = destination, !output.isEmpty, !busy, !pending else { return false }
        do {
            try await applyInput(current, output, excluded)
            // After replacing a selection once (e.g. while pinned), subsequent inputs insert at the cursor.
            if destination?.replacesSelection == true { destination?.mode = .insertAtCursor }
            return true
        } catch {
            issue = error.localizedDescription
            return false
        }
    }

    func clear() {
        task?.cancel()
        input = ""; output = ""; issue = nil; direction = nil; busy = false; pending = false
        destination = nil; origin = .typed; sourceApp = nil; translated = nil
    }

    private func schedule(after delay: Duration) {
        task?.cancel()
        let text = input
        translated = text
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            output = ""; issue = nil; direction = nil; busy = false; pending = false
            return
        }
        guard text.count <= Self.characterLimit else {
            busy = false; pending = false; output = ""; issue = SelectionIssue.tooLong.localizedDescription
            return
        }
        pending = delay > .zero
        task = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self else { return }
            pending = false
            refreshEngine()
            let direction = resolved(text)
            self.direction = direction
            issue = nil
            let key = Key(text: text, source: source, target: direction.target,
                          engine: [engine?.host, engine?.model].compactMap { $0 }.joined(separator: "|"))
            if let saved = remembered[key] { output = saved; busy = false; return }
            busy = true
            do {
                let result = try await translate(text, direction.target, source.isEmpty ? nil : source, sourceApp) { partial in
                    Task { @MainActor in
                        guard self.busy, self.translated == text, partial.count > self.output.count || !self.output.hasPrefix(partial) else { return }
                        self.output = partial
                    }
                }
                guard !Task.isCancelled else { return }
                output = result
                remember(result, key)
            } catch {
                guard !Task.isCancelled else { return }
                output = ""
                issue = error.localizedDescription
            }
            busy = false
        }
    }
    private func remember(_ value: String, _ key: Key) {
        if remembered.updateValue(value, forKey: key) == nil { rememberedOrder.append(key) }
        if rememberedOrder.count > 64 { remembered.removeValue(forKey: rememberedOrder.removeFirst()) }
    }
}
