import AppKit
import CaptureKit
import Combine
import PatterLanguageKit
import SwiftUI

/// The state behind the quick window and the Translate page.
@MainActor
final class QuickTranslator: ObservableObject {
    enum Origin: Equatable { case typed, selection(String), clipboard }
    enum VoiceSurface { case page, window }
    enum VoiceState {
        case idle, preparing, recording(Date), transcribing
        case confirm(RemoteProfile, [Float])
        case failed(String, microphoneAccess: Bool = false)
    }

    @Published var voiceSettings = VoiceInput.Settings(localReady: false, configuration: .init()) {
        didSet { if oldValue != voiceSettings { cancelVoice() } }
    }
    @Published private(set) var voiceState = VoiceState.idle
    private var voiceSurface: VoiceSurface?
    private var voiceTask: Task<Void, Never>?
    private let voiceInput: VoiceInput
    var voiceActive: Bool { voiceSurface != nil }
    var canSwap: Bool { direction != nil && !busy && !pending && !voiceActive }

    @Published var input = "" {
        didSet {
            guard oldValue != input else { return }
            cancelVoice()
            speechLanguage = nil
        }
    }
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
    private var translationID = UUID()
    private var sourceApp: String?
    private var translated: String?
    private var speechLanguage: String?
    let translate: (String, String, String?, String?, @escaping (String) -> Void) async throws -> String
    let applyInput: (InputDestination, String, Set<String>) async throws -> Void

    init(voiceInput: VoiceInput = VoiceInput(),
         translate: @escaping (String, String, String?, String?, @escaping (String) -> Void) async throws -> String = { text, target, language, app, partial in
        try await TextTranslationService.shared.translate(text, to: target, source: app, from: language, onPartial: partial)
    }, applyInput: @escaping (InputDestination, String, Set<String>) async throws -> Void = { destination, text, excluded in
        try await SelectionAccess.apply(destination, translation: text, excluded: excluded)
    }) {
        self.voiceInput = voiceInput
        self.translate = translate
        self.applyInput = applyInput
    }

    func resolved(_ text: String) -> TranslationDirection {
        let primary = TranslationDirection.primary()
        // A fixed target is a preference. Only divert this input, without changing the saved choice.
        let preferred = target.isEmpty ? primary : target
        let alternate = TranslationDirection.same(preferred, primary) ? TranslationDirection.second(for: primary) : primary
        if source.isEmpty, let guess = shortLatinMatch(text, preferred: preferred, alternate: alternate) {
            return .init(source: guess, target: alternate)
        }
        return TranslationDirection.resolve(text, primary: preferred, second: alternate,
                                            source: source.isEmpty ? nil : source, reported: speechLanguage)
    }

    // Short greetings often score below the threshold for continuous speech.
    // Require support from the script or ASR and reject conflicting language evidence.
    private func shortLatinMatch(_ text: String, preferred: String, alternate: String) -> String? {
        guard text.count <= 24, text.filter(\.isLetter).count >= 4,
              LanguageDetection.scriptFamilies(in: text) == [.latin] else { return nil }
        if let speechLanguage {
            guard TranslationDirection.same(speechLanguage, preferred) else { return nil }
        } else if !LanguageDetection.hasUnaccountedScript(in: text, allowedLanguages: [alternate]) {
            return nil
        }
        let threshold = text.split(whereSeparator: \.isWhitespace).count <= 2 ? 0.1 : 0.55
        guard let guess = LanguageDetection.dominantName(text, threshold: threshold),
              TranslationDirection.same(guess, preferred),
              LanguageDetection.names(in: text, reported: nil).allSatisfy({ TranslationDirection.same($0, preferred) })
        else { return nil }
        return guess
    }

    func show(_ text: String, origin: Origin, app: String? = nil, destination: InputDestination? = nil) {
        cancelVoice()
        speechLanguage = nil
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
        if sourceApp != destination?.bundle, input.isEmpty || sourceApp == nil {
            sourceApp = destination?.bundle
            refreshEngine()
        }
    }
    func report(_ error: Error) {
        cancelVoice()
        task?.cancel()
        busy = false; pending = false; output = ""; direction = nil
        if case SelectionIssue.permission = error { needsAccessibility = true }
        issue = error.localizedDescription
    }
    func note(accessibility: Bool) { needsAccessibility = accessibility }

