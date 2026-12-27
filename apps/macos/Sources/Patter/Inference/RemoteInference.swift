import Foundation
import NaturalLanguage
import PatterLanguageKit

private extension SpeakerTurn {
    mutating func displayUnderstood(in target: TranslationTarget) {
        if let translation { self.translation = target.display(translation); return }
        let display = target.displayUnderstood(text, language: language, observed: languages ?? [])
        if display != text { translation = display }
    }
}

private extension InferenceResult {
    mutating func displayUnderstood(in target: TranslationTarget) {
        guard target.script != nil, let text else { return }
        if var turns = speakerTurns, !turns.isEmpty {
            for index in turns.indices { turns[index].displayUnderstood(in: target) }
            speakerTurns = turns
            if turns.contains(where: { $0.translation != nil }) {
                translation = turns.map { $0.translation ?? $0.text }.joined(separator: "\n")
            }
        } else {
            let display = target.displayUnderstood(text, language: language, observed: languages ?? [])
            if display != text { translation = display }
        }
    }
}

/// A source owns one cancellable route. All sources share the local MLX slot.
final class RoutedInferenceWorker {
    private let model: LocalModelSetup
    private let pool: LocalInferencePool
    private let owner = UUID()
    private let route: InferenceRoute
    private let usesCohere: Bool
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var stopped = false

