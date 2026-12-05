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
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var stopped = false

    init(asr: URL, mt: URL?, route: InferenceRoute, diarizer: URL? = nil,
         executable: URL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/patter-mlx-worker"),
         pool: LocalInferencePool = .shared) {
        self.route = route
        self.pool = pool
        model = LocalModelSetup(asr: asr, mt: mt, diarizer: diarizer, executable: executable,
                                vad: ModelLibrary.selectedVAD(in: asr.deletingLastPathComponent()))
    }
    func run(samples: [Float], target: String?, sourceID: String? = nil, cacheScope:String? = nil, isDraft:Bool = false, route override: InferenceRoute? = nil,
             original: ((InferenceResult) -> Void)? = nil, completion: @escaping (Result<InferenceResult, Error>) -> Void) {
        let selected = override ?? route
        let understood = UserDefaults.standard.stringArray(forKey:"understoodLanguages") ?? []
        lock.withLock {
            guard !stopped else { completion(.failure(CancellationError())); return }
            task = Task {
                do {
                    var result: InferenceResult
                    if let remote = selected.asr {
                        result = try await remote.transcribe(samples, sourceID:sourceID)
                    } else {
                        let combined = selected.mt == nil
                        let input = LocalInferenceInput(pcm16Base64: InferencePCM.encode(samples).base64EncodedString(),
                            targetLanguage: combined ? target : nil, sourceID: sourceID, cacheScope: cacheScope,
                            isDraft: isDraft, skipLanguages: understood)
                        result = try await pool.perform(input, owner: owner, setup: model, original: combined ? original : nil)
                        if combined {
                            try Task.checkCancellation()
                            completion(.success(result))
                            return
                        }
                    }
                    try Task.checkCancellation()
                    if let text = result.text, !text.isEmpty, let target, Self.shouldSkip(result, target:target, understood:understood) {
                        result.displayUnderstood(in: TranslationTarget(target))
                    } else if let text = result.text, !text.isEmpty, let target {
                        original?(result)
                        do {
                            if var turns = result.speakerTurns, !turns.isEmpty {
                                defer {
                                    result.speakerTurns = turns
                                    if turns.contains(where: { $0.translation != nil }) {
                                        result.translation = turns.map { $0.translation ?? $0.text }.joined(separator: "\n")
                                    }
                                }
                                let destination = TranslationTarget(target)
                                for index in turns.indices where !turns[index].text.isEmpty {
                                    try Task.checkCancellation()
                                    let turn = turns[index]
                                    if let translation = turn.translation {
                                        turns[index].translation = destination.display(translation)
                                        continue
                                    }
                                    let speech = InferenceResult(id: result.id, text: turn.text,
                                                                 language: turn.language, languages: turn.languages)
                                    if Self.shouldSkip(speech, target: target, understood: understood) {
                                        turns[index].displayUnderstood(in: destination)
                                    } else {
                                        turns[index].translation = try await translate(turn.text, to:target, speech:speech,
                                                                                     understood:understood, endpoint:selected.mt)
                                    }
                                }
                            } else {
                                result.translation = try await translate(text, to:target, speech:result,
                                                                         understood:understood, endpoint:selected.mt)
                            }
                        } catch { result.translationError = error.localizedDescription }
                    }
                    try Task.checkCancellation()
                    completion(.success(result))
                } catch { completion(.failure(error)) }
            }
        }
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
        let english = Locale(identifier: "en")
        let value = TranslationTarget(value).modelLanguage
        let parts = value.split(separator: "-")
        let base = parts.first.map(String.init) ?? value
        if base.count <= 3 { return (english.localizedString(forLanguageCode: base) ?? base).lowercased() }
        return value.lowercased()
    }

    static func sameLanguage(_ target: String, _ detected: String?, _ text: String) -> Bool {
        guard text.count >= 12 else { return false }
        let destination = languageName(target)
        if let detected, languageName(detected) != destination { return false }
        // A third-party endpoint may return text alone. Without per-language
        // metadata, keep mixed scripts eligible for translation.
        let latin = text.range(of: #"\p{Latin}{2,}"#, options: .regularExpression) != nil
        let nonLatin = text.range(of: #"[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}\p{Cyrillic}\p{Arabic}]"#, options: .regularExpression) != nil
        if latin && nonLatin { return false }
        let detector = NLLanguageRecognizer()
        detector.processString(text)
        guard let best = detector.languageHypotheses(withMaximum: 1).first, best.value >= 0.90 else { return false }
        return languageName(best.key.rawValue) == destination
    }

    static func shouldSkip(_ result: InferenceResult, target: String, understood: [String]) -> Bool {
        if hasUnfamiliarSpeech(result, target: target, understood: understood) { return false }
        if let text = result.text,
           TranslationTarget(target).chineseOriginal(text, language: result.language, observed: result.languages ?? []) != nil { return true }
        let allowed = Set((understood + [target]).map(languageName))
        if let languages = result.languages, !languages.isEmpty {
            let observed = Set(languages.map(languageName))
            guard observed.isSubset(of: allowed) else { return false }
            if observed.count > 1 { return true }
            return observed.contains { sameLanguage($0, result.language, result.text ?? "") }
        }
        return allowed.contains { sameLanguage($0, result.language, result.text ?? "") }
    }

    static func hasUnfamiliarSpeech(_ result: InferenceResult, target: String, understood: [String]) -> Bool {
        let observed = (result.languages ?? []) + (result.language.map { [$0] } ?? [])
        let known = Set((understood + [target]).map(languageName))
        return observed.contains { !known.contains(languageName($0)) }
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
    /// Yield the shared model slot between blocks of long documents so waiting
    /// captions can begin before the remainder of a page or OCR region.
    private func translateLocally(_ job: Job) async throws -> String {
        var rest = job.text[...]
        var output = ""
        while !rest.isEmpty {
            let whitespace = rest.prefix(while: \.isWhitespace)
            output += whitespace
            rest = rest[whitespace.endIndex...]
            guard !rest.isEmpty else { break }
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
            let source = String(rest[..<end])
            try Task.checkCancellation()
            let reply = try await LocalInferencePool.shared.perform(.init(targetLanguage: job.target, text: source), owner: nil, setup: job.model)
            if let error = reply.translationError { throw PatterError(error) }
            guard let result = reply.translation ?? reply.text else { throw PatterError(l("Missing translation.", "缺少译文。")) }
            output += result
            rest = rest[end...]
        }
        return output
    }

}
