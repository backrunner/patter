import AppKit
import CaptureKit
import Combine
import PatterLanguageKit
import SwiftUI

/// The state behind the quick window and the Translate page.
@MainActor
final class QuickTranslator: ObservableObject {
    enum Origin: Equatable { case typed, selection(String), clipboard, image }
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
    @Published private(set) var readingImage = false
    @Published private(set) var applying = false
    var resultReady: Bool {
        !busy && !pending && !voiceActive && !applying && translated == input &&
            !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    @Published private(set) var pending = false
    @Published private(set) var issue: String?
    @Published private(set) var needsAccessibility = false
    @Published private(set) var origin = Origin.typed
    @Published private(set) var engine: TranslationEngineSummary?
    @Published private(set) var destination: InputDestination?
    /// A draft may follow an empty caret, but it must never overwrite a different selection.
    private var originalSelection: InputDestination?
    /// Counts how often the window asked for the cursor to be in the text field.
    @Published private(set) var focusRequests = 0
    /// Empty means detect; transient for the current session.
    @Published var source = "" {
        didSet { if !suppressLanguageRefresh, oldValue != source { refresh() } }
    }
    /// Empty means follow automatic/learned direction; transient for the current session.
    @Published var target = "" {
        didSet {
            if !swapping, oldValue != target { targetChosenBySwap = false }
            if !suppressLanguageRefresh, oldValue != target { refresh() }
        }
    }

    static let characterLimit = 20_000
    private struct Key: Hashable { let text: String, source: String, target: String, engine: String }
    private struct ManualRecord {
        var text: String
        let sourceKey: String
        var target: String
    }
    private var remembered: [Key: String] = [:]
    private var rememberedOrder: [Key] = []
    private var lastManualRecord: ManualRecord?
    private var suppressLanguageRefresh = false
    private var swapping = false
    private var targetChosenBySwap = false
    private var task: Task<Void, Never>?
    private var translationID = UUID()
    private var sourceApp: String?
    private var translated: String?
    private var speechLanguage: String?
    let defaults: UserDefaults
    let clock: () -> Date
    let translate: (String, String, String?, String?, @escaping (String) -> Void) async throws -> String
    let applyInput: (InputDestination, String, Set<String>) async throws -> Void
    let prewarm: (String?, String?) -> Void

    init(voiceInput: VoiceInput = VoiceInput(),
         defaults: UserDefaults = .standard,
         translate: @escaping (String, String, String?, String?, @escaping (String) -> Void) async throws -> String = { text, target, language, app, partial in
        try await TextTranslationService.shared.translate(text, to: target, source: app, from: language, onPartial: partial)
    }, applyInput: @escaping (InputDestination, String, Set<String>) async throws -> Void = { destination, text, excluded in
        try await SelectionAccess.apply(destination, translation: text, excluded: excluded)
    }, prewarm: @escaping (String?, String?) -> Void = { app, target in
        TextTranslationService.prewarm(source: app, target: target)
    }, clock: @escaping () -> Date = Date.init) {
        self.voiceInput = voiceInput
        self.defaults = defaults
        self.clock = clock
        self.translate = translate
        self.applyInput = applyInput
        self.prewarm = prewarm
    }

    func resolved(_ text: String) -> TranslationDirection {
        let primary = TranslationDirection.primary(defaults)
        let second = TranslationDirection.second(for: primary, defaults, now: clock())
        return TranslationDirection.resolve(
            text,
            primary: primary,
            second: second,
            preferredTarget: target.isEmpty ? nil : target,
            source: source.isEmpty ? nil : source,
            reported: speechLanguage,
            defaults: defaults,
            now: clock()
        )
    }

    func resetManualLanguages(refreshing: Bool = false) {
        lastManualRecord = nil
        targetChosenBySwap = false
        guard !source.isEmpty || !target.isEmpty else { return }
        suppressLanguageRefresh = true
        source = ""
        target = ""
        suppressLanguageRefresh = false
        if refreshing {
            refresh()
        } else {
            translated = nil
            if !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                direction = resolved(input)
            }
        }
    }

    func windowClosed() {
        cancelVoice(from: .window)
        task?.cancel()
        if busy || pending { output = ""; translated = nil }
        readingImage = false
        busy = false
        pending = false
        resetManualLanguages(refreshing: false)
    }

    func show(_ text: String, origin: Origin, app: String? = nil, destination: InputDestination? = nil) {
        cancelVoice()
        speechLanguage = nil
        task?.cancel()
        readingImage = false
        lastManualRecord = nil
        self.origin = origin
        sourceApp = app ?? destination?.bundle
        self.destination = destination
        originalSelection = destination?.replacesSelection == true ? destination : nil
        needsAccessibility = false
        pending = false
        output = ""; issue = nil; translated = nil
        input = text
        refresh()
    }
    func showImage(_ image: TranslationImage, app: String? = nil,
                   recognize: @escaping (TranslationImage) async throws -> String = DocumentImageReader.quickText) {
        show("", origin: .image, app: app)
        refreshEngine()
        busy = true
        readingImage = true
        task = Task {
            do {
                let text = try await recognize(image)
                try Task.checkCancellation()
                let note = needsAccessibility
                show(text, origin: .image, app: app)
                needsAccessibility = note
            } catch {
                if !Task.isCancelled { report(error) }
            }
        }
    }

    func pasteImage() {
        do {
            guard let image = try TranslationImage.pasted() else { throw TranslationImage.missing }
            showImage(image)
        } catch { issue = error.localizedDescription }
    }

    func setDestination(_ destination: InputDestination?) {
        self.destination = destination
        originalSelection = destination?.replacesSelection == true ? destination : nil
        if sourceApp != destination?.bundle, input.isEmpty || sourceApp == nil {
            sourceApp = destination?.bundle
            refreshEngine()
        }
    }