    init(asr: URL, mt: URL?, route: InferenceRoute, diarizer: URL? = nil,
         executable: URL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/patter-mlx-worker"),
         pool: LocalInferencePool = .shared) {
        usesCohere = CohereTranscription.isModel(asr)
        self.route = route
        self.pool = pool
        let root = asr.deletingLastPathComponent()
        model = LocalModelSetup(asr: asr, mt: mt, diarizer: diarizer, executable: executable,
                                draftMT: ModelLibrary.selectedDraftMT(in: root, primaryMT: mt),
                                vad: ModelLibrary.selectedVAD(in: root),
                                separator: ModelLibrary.selectedSeparator(in: root),
                                separator3: ModelLibrary.selectedSeparator3(in: root),
                                voiceprint: ModelLibrary.selectedVoiceprint(in: root),
                                ocr: ModelLibrary.selectedOCR(in: root))
    }
    func run(samples: [Float], pcm16Base64: String? = nil, streamPartials: Bool = true,
             target: String?, alternateTarget: String? = nil, nativeLanguage: String? = nil, allowNativeCaptions: Bool? = nil,
             sourceID: String? = nil, cacheScope: String? = nil, isDraft: Bool = false, route override: InferenceRoute? = nil,
             original: ((InferenceResult) -> Void)? = nil, completion: @escaping (Result<InferenceResult, Error>) -> Void) {
        let selected = override ?? route
        let understood = UserDefaults.standard.stringArray(forKey: "understoodLanguages") ?? []
        let effectiveNative = nativeLanguage ?? PatterLanguages.effectiveNativeLanguage
        let effectiveAllowNative = allowNativeCaptions ?? PatterLanguages.allowNativeLanguageCaptions
        let validAlternate: String? = {
            guard let target, !target.isEmpty, let alternateTarget else { return nil }
            let trimmed = alternateTarget.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  Self.languageName(trimmed) != Self.languageName(target) else { return nil }
            return trimmed
        }()
        let bidirectionalLanguages: Set<String> = {
            guard let target, !target.isEmpty, let validAlternate else { return [] }
            return [Self.languageName(target), Self.languageName(validAlternate)]
        }()
        let nativeCoveredByBidirectional = !effectiveNative.isEmpty
            && bidirectionalLanguages.contains(Self.languageName(effectiveNative))
        let baseUnderstood = effectiveNative.isEmpty ? understood : understood + [effectiveNative]
        let effectiveUnderstood = bidirectionalLanguages.isEmpty
            ? baseUnderstood
            : baseUnderstood.filter { !bidirectionalLanguages.contains(Self.languageName($0)) }
        lock.withLock {
            guard !stopped else { completion(.failure(CancellationError())); return }
            task = Task {
                do {
                    var result: InferenceResult
                    if let remote = selected.asr {
                        result = try await remote.transcribe(samples, sourceID: sourceID)
                    } else {
                        let combined = selected.mt == nil
                        let encodedPCM = pcm16Base64 ?? InferencePCM.encode(samples).base64EncodedString()
                        let input = LocalInferenceInput(
                            pcm16Base64: encodedPCM,
                            targetLanguage: combined ? target : nil,
                            alternateTargetLanguage: combined ? validAlternate : nil,
                            nativeLanguage: (effectiveNative.isEmpty || nativeCoveredByBidirectional) ? nil : effectiveNative,
                            allowNativeCaptions: effectiveAllowNative,
                            sourceID: sourceID,
                            cacheScope: cacheScope,
                            isDraft: isDraft,
                            skipLanguages: understood,
                            streamPartials: streamPartials ? nil : false,
                            cohere: usesCohere ? .preferences() : nil
                        )
                        result = try await pool.perform(input, owner: owner, setup: model, original: combined ? original : nil)
                        if !isDraft {
                            Self.recordLocal(result, setup: model, audioSeconds: Double(encodedPCM.utf8.count / 4 * 3) / 32_000)
                        }
                        if combined {
                            try Task.checkCancellation()
                            completion(.success(result))
                            return
                        }
                    }
                    try Task.checkCancellation()
                    if !effectiveNative.isEmpty && !nativeCoveredByBidirectional {
                        if let policyResult = Self.applyNativePolicy(result, native: effectiveNative,
                                                                     allowNativeCaptions: effectiveAllowNative,
                                                                     target: target) {
                            completion(.success(policyResult))
                            return
                        }
                        if !effectiveAllowNative, var turns = result.speakerTurns, !turns.isEmpty {
                            turns.removeAll { turn in
                                let speech = InferenceResult(id: result.id, text: turn.text,
                                                             language: turn.language, languages: turn.languages)
                                return Self.isPurelyLanguage(effectiveNative, in: speech)
                            }
                            if turns.isEmpty {
                                completion(.success(InferenceResult(id: result.id, text: "")))
                                return
                            }
                            result.speakerTurns = turns
                            result.text = turns.map(\.text).joined(separator: "\n")
                        }
                    }
                    if let text = result.text, !text.isEmpty, let target {
                        let skipWhole: Bool
                        if validAlternate != nil {
                            skipWhole = !effectiveUnderstood.isEmpty
                                && Self.shouldSkip(result, target: effectiveUnderstood[0], understood: effectiveUnderstood)
                        } else {
                            skipWhole = Self.shouldSkip(result, target: target, understood: effectiveUnderstood)
                        }
                        if skipWhole {
                            result.displayUnderstood(in: TranslationTarget(target))
                        } else {
                            original?(result)
                            do {
                                if var turns = result.speakerTurns, !turns.isEmpty {
                                    defer {
                                        result.speakerTurns = turns
                                        if turns.contains(where: { $0.translation != nil }) {
                                            result.translation = turns.map { $0.translation ?? $0.text }.joined(separator: "\n")
                                        }
                                    }
                                    for index in turns.indices where !turns[index].text.isEmpty {
                                        try Task.checkCancellation()
                                        let turn = turns[index]
                                        let speech = InferenceResult(id: result.id, text: turn.text,
                                                                     language: turn.language, languages: turn.languages)
                                        let turnTarget = Self.resolveTarget(for: speech, target: target, alternateTarget: validAlternate)
                                        let turnDestination = TranslationTarget(turnTarget)
                                        if let translation = turn.translation {
                                            turns[index].translation = turnDestination.display(translation)
                                            continue
                                        }
                                        let isNativeTurn = !effectiveNative.isEmpty && !nativeCoveredByBidirectional
                                            && Self.isPurelyLanguage(effectiveNative, in: speech)
                                        let shouldSkipTurn: Bool
                                        if validAlternate != nil {
                                            shouldSkipTurn = isNativeTurn
                                                || (!effectiveUnderstood.isEmpty
                                                    && Self.shouldSkip(speech, target: effectiveUnderstood[0], understood: effectiveUnderstood))
                                        } else {
                                            shouldSkipTurn = isNativeTurn || Self.shouldSkip(speech, target: target, understood: effectiveUnderstood)
                                        }
                                        if shouldSkipTurn {
                                            turns[index].displayUnderstood(in: turnDestination)
                                        } else {
                                            turns[index].translation = try await translate(turn.text, to: turnTarget, speech: speech,
                                                                                         understood: effectiveUnderstood, isDraft: isDraft,
                                                                                         endpoint: selected.mt)
                                        }
                                    }
                                } else {
                                    let resolvedTarget = Self.resolveTarget(for: result, target: target, alternateTarget: validAlternate)
                                    result.translation = try await translate(text, to: resolvedTarget, speech: result,
                                                                             understood: effectiveUnderstood, isDraft: isDraft,
                                                                             endpoint: selected.mt)
                                }
                            } catch { result.translationError = error.localizedDescription }
                        }
                    }
                    try Task.checkCancellation()
                    completion(.success(result))
                } catch { completion(.failure(error)) }
            }
        }
    }