    /// Wait for a pause in typing. Each request to a paid service costs tokens, so wait longer there.
    func edited() {
        guard input != translated else { return }
        markTyped()
        schedule(after: engine?.exposure == .thirdParty ? .milliseconds(800) : .milliseconds(300))
    }
    private func markTyped() {
        if destination != nil { destination?.mode = .insertAtCursor }
        // Appending to a selection must keep its per-app route even in a read-only field.
        if input.isEmpty { sourceApp = destination?.bundle }
        if origin != .typed { origin = .typed }
        needsAccessibility = false
    }
    func requestFocus() { focusRequests += 1 }
    func refresh() { schedule(after: .zero) }
    func refreshEngine() { engine = TranslationEngineSummary.current(source: sourceApp) }

    func swap() {
        guard canSwap, let direction else { return }
        speechLanguage = nil
        let next = output.isEmpty ? input : output
        let from = direction.target, to = direction.source ?? TranslationDirection.second(for: direction.target)
        task?.cancel()
        // Both setters refresh. Only the last request survives, after the text is in place.
        input = next
        source = from
        target = PatterLanguages.targets.first { LanguageDetection.languageName($0.key) == LanguageDetection.languageName(to) }?.key ?? to
    }

    func applyDestination(excluded: Set<String> = []) async -> Bool {
        guard let current = destination, !output.isEmpty, !busy, !pending, !voiceActive else { return false }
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
        cancelVoice()
        speechLanguage = nil
        task?.cancel()
        input = ""; output = ""; issue = nil; direction = nil; busy = false; pending = false
        destination = nil; origin = .typed; sourceApp = nil; translated = nil
    }

    // MARK: Voice input

    func startVoice(from surface: VoiceSurface) {
        guard !voiceActive, voiceSettings.available else { return }
        voiceSurface = surface
        voiceState = .preparing
        voiceTask = Task {
            do {
                try Task.checkCancellation()
                let device = try await voiceInput.defaultDevice()
                try Task.checkCancellation()
                let route = try voiceSettings.route(for: device)
                let samples = try await voiceInput.record(device) {
                    if !Task.isCancelled { self.voiceState = .recording(Date()) }
                } finished: {
                    if case .recording = self.voiceState { return false }
                    return true
                }
                try Task.checkCancellation()
                if case let .remote(profile) = route, profile.exposure != .thisMac {
                    voiceState = .confirm(profile, samples)
                } else {
                    await transcribe(samples, using: route)
                }
            } catch { voiceFailed(error) }
        }
    }

    func finishVoice() {
        switch voiceState {
        case .recording:
            voiceState = .transcribing
        case let .confirm(profile, samples):
            voiceState = .transcribing
            voiceTask = Task { await transcribe(samples, using: .remote(profile)) }
        default: break
        }
    }

    func cancelVoice(from surface: VoiceSurface? = nil) {
        guard surface == nil || surface == voiceSurface else { return }
        if case .idle = voiceState { return }
        voiceTask?.cancel()
        voiceTask = nil
        voiceSurface = nil
        voiceState = .idle
    }

    private func voiceFailed(_ error: Error) {
        guard !Task.isCancelled else { return }
        voiceSurface = nil
        voiceTask = nil
        if case AudioCaptureError.permission = error {
            voiceState = .failed(l("Allow Patter in System Settings → Privacy & Security → Microphone.",
                                   "请在「系统设置 → 隐私与安全性 → 麦克风」中允许 Patter 访问麦克风。"), microphoneAccess: true)
        } else {
            voiceState = .failed(error.localizedDescription)
        }
    }

    private func transcribe(_ samples: [Float], using route: VoiceInput.Route) async {
        guard !Task.isCancelled else { return }
        voiceState = .transcribing
        do {
            let result = try await voiceInput.recognize(route, samples)
            try Task.checkCancellation()
            let text = result.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty else { throw VoiceInput.noSpeech }
            voiceSurface = nil
            voiceTask = nil
            voiceState = .idle
            // A language reported for a single utterance cannot describe an earlier draft.
            let empty = input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let compactScripts: Set<LanguageDetection.ScriptFamily> = [.han, .kana, .thai]
            let compact = !LanguageDetection.scriptFamilies(in: String(text.prefix(1))).isDisjoint(with: compactScripts)
            let separator = input.last?.isWhitespace == false && !compact ? " " : ""
            input += separator + text
            if empty, (result.languages?.count ?? 0) <= 1, let label = result.language ?? result.languages?.first {
                speechLanguage = PatterLanguages.choices.first { TranslationDirection.same($0.key, label) }?.key
            }
            markTyped()
            refresh()
        } catch { voiceFailed(error) }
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
            busy = false; pending = false; output = ""; direction = nil; issue = SelectionIssue.tooLong.localizedDescription
            return
        }
        let id = UUID()
        translationID = id
        pending = true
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
                        guard self.busy, self.translationID == id, partial.count > self.output.count || !self.output.hasPrefix(partial) else { return }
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