    /// Refresh the write action without changing the translation's source or model.
    func updateFocus(_ focus: SelectionSource.Focus?) {
        guard !applying else { return }
        guard let focus, let input = focus.input, input.editable else {
            destination = nil
            return
        }
        if input.hasCaret {
            destination = .focused(focus)
        } else if let originalSelection {
            guard focus.pid == originalSelection.pid, focus.bundle == originalSelection.bundle,
                  (try? originalSelection.validate(input)) != nil else {
                destination = nil
                return
            }
            destination = originalSelection
        } else if origin == .typed, let target = InputDestination.focused(focus) {
            originalSelection = target
            destination = target
        } else {
            destination = nil
        }
    }
    func report(_ error: Error) {
        cancelVoice()
        task?.cancel()
        busy = false; readingImage = false; pending = false; output = ""; direction = nil
        if case SelectionIssue.permission = error { needsAccessibility = true }
        issue = error.localizedDescription
    }
    func note(accessibility: Bool) { needsAccessibility = accessibility }

    /// Wait for a pause in typing. Each request to a paid service costs tokens, so wait longer there.
    func edited() {
        guard input != translated else { return }
        markTyped()
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            resetManualLanguages(refreshing: false)
        } else if engine?.exposure != .thirdParty {
            // Wake the local worker immediately on the first keystroke so the 300 ms typing pause
            // overlaps with model loading and prompt prefix KV warmup.
            prewarm(sourceApp, target.isEmpty ? nil : target)
        }
        schedule(after: engine?.exposure == .thirdParty ? .milliseconds(800) : .milliseconds(300))
    }
    private func markTyped() {
        // Editing the draft doesn't change the selection in the source app.
        // Appending to a selection must keep its per-app route even in a read-only field.
        if input.isEmpty { sourceApp = destination?.bundle }
        if origin != .typed { origin = .typed }
        if needsAccessibility { needsAccessibility = !SystemPrivacy.accessibility.isAllowed() }
    }
    func requestFocus() { focusRequests += 1 }
    func refresh() { if !readingImage { schedule(after: .zero) } }
    func refreshEngine() { engine = TranslationEngineSummary.current(source: sourceApp) }

    func swap() {
        guard canSwap, let direction else { return }
        speechLanguage = nil
        let next = output.isEmpty ? input : output
        let from = direction.target, to = direction.source ?? TranslationDirection.second(for: direction.target, defaults, now: clock())
        task?.cancel()
        // Update both fields atomically and mark as swap so back-translation checks do not bias learned targets.
        swapping = true
        suppressLanguageRefresh = true
        input = next
        source = from
        target = PatterLanguages.targets.first { LanguageDetection.languageName($0.key) == LanguageDetection.languageName(to) }?.key ?? to
        suppressLanguageRefresh = false
        swapping = false
        targetChosenBySwap = true
        refresh()
    }

    func applyDestination(excluded: Set<String> = []) async -> Bool {
        guard resultReady, let current = destination else { return false }
        let id = translationID
        applying = true
        defer { applying = false }
        do {
            try await applyInput(current, output, excluded)
            guard id == translationID else { return false }
            // The editor may have lost focus or selected the new text. Wait for a
            // fresh caret before offering another write in a pinned window.
            originalSelection = nil
            destination = nil
            issue = nil
            return true
        } catch {
            guard id == translationID else { return false }
            destination = nil
            if case SelectionIssue.permission = error { needsAccessibility = true }
            issue = error.localizedDescription
            return false
        }
    }

    func clear() {
        cancelVoice()
        speechLanguage = nil
        task?.cancel()
        translationID = UUID()
        readingImage = false; needsAccessibility = false
        input = ""; output = ""; issue = nil; direction = nil; busy = false; pending = false
        destination = nil; originalSelection = nil; origin = .typed; sourceApp = nil
        resetManualLanguages(refreshing: false)
        // The field can deliver onChange after a selection error has been reported.
        translated = ""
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
        readingImage = false
        translationID = UUID()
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
        let id = translationID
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
            if let saved = remembered[key] {
                output = saved
                busy = false
                recordManualUsageIfNeeded(text: text, direction: direction)
                return
            }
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
                if !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    recordManualUsageIfNeeded(text: text, direction: direction)
                }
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

    private func recordManualUsageIfNeeded(text: String, direction: TranslationDirection) {
        guard !target.isEmpty, !targetChosenBySwap else { return }
        let manualTarget = TranslationDirection.canonicalTargetKey(target)
        guard !manualTarget.isEmpty,
              TranslationDirection.same(direction.target, manualTarget),
              let detectedSource = direction.source,
              !TranslationDirection.same(detectedSource, manualTarget) else { return }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return }
        let sourceKey = LanguageDetection.languageName(detectedSource)
        guard !sourceKey.isEmpty else { return }

        if let prev = lastManualRecord, prev.sourceKey == sourceKey {
            if prev.target == manualTarget,
               trimmedText.hasPrefix(prev.text) || prev.text.hasPrefix(trimmedText) {
                lastManualRecord?.text = trimmedText
                return
            }
            if prev.target != manualTarget, prev.text == trimmedText {
                TranslationDirection.recordManualTarget(
                    manualTarget,
                    forSource: detectedSource,
                    reverting: prev.target,
                    defaults: defaults,
                    now: clock()
                )
                lastManualRecord = ManualRecord(text: trimmedText, sourceKey: sourceKey, target: manualTarget)
                return
            }
        }

        TranslationDirection.recordManualTarget(
            manualTarget,
            forSource: detectedSource,
            defaults: defaults,
            now: clock()
        )
        lastManualRecord = ManualRecord(text: trimmedText, sourceKey: sourceKey, target: manualTarget)
    }
}