    static func resolveTarget(for result: InferenceResult, target: String, alternateTarget: String?) -> String {
        guard let alternateTarget else { return target }
        let trimmedAlt = alternateTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAlt.isEmpty, languageName(trimmedAlt) != languageName(target) else { return target }
        if isPurelyLanguage(target, in: result) { return trimmedAlt }
        if let text = result.text,
           TranslationTarget(target).chineseOriginal(text, language: result.language, observed: result.languages ?? []) != nil {
            return trimmedAlt
        }
        return target
    }
    private func translate(_ text:String, to target:String, speech:InferenceResult, understood:[String], isDraft: Bool = false, endpoint:RemoteEndpoint?) async throws -> String? {
        let required = Self.hasUnfamiliarSpeech(speech, target: target, understood: understood)
        if let endpoint { return try await endpoint.translate(text, to:target, requiresTranslation: required) }
        let response = try await pool.perform(.init(targetLanguage: target, isDraft: isDraft ? true : nil, text: text,
                                                    sourceLanguage: speech.language,
                                                    requiresTranslation: required), owner: owner, setup: model)
        if let error = response.translationError { throw PatterError(error) }
        if !isDraft, let translation = response.translation {
            UsageLedger.shared.record(provider: "", model: model.translationName, usage: TokenUsage(source: [text], output: [translation]))
        }
        return response.translation
    }
    private static func recordLocal(_ result: InferenceResult, setup: LocalModelSetup, audioSeconds: Double) {
        if audioSeconds > 0 { UsageLedger.shared.record(provider: "", model: setup.asr.lastPathComponent, audioSeconds: audioSeconds) }
        if let text = result.text, let translation = result.translation, translation != text {
            UsageLedger.shared.record(provider: "", model: setup.translationName, usage: TokenUsage(source: [text], output: [translation]))
        }
    }
    func stop() {
        lock.withLock {
            stopped = true
            task?.cancel()
            task = nil
            pool.release(owner: owner)
        }
    }
    private static func languageName(_ value: String) -> String {
        LanguageDetection.languageName(value)
    }

    static func sameLanguage(_ target: String, _ detected: String?, _ text: String) -> Bool {
        guard text.count >= 12 else { return false }
        let destination = languageName(target)
        if let detected, languageName(detected) != destination { return false }
        // A third-party endpoint may return text alone. Without per-language
        // metadata, keep mixed or unaccounted scripts eligible for translation.
        if LanguageDetection.hasMixedScripts(text, allowHanWithKana: destination == "japanese")
            || LanguageDetection.hasUnaccountedScript(in: text, allowedLanguages: [destination]) {
            return false
        }
        guard let dominant = LanguageDetection.dominantName(text, threshold: 0.90) else { return false }
        return languageName(dominant) == destination
    }

