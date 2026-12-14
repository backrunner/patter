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
                                voiceprint: ModelLibrary.selectedVoiceprint(in: root))
    }
    func run(samples: [Float], target: String?, alternateTarget: String? = nil, nativeLanguage: String? = nil, allowNativeCaptions: Bool? = nil,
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
                        let input = LocalInferenceInput(
                            pcm16Base64: InferencePCM.encode(samples).base64EncodedString(),
                            targetLanguage: combined ? target : nil,
                            alternateTargetLanguage: combined ? validAlternate : nil,
                            nativeLanguage: (effectiveNative.isEmpty || nativeCoveredByBidirectional) ? nil : effectiveNative,
                            allowNativeCaptions: effectiveAllowNative,
                            sourceID: sourceID,
                            cacheScope: cacheScope,
                            isDraft: isDraft,
                            skipLanguages: understood,
                            cohere: usesCohere ? .preferences() : nil
                        )
                        result = try await pool.perform(input, owner: owner, setup: model, original: combined ? original : nil)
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
                                                                                         understood: effectiveUnderstood, endpoint: selected.mt)
                                        }
                                    }
                                } else {
                                    let resolvedTarget = Self.resolveTarget(for: result, target: target, alternateTarget: validAlternate)
                                    result.translation = try await translate(text, to: resolvedTarget, speech: result,
                                                                             understood: effectiveUnderstood, endpoint: selected.mt)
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
    private func translate(_ text:String, to target:String, speech:InferenceResult, understood:[String], endpoint:RemoteEndpoint?) async throws -> String? {
        let required = Self.hasUnfamiliarSpeech(speech, target: target, understood: understood)
        if let endpoint { return try await endpoint.translate(text, to:target, requiresTranslation: required) }
        let response = try await pool.perform(.init(targetLanguage: target, text: text, sourceLanguage: speech.language,
                                                    requiresTranslation: required), owner: owner, setup: model)
        if let error = response.translationError { throw PatterError(error) }
        return response.translation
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
        let endpoint: RemoteEndpoint?
        let model: LocalModelSetup
        let continuation: CheckedContinuation<String, Error>
    }
    private var pending = [Job]()
    private var current: UUID?
    private var work: Task<Void,Never>?

    func translateBatch(_ texts: [String], to target: String, source: String? = nil,
                        snapshot: TextTranslationRoute? = nil) async throws -> [String] {
        guard !texts.isEmpty else { return [] }
        guard !target.isEmpty, target.count <= 64, !target.contains(where: \.isNewline),
              texts.allSatisfy({ $0.utf8.count <= 65_536 }) else {
            throw PatterError(l("Invalid text or target language.", "文本或目标语言无效。"))
        }
        try Task.checkCancellation()
        let route = try snapshot ?? TextTranslationRoute.selected(source: source)
        if route.endpoint != nil || texts.count == 1 {
            var results = [String]()
            results.reserveCapacity(texts.count)
            for item in texts {
                if item.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    results.append("")
                } else {
                    results.append(try await translate(item, to: target, source: source, snapshot: route))
                }
            }
            return results
        }
        let targetSpec = TranslationTarget(target)
        var outputs = [String](repeating: "", count: texts.count)
        var pendingIndices = [Int]()
        var pendingTexts = [String]()
        for (idx, item) in texts.enumerated() {
            if item.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            if let written = targetSpec.chineseOriginal(item) {
                outputs[idx] = written
            } else {
                pendingIndices.append(idx)
                pendingTexts.append(item)
            }
        }
        // Submit in micro-batches (<= 8 blocks and <= 32 KiB per worker request) so live captions
        // can still interleave while Hy-MT3 / Qwen3 decode runs in parallel on GPU.
        var cursor = 0
        while cursor < pendingTexts.count {
            try Task.checkCancellation()
            var end = cursor + 1
            var batchBytes = pendingTexts[cursor].utf8.count
            while end < pendingTexts.count && (end - cursor) < 8 {
                let nextBytes = pendingTexts[end].utf8.count
                if batchBytes + nextBytes > 32_768 { break }
                batchBytes += nextBytes
                end += 1
            }
            let slice = Array(pendingTexts[cursor..<end])
            let reply = try await LocalInferencePool.shared.perform(
                .init(targetLanguage: target, texts: slice),
                owner: nil,
                setup: route.model
            )
            if let error = reply.translationError { throw PatterError(error) }
            guard let batch = reply.translations, batch.count == slice.count else {
                throw PatterError(l("Missing translation.", "缺少译文。"))
            }
            for offset in 0..<slice.count {
                outputs[pendingIndices[cursor + offset]] = batch[offset]
            }
            cursor = end
        }
        return outputs
    }

    func translate(_ text: String, to target: String, source: String? = nil,
                   snapshot: TextTranslationRoute? = nil) async throws -> String {
        guard !text.isEmpty, !target.isEmpty, target.count <= 64, !target.contains(where:\.isNewline), text.utf8.count <= 65_536 else { throw PatterError(l("Invalid text or target language.", "文本或目标语言无效。")) }
        try Task.checkCancellation()
        if let written = TranslationTarget(target).chineseOriginal(text) { return written }
        guard pending.count < 32 else { throw PatterError(l("Translation queue is full.", "翻译队列已满。")) }
        let route = try snapshot ?? TextTranslationRoute.selected(source: source)
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending.append(Job(id:id, text:text, target:target, endpoint:route.endpoint, model:route.model, continuation:continuation))
                pump()
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func cancel(_ id:UUID) {
        if let index = pending.firstIndex(where:{ $0.id == id }) {
            pending.remove(at:index).continuation.resume(throwing:CancellationError())
        } else if current == id {
            work?.cancel()
        }
    }
    private func pump() {
        guard current == nil else { return }
        guard !pending.isEmpty else { return }
        let job = pending.removeFirst()
        current = job.id
        work = Task {
            do {
                let value: String
                if let endpoint = job.endpoint { value = try await endpoint.translate(job.text, to:job.target) }
                else {
                    value = try await translateLocally(job)
                }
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
    private func translateLocally(_ job: Job) async throws -> String {
        var rest = job.text[...]
        var segments = [(leadingWhitespace: String, source: String)]()
        var trailingWhitespace = ""
        while !rest.isEmpty {
            let whitespace = rest.prefix(while: \.isWhitespace)
            rest = rest[whitespace.endIndex...]
            guard !rest.isEmpty else {
                trailingWhitespace = String(whitespace)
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
            segments.append((String(whitespace), String(rest[..<end])))
            rest = rest[end...]
        }
        guard !segments.isEmpty else { return trailingWhitespace }
        var output = ""
        var cursor = 0
        while cursor < segments.count {
            try Task.checkCancellation()
            let end = min(cursor + 8, segments.count)
            let slice = segments[cursor..<end]
            if slice.count == 1, let only = slice.first {
                let reply = try await LocalInferencePool.shared.perform(.init(targetLanguage: job.target, text: only.source), owner: nil, setup: job.model)
                if let error = reply.translationError { throw PatterError(error) }
                guard let result = reply.translation ?? reply.text else { throw PatterError(l("Missing translation.", "缺少译文。")) }
                output += only.leadingWhitespace + result
            } else {
                let sources = slice.map(\.source)
                let reply = try await LocalInferencePool.shared.perform(.init(targetLanguage: job.target, texts: sources), owner: nil, setup: job.model)
                if let error = reply.translationError { throw PatterError(error) }
                guard let results = reply.translations, results.count == sources.count else {
                    throw PatterError(l("Missing translation.", "缺少译文。"))
                }
                for (segment, translated) in zip(slice, results) {
                    output += segment.leadingWhitespace + translated
                }
            }
            cursor = end
        }
        return output + trailingWhitespace
    }

}