    static func shouldSkip(_ result: InferenceResult, target: String, understood: [String]) -> Bool {
        if hasUnfamiliarSpeech(result, target: target, understood: understood) { return false }
        let text = result.text ?? ""
        let observedNames = Set(result.languages ?? []).union(LanguageDetection.names(in: text, reported: result.language)).sorted()
        if !text.isEmpty,
           TranslationTarget(target).chineseOriginal(text, language: result.language, observed: observedNames) != nil {
            return true
        }
        let allowed = Set((understood + [target]).map(languageName))
        if LanguageDetection.hasUnaccountedScript(in: text, allowedLanguages: allowed) { return false }
        if !text.isEmpty,
           allowed.contains(where: { LanguageDetection.isPurelyLanguage($0, detected: result.language, text: text, names: observedNames) }) {
            return true
        }
        if let languages = result.languages, !languages.isEmpty {
            let observed = Set(languages.map(languageName)).union(observedNames.map(languageName))
            guard observed.isSubset(of: allowed) else { return false }
            if observed.count > 1 { return true }
            return observed.contains { sameLanguage($0, result.language, text) }
        }
        return allowed.contains { sameLanguage($0, result.language, text) }
    }

    static func hasUnfamiliarSpeech(_ result: InferenceResult, target: String, understood: [String]) -> Bool {
        let observed = (result.languages ?? []) + (result.language.map { [$0] } ?? [])
        let known = Set((understood + [target]).map(languageName))
        return observed.contains { !known.contains(languageName($0)) }
    }

    static func isPurelyLanguage(_ language: String, in result: InferenceResult) -> Bool {
        guard let raw = result.text else { return false }
        let names = Set(result.languages ?? []).union(LanguageDetection.names(in: raw, reported: result.language)).sorted()
        return LanguageDetection.isPurelyLanguage(language, detected: result.language, text: raw, names: names)
    }

    static func applyNativePolicy(_ result: InferenceResult, native: String, allowNativeCaptions: Bool,
                                  target: String?) -> InferenceResult? {
        guard result.speakerTurns == nil || result.speakerTurns?.isEmpty == true else { return nil }
        guard isPurelyLanguage(native, in: result) else { return nil }
        if !allowNativeCaptions { return InferenceResult(id: result.id, text: "") }
        var output = result
        output.translation = nil
        let displayTarget = TranslationTarget((target?.isEmpty == false) ? target! : native)
        if displayTarget.script != nil {
            output.displayUnderstood(in: displayTarget)
        } else {
            output.displayUnderstood(in: TranslationTarget(native))
        }
        return output
    }
}

struct TextTranslationRoute {
    let endpoint: RemoteEndpoint?
    let model: LocalModelSetup

    static func selected(source: String?) throws -> Self {
        let config = try RemoteConfiguration.load()
        // Text-only callers never need the ASR credential.
        var textOnly = config
        textOnly.stages = source.flatMap { config.overrides[$0] } ?? config.stages
        textOnly.stages.asr = nil
        let endpoint = try textOnly.route().mt
        let model = LocalModelSetup.selected
        return Self(endpoint: endpoint, model: model)
    }
}

/// OCR and browser text jobs share a bounded queue and a warm translator. Entries
/// never go to a host other than the one selected when the caller submitted them.
actor TextTranslationService {
    static let shared = TextTranslationService()
    private struct Job {
        let id: UUID
        let text: String
        let target: String
        let language: String?
        let model: LocalModelSetup
        let onPartial: ((String) -> Void)?
        let continuation: CheckedContinuation<String, Error>
    }
    private var pending = [Job]()
    private var cancelledIDs = Set<UUID>()
    private var current: UUID?
    private var work: Task<Void,Never>?

    /// Speculatively warms the local translation worker and prompt prefix KV cache when local MLX is selected.
    /// Safe no-op when a remote endpoint is configured for `source`, or when local MT weights are absent.
    nonisolated static func prewarm(source: String? = nil, target: String? = nil) {
        guard let route = try? TextTranslationRoute.selected(source: source),
              route.endpoint == nil else { return }
        let resolvedTarget = (target?.isEmpty == false) ? target : TranslationDirection.primary()
        LocalInferencePool.shared.prewarm(setup: route.model, targetLanguage: resolvedTarget)
    }

    func translateBatch(_ texts: [String], to target: String, source: String? = nil,
                        snapshot: TextTranslationRoute? = nil) async throws -> [String] {
        guard !texts.isEmpty else { return [] }
        guard !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, target.count <= 64, !target.contains(where: \.isNewline),
              texts.allSatisfy({ $0.utf8.count <= 65_536 }) else {
            throw PatterError(l("Invalid text or target language.", "文本或目标语言无效。"))
        }
        try Task.checkCancellation()
        let route = try snapshot ?? TextTranslationRoute.selected(source: source)
        if let endpoint = route.endpoint { return try await endpoint.translateBatch(texts, to: target) }
        if texts.count == 1 {
            var results = [String]()
            results.reserveCapacity(texts.count)
            for item in texts {
                if item.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    results.append(item)
                } else {
                    results.append(try await translate(item, to: target, source: source, snapshot: route))
                }
            }
            return results
        }
        return try await translateLocally(texts, target: target, model: route.model)
    }

    func translate(_ text: String, to target: String, source: String? = nil,
                   from language: String? = nil, snapshot: TextTranslationRoute? = nil,
                   onPartial: ((String) -> Void)? = nil) async throws -> String {
        guard !text.isEmpty, !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, target.count <= 64, !target.contains(where:\.isNewline), text.utf8.count <= 65_536 else { throw PatterError(l("Invalid text or target language.", "文本或目标语言无效。")) }
        try Task.checkCancellation()
        if let written = TranslationTarget(target).chineseOriginal(text, language: language) { return written }
        let route = try snapshot ?? TextTranslationRoute.selected(source: source)
        // An endpoint limits its own parallel requests. The queue below only protects the local model.
        if let endpoint = route.endpoint {
            let blocks = Self.paragraphs(text)
            if blocks.count > 1 {
                return try await endpoint.translateBatch(blocks, to: target, from: language, requiresTranslation: language != nil).joined()
            }
            return try await endpoint.translate(text, to: target, from: language, requiresTranslation: language != nil, queued: true, onPartial: onPartial)
        }
        guard pending.count < 32 else { throw PatterError(l("Translation queue is full.", "翻译队列已满。")) }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if cancelledIDs.remove(id) != nil {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending.append(Job(id:id, text:text, target:target, language:language, model:route.model, onPartial:onPartial, continuation:continuation))
                pump()
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func cancel(_ id:UUID) {
        if let index = pending.firstIndex(where:{ $0.id == id }) {
            pending.remove(at:index).continuation.resume(throwing:CancellationError())
        } else if current == id {
            work?.cancel()
        } else {
            if cancelledIDs.count >= 256 { cancelledIDs.removeAll(keepingCapacity: true) }
            cancelledIDs.insert(id)
        }
    }
    private func pump() {
        guard current == nil else { return }
        guard !pending.isEmpty else { return }
        let job = pending.removeFirst()
        current = job.id
        work = Task {
            do {
                let value = try await translateLocally(
                    [job.text],
                    target: job.target,
                    language: job.language,
                    model: job.model,
                    onPartial: job.onPartial
                )[0]
                try Task.checkCancellation()
                job.continuation.resume(returning:value)
            } catch {
                job.continuation.resume(throwing:error)
            }
            current = nil
            work = nil
            pump()
        }
    }
    /// Yield the shared model slot between micro-batches of long documents so waiting
    /// captions can begin before the remainder of a page or OCR region.
    private func translateLocally(_ texts: [String], target: String, language: String? = nil,
                                  model: LocalModelSetup, onPartial: ((String) -> Void)? = nil) async throws -> [String] {
        try await Self.translateBlocks(texts, target: target, language: language, onPartial: onPartial) { input, partialReply in
            let reply = try await LocalInferencePool.shared.perform(input, owner: nil, setup: model, original: partialReply)
            let source = input.texts ?? [input.text ?? ""], output = reply.translations ?? [reply.translation].compactMap { $0 }
            if !output.isEmpty, output != source {
                UsageLedger.shared.record(provider: "", model: model.translationName, usage: TokenUsage(source: source, output: output))
            }
            return reply
        }
    }

    /// A long document becomes blocks that translate in parallel. Joining them restores every line break.
    static func paragraphs(_ text: String, limit: Int = TranslationBatch.maxCharacters) -> [String] {
        guard text.count > limit else { return [text] }
        var blocks: [String] = [], current = ""
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map({ $0.offset == 0 ? String($0.element) : "\n" + $0.element }) {
            if !current.isEmpty, current.count + line.count > limit { blocks.append(current); current = "" }
            current += line
        }
        if !current.isEmpty { blocks.append(current) }
        return blocks
    }

    // Use the same boundaries for a single selection and a page of OCR blocks.
    // Keep whitespace outside the model and return each translation to its original block.
    static func translateBlocks(_ texts: [String], target: String, language: String? = nil,
                                perform: (LocalInferenceInput) async throws -> InferenceResult) async throws -> [String] {
        try await translateBlocks(texts, target: target, language: language, onPartial: nil) { input, _ in
            try await perform(input)
        }
    }

    static func translateBlocks(_ texts: [String], target: String, language: String? = nil,
                                onPartial: ((String) -> Void)?,
                                perform: (LocalInferenceInput, ((InferenceResult) -> Void)?) async throws -> InferenceResult) async throws -> [String] {
        let destination = TranslationTarget(target)
        var outputs = [String](repeating: "", count: texts.count)
        var tails = outputs
        var segments = [(index: Int, leadingWhitespace: String, source: String)]()
        for (index, text) in texts.enumerated() {
            try Task.checkCancellation()
            if language == nil, let written = destination.chineseOriginal(text) {
                outputs[index] = written
                continue
            }
            var rest = text[...]
            while !rest.isEmpty {
                let whitespace = rest.prefix(while: \.isWhitespace)
                rest = rest[whitespace.endIndex...]
                guard !rest.isEmpty else {
                    tails[index] = String(whitespace)
                    break
                }
                let prefix = rest.prefix(384)
                var end = prefix.endIndex
                if let newline = prefix.firstIndex(where: \.isNewline) {
                    end = newline
                } else if end < rest.endIndex {
                    let latterHalf = prefix.dropFirst(prefix.count / 2)
                    if let boundary = latterHalf.lastIndex(where: { $0.isWhitespace || ".?!。！？".contains($0) }) {
                        end = rest.index(after: boundary)
                    }
                }
                while end > rest.startIndex, rest[rest.index(before: end)].isWhitespace {
                    end = rest.index(before: end)
                }
                segments.append((index, String(whitespace), String(rest[..<end])))
                rest = rest[end...]
            }
        }

        let streamInteractive = (texts.count == 1 && onPartial != nil)
        var cursor = 0
        while cursor < segments.count {
            try Task.checkCancellation()
            var end = cursor + 1
            // When streaming interactive text to the user, decode segment 0 immediately with Token-1
            // partials rather than waiting for an entire 8-paragraph batch to complete before showing text.
            if !(streamInteractive && cursor == 0) {
                var bytes = segments[cursor].source.utf8.count
                while end < segments.count && end - cursor < 8 {
                    bytes += segments[end].source.utf8.count
                    if bytes > 32_768 { break }
                    end += 1
                }
            }
            let slice = segments[cursor..<end]
            var input = slice.count == 1
                ? LocalInferenceInput(targetLanguage: target, text: segments[cursor].source)
                : LocalInferenceInput(targetLanguage: target, texts: slice.map(\.source))
            if let language { input.sourceLanguage = language; input.requiresTranslation = true }
            let partialBridge: ((InferenceResult) -> Void)?
            if streamInteractive, slice.count == 1, let onPartial {
                let prefixOutput = outputs[0] + segments[cursor].leadingWhitespace
                let tailSuffix = (end == segments.count) ? tails[0] : ""
                partialBridge = { reply in
                    guard reply.stage == "partial",
                          let partial = reply.translation,
                          !partial.isEmpty else { return }
                    onPartial(prefixOutput + partial + tailSuffix)
                }
            } else {
                partialBridge = nil
            }
            let reply = try await perform(input, partialBridge)
            try Task.checkCancellation()
            if let error = reply.translationError { throw PatterError(error) }
            let results = slice.count == 1 ? (reply.translation ?? reply.text).map { [$0] } : reply.translations
            guard let results, results.count == slice.count,
                  results.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw PatterError(l("Missing translation.", "缺少译文。"))
            }
            for (segment, translated) in zip(slice, results) {
                outputs[segment.index] += segment.leadingWhitespace + translated
            }
            if streamInteractive, end < segments.count, let onPartial {
                onPartial(outputs[0])
            }
            cursor = end
        }
        for index in outputs.indices { outputs[index] += tails[index] }
        return outputs
    }
}
