import Darwin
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

/// Engine-versioned LRU cache of translated paragraphs and sentence groups.
/// Keeps unchanged portions of long texts instant across incremental edits without
/// ever serving translations from a replaced local model or rotated remote endpoint.
final class TextSegmentCache: @unchecked Sendable {
    struct LocalVersion: Hashable, Sendable {
        let path: String
        let device: Int32
        let inode: UInt64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init?(directory: URL) {
            var info = stat()
            let standardized = directory.resolvingSymlinksInPath().standardizedFileURL.path
            guard stat(standardized, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            path = standardized
            device = info.st_dev
            inode = info.st_ino
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    enum Engine: Hashable, Sendable {
        case local(LocalVersion)
        case remote(id: UUID, baseURL: URL, model: String, pin: String?, credentialFingerprint: Data)

        init?(route: TextTranslationRoute) {
            if let endpoint = route.endpoint {
                let p = endpoint.profile
                self = .remote(id: p.id, baseURL: p.baseURL, model: p.mtModel, pin: p.pin,
                               credentialFingerprint: endpoint.credentialFingerprint)
            } else if let directory = route.model.mt, let version = LocalVersion(directory: directory) {
                self = .local(version)
            } else {
                return nil
            }
        }
    }

    private struct Key: Hashable {
        let engine: Engine
        let target: String
        let sourceLanguage: String
        let text: String
    }

    private struct Entry {
        var value: String
        var stamp: UInt64
        let cost: Int
    }

    private let maxEntries: Int
    private let maxBytes: Int
    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]
    private var byStamp: [UInt64: Key] = [:]
    private var headStamp: UInt64 = 0
    private var nextStamp: UInt64 = 0
    private var usedBytes = 0

    init(maxEntries: Int = 2_048, maxBytes: Int = 2 * 1024 * 1024) {
        self.maxEntries = maxEntries
        self.maxBytes = maxBytes
    }

    private func makeKey(text: String, target: String, sourceLanguage: String?, engine: Engine) -> Key {
        Key(
            engine: engine,
            target: target.trimmingCharacters(in: .whitespacesAndNewlines),
            sourceLanguage: sourceLanguage?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "",
            text: text
        )
    }

    func contains(_ text: String, target: String, sourceLanguage: String? = nil, engine: Engine) -> Bool {
        let key = makeKey(text: text, target: target, sourceLanguage: sourceLanguage, engine: engine)
        return lock.withLock { entries[key] != nil }
    }

    func lookup(_ text: String, target: String, sourceLanguage: String? = nil, engine: Engine) -> String? {
        let key = makeKey(text: text, target: target, sourceLanguage: sourceLanguage, engine: engine)
        return lock.withLock {
            guard var entry = entries[key] else { return nil }
            byStamp.removeValue(forKey: entry.stamp)
            nextStamp &+= 1
            entry.stamp = nextStamp
            entries[key] = entry
            byStamp[nextStamp] = key
            return entry.value
        }
    }

    func store(_ value: String, for text: String, target: String, sourceLanguage: String? = nil, engine: Engine) {
        guard !text.isEmpty,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              maxEntries > 0 else { return }
        let cost = text.utf8.count + value.utf8.count
        guard cost <= maxBytes, cost <= 262_144 else { return }
        let key = makeKey(text: text, target: target, sourceLanguage: sourceLanguage, engine: engine)
        lock.withLock {
            if let existing = entries.removeValue(forKey: key) {
                byStamp.removeValue(forKey: existing.stamp)
                usedBytes -= existing.cost
            }
            while (entries.count >= maxEntries || usedBytes + cost > maxBytes) && !entries.isEmpty {
                while headStamp <= nextStamp && byStamp[headStamp] == nil {
                    headStamp &+= 1
                }
                guard let victimKey = byStamp.removeValue(forKey: headStamp) else { break }
                headStamp &+= 1
                if let victim = entries.removeValue(forKey: victimKey) {
                    usedBytes -= victim.cost
                }
            }
            nextStamp &+= 1
            entries[key] = Entry(value: value, stamp: nextStamp, cost: cost)
            byStamp[nextStamp] = key
            usedBytes += cost
        }
    }

    func clear() {
        lock.withLock {
            entries.removeAll()
            byStamp.removeAll()
            headStamp = 0
            nextStamp = 0
            usedBytes = 0
        }
    }
}

/// OCR and browser text jobs share a bounded queue and a warm translator. Entries
/// never go to a host other than the one selected when the caller submitted them.
actor TextTranslationService {
    static let shared = TextTranslationService()

    struct TextSegment: Equatable, Sendable {
        let leadingWhitespace: String
        let source: String
        var intraParagraph = false
    }

    private struct Job {
        let id: UUID
        let text: String
        let target: String
        let language: String?
        let model: LocalModelSetup
        let engine: TextSegmentCache.Engine?
        let onPartial: ((String) -> Void)?
        let continuation: CheckedContinuation<String, Error>
    }
    private let segmentCache = TextSegmentCache()
    private var pending = [Job]()
    private var cancelledIDs = Set<UUID>()
    private var current: UUID?
    private var work: Task<Void,Never>?

    nonisolated func clearCache() {
        segmentCache.clear()
    }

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
        return try await translateLocally(texts, target: target, model: route.model, engine: .init(route: route))
    }

    func translate(_ text: String, to target: String, source: String? = nil,
                   from language: String? = nil, snapshot: TextTranslationRoute? = nil,
                   onPartial: ((String) -> Void)? = nil) async throws -> String {
        guard !text.isEmpty, !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, target.count <= 64, !target.contains(where:\.isNewline), text.utf8.count <= 65_536 else { throw PatterError(l("Invalid text or target language.", "文本或目标语言无效。")) }
        try Task.checkCancellation()
        if let written = TranslationTarget(target).chineseOriginal(text, language: language) { return written }
        let route = try snapshot ?? TextTranslationRoute.selected(source: source)
        let engine = TextSegmentCache.Engine(route: route)
        // An endpoint limits its own parallel requests. The queue below only protects the local model.
        if let endpoint = route.endpoint {
            return try await translateRemote(
                text,
                endpoint: endpoint,
                target: target,
                language: language,
                engine: engine,
                onPartial: onPartial
            )
        }
        guard pending.count < 32 else { throw PatterError(l("Translation queue is full.", "翻译队列已满。")) }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if cancelledIDs.remove(id) != nil {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending.append(Job(id:id, text:text, target:target, language:language, model:route.model, engine:engine, onPartial:onPartial, continuation:continuation))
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
                    engine: job.engine,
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
                                  model: LocalModelSetup, engine: TextSegmentCache.Engine? = nil,
                                  onPartial: ((String) -> Void)? = nil) async throws -> [String] {
        try await Self.translateBlocks(
            texts,
            target: target,
            language: language,
            onPartial: onPartial,
            cache: segmentCache,
            engine: engine
        ) { input, partialReply in
            let reply = try await LocalInferencePool.shared.perform(input, owner: nil, setup: model, original: partialReply)
            let source = input.texts ?? [input.text ?? ""], output = reply.translations ?? [reply.translation].compactMap { $0 }
            if !output.isEmpty, output != source {
                UsageLedger.shared.record(provider: "", model: model.translationName, usage: TokenUsage(source: source, output: output))
            }
            return reply
        }
    }

    private func translateRemote(_ text: String, endpoint: RemoteEndpoint, target: String,
                                 language: String?, engine: TextSegmentCache.Engine?,
                                 onPartial: ((String) -> Void)?) async throws -> String {
        let isPairedMac = endpoint.profile.pin != nil
        if !isPairedMac && text.count <= 800 {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !trimmed.contains(where: \.isNewline) {
                if let engine, let hit = segmentCache.lookup(trimmed, target: target, sourceLanguage: language, engine: engine) {
                    return Self.keepingOuterWhitespace(of: text, hit)
                }
                let reply = try await endpoint.translate(
                    text, to: target, from: language, requiresTranslation: language != nil, queued: true, onPartial: onPartial
                )
                if let engine {
                    let clean = reply.trimmingCharacters(in: .whitespacesAndNewlines)
                    segmentCache.store(clean, for: trimmed, target: target, sourceLanguage: language, engine: engine)
                }
                return reply
            }
            let hasCachedPart: Bool = {
                guard let engine else { return false }
                let probe = Self.splitTextSegments(text, maxChunkCharacters: 800)
                return probe.segments.contains {
                    segmentCache.contains($0.source, target: target, sourceLanguage: language, engine: engine)
                }
            }()
            if !hasCachedPart {
                return try await endpoint.translate(
                    text, to: target, from: language, requiresTranslation: language != nil, queued: true, onPartial: onPartial
                )
            }
        }
        return try await Self.translateRemoteSegmented(
            text,
            endpoint: endpoint,
            target: target,
            language: language,
            cache: segmentCache,
            engine: engine,
            maxChunkCharacters: isPairedMac ? 384 : 1_500,
            onPartial: onPartial
        )
    }

    private static func keepingOuterWhitespace(of source: String, _ translation: String) -> String {
        let leading = source.prefix(while: \.isWhitespace)
        let trailing = source.reversed().prefix(while: \.isWhitespace).reversed()
        return leading + translation.trimmingCharacters(in: .whitespacesAndNewlines) + String(trailing)
    }

    private static func translateRemoteSegmented(
        _ text: String,
        endpoint: RemoteEndpoint,
        target: String,
        language: String?,
        cache: TextSegmentCache?,
        engine: TextSegmentCache.Engine?,
        maxChunkCharacters: Int,
        onPartial: ((String) -> Void)?
    ) async throws -> String {
        let destination = TranslationTarget(target)
        let checkCached: (String) -> Bool = { candidate in
            guard let cache, let engine else { return false }
            return cache.contains(candidate, target: target, sourceLanguage: language, engine: engine)
        }
        let split = splitTextSegments(text, maxChunkCharacters: maxChunkCharacters, isCached: checkCached)
        let segments = split.segments
        guard !segments.isEmpty else { return split.tail }

        var resolved = [String?](repeating: nil, count: segments.count)
        var pending = [Int]()
        var firstPendingBySource = [String: Int]()
        var duplicateFollowers = [Int: [Int]]()

        for idx in segments.indices {
            let src = segments[idx].source
            if language == nil, let written = destination.chineseOriginal(src) {
                resolved[idx] = written
            } else if let cache, let engine,
                      let hit = cache.lookup(src, target: target, sourceLanguage: language, engine: engine) {
                resolved[idx] = hit
            } else if let primary = firstPendingBySource[src] {
                duplicateFollowers[primary, default: []].append(idx)
            } else {
                firstPendingBySource[src] = idx
                pending.append(idx)
            }
        }

        if pending.count == 1 {
            let activeIdx = pending[0]
            let activeSeg = segments[activeIdx]
            let partialHandler: ((String) -> Void)?
            if let onPartial {
                let context = makeStreamingSpliceContext(segments: segments, resolved: resolved, tail: split.tail, activeIndex: activeIdx)
                partialHandler = { partial in
                    let trimmedPartial = partial.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmedPartial.isEmpty else { return }
                    onPartial(context.splice(trimmedPartial))
                }
            } else {
                partialHandler = nil
            }
            let translated = try await endpoint.translate(
                activeSeg.source,
                to: target,
                from: language,
                requiresTranslation: language != nil,
                queued: true,
                onPartial: partialHandler
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            resolved[activeIdx] = translated
            for dup in duplicateFollowers[activeIdx] ?? [] { resolved[dup] = translated }
            if let cache, let engine {
                cache.store(translated, for: activeSeg.source, target: target, sourceLanguage: language, engine: engine)
            }
        } else if !pending.isEmpty {
            let results = try await endpoint.translateBatch(
                pending.map { segments[$0].source },
                to: target,
                from: language,
                requiresTranslation: language != nil
            )
            guard results.count == pending.count,
                  results.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw PatterError(l("Missing translation.", "缺少译文。"))
            }
            for (segIdx, rawTranslated) in zip(pending, results) {
                let cleaned = rawTranslated.trimmingCharacters(in: .whitespacesAndNewlines)
                resolved[segIdx] = cleaned
                for dup in duplicateFollowers[segIdx] ?? [] { resolved[dup] = cleaned }
                if let cache, let engine {
                    cache.store(cleaned, for: segments[segIdx].source, target: target, sourceLanguage: language, engine: engine)
                }
            }
        }

        var output = ""
        for (idx, seg) in segments.enumerated() {
            let piece = resolved[idx] ?? ""
            output += joinSeparator(previous: output, whitespace: seg.leadingWhitespace, next: piece, intraParagraph: seg.intraParagraph)
            output += piece
        }
        output += split.tail
        return output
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

    private struct SentencePiece {
        let interWhitespace: Range<String.Index>
        let text: Range<String.Index>
        let interWhitespaceCount: Int
        let textCount: Int
    }

    private static let unambiguousClosingWrappers = CharacterSet(charactersIn: "”’）)]】》」』")
    private static let asciiQuoteWrappers = CharacterSet(charactersIn: "\"'")
    private static let sentenceTerminalPunctuation = CharacterSet(charactersIn: ".?!。！？…")

    /// Splits `text` along paragraph/line breaks first, keeping normal paragraphs intact for full coreference
    /// and context. Oversized paragraphs (> `maxChunkCharacters`) are split strictly on sentence boundaries
    /// (with clause/word fallback for run-on sentences) and grouped via cache-aware balanced dynamic programming
    /// so middle edits neither split sentences in half nor shift downstream chunk boundaries.
    static func splitTextSegments(
        _ text: String,
        maxChunkCharacters: Int = 384,
        isCached: (String) -> Bool = { _ in false }
    ) -> (segments: [TextSegment], tail: String) {
        let limit = max(1, maxChunkCharacters)
        var segments = [TextSegment]()
        var rest = text[...]
        var tail = ""
        while !rest.isEmpty {
            let whitespace = rest.prefix(while: \.isWhitespace)
            rest = rest[whitespace.endIndex...]
            guard !rest.isEmpty else {
                tail = String(whitespace)
                break
            }
            let lineEnd = rest.firstIndex(where: \.isNewline) ?? rest.endIndex
            var trimmedEnd = lineEnd
            while trimmedEnd > rest.startIndex, rest[rest.index(before: trimmedEnd)].isWhitespace {
                trimmedEnd = rest.index(before: trimmedEnd)
            }
            guard trimmedEnd > rest.startIndex else {
                let next = lineEnd < rest.endIndex ? rest.index(after: lineEnd) : rest.endIndex
                rest = rest[next...]
                continue
            }
            let line = rest[..<trimmedEnd]
            rest = rest[trimmedEnd...]
            if line.count <= limit {
                segments.append(TextSegment(leadingWhitespace: String(whitespace), source: String(line), intraParagraph: false))
            } else {
                segments.append(contentsOf: splitLongParagraph(
                    String(line),
                    paragraphLeadingWhitespace: String(whitespace),
                    maxChunkCharacters: limit,
                    isCached: isCached
                ))
            }
        }
        return (segments, tail)
    }

    private static func splitLongParagraph(
        _ line: String,
        paragraphLeadingWhitespace: String,
        maxChunkCharacters: Int,
        isCached: (String) -> Bool
    ) -> [TextSegment] {
        let pieces = atomicSentencePieces(in: line, maxChunkCharacters: maxChunkCharacters)
        let m = pieces.count
        guard m > 0 else { return [] }
        if m == 1 {
            return [TextSegment(leadingWhitespace: paragraphLeadingWhitespace, source: String(line[pieces[0].text]), intraParagraph: false)]
        }

        var bestCost = [Int](repeating: Int.max / 4, count: m + 1)
        var nextCut = [Int](repeating: m, count: m)
        bestCost[m] = 0

        for i in stride(from: m - 1, through: 0, by: -1) {
            var spanChars = 0
            for j in i..<m {
                if j == i {
                    spanChars = pieces[i].textCount
                } else {
                    spanChars += pieces[j].interWhitespaceCount + pieces[j].textCount
                }
                if j > i && spanChars > maxChunkCharacters { break }
                let candidate = String(line[pieces[i].text.lowerBound..<pieces[j].text.upperBound])
                let edgeCost: Int
                if isCached(candidate) {
                    edgeCost = 1
                } else {
                    let deficit = max(0, maxChunkCharacters - spanChars)
                    edgeCost = 100_000 + spanChars * 10 + (deficit * deficit) / 50
                }
                let total = edgeCost + bestCost[j + 1]
                if total < bestCost[i] {
                    bestCost[i] = total
                    nextCut[i] = j + 1
                }
            }
        }

        var grouped = [TextSegment]()
        var idx = 0
        while idx < m {
            let end = nextCut[idx]
            let leadingWS = idx == 0 ? paragraphLeadingWhitespace : String(line[pieces[idx].interWhitespace])
            let groupText = String(line[pieces[idx].text.lowerBound..<pieces[end - 1].text.upperBound])
            grouped.append(TextSegment(leadingWhitespace: leadingWS, source: groupText, intraParagraph: idx > 0))
            idx = end
        }
        return grouped
    }

    private static func atomicSentencePieces(in line: String, maxChunkCharacters: Int) -> [SentencePiece] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = line
        let ranges = tokenizer.tokens(for: line.startIndex..<line.endIndex)
        var pieces = [SentencePiece]()
        if ranges.isEmpty {
            appendOversizedSpan(in: line, initialWhitespace: line.startIndex..<line.startIndex,
                                body: line.startIndex..<line.endIndex, maxChunkCharacters: maxChunkCharacters, into: &pieces)
            return pieces
        }

        var spanStart = line.startIndex
        for idx in ranges.indices {
            let rawEnd = idx + 1 < ranges.count ? ranges[idx + 1].lowerBound : line.endIndex
            var adjustedEnd = max(spanStart, rawEnd)
            while adjustedEnd < line.endIndex {
                let scalars = line[adjustedEnd].unicodeScalars
                if scalars.allSatisfy({ unambiguousClosingWrappers.contains($0) }) {
                    adjustedEnd = line.index(after: adjustedEnd)
                } else if scalars.allSatisfy({ asciiQuoteWrappers.contains($0) }),
                          adjustedEnd > spanStart,
                          line[line.index(before: adjustedEnd)].unicodeScalars.allSatisfy({ sentenceTerminalPunctuation.contains($0) }) {
                    adjustedEnd = line.index(after: adjustedEnd)
                } else {
                    break
                }
            }
            spanStart = appendSpan(in: line, from: spanStart, to: adjustedEnd,
                                   maxChunkCharacters: maxChunkCharacters, into: &pieces)
        }
        if spanStart < line.endIndex {
            _ = appendSpan(in: line, from: spanStart, to: line.endIndex,
                           maxChunkCharacters: maxChunkCharacters, into: &pieces)
        }
        return pieces
    }

    private static func appendSpan(
        in line: String,
        from start: String.Index,
        to end: String.Index,
        maxChunkCharacters: Int,
        into pieces: inout [SentencePiece]
    ) -> String.Index {
        guard start < end else { return start }
        let raw = line[start..<end]
        let ws = raw.prefix(while: \.isWhitespace)
        var bodyEnd = end
        while bodyEnd > ws.endIndex, line[line.index(before: bodyEnd)].isWhitespace {
            bodyEnd = line.index(before: bodyEnd)
        }
        guard bodyEnd > ws.endIndex else { return start }
        let wsRange = start..<ws.endIndex
        let bodyRange = ws.endIndex..<bodyEnd
        let probe = line[bodyRange].prefix(maxChunkCharacters)
        if probe.endIndex == bodyEnd {
            let wsCount = line.distance(from: wsRange.lowerBound, to: wsRange.upperBound)
            pieces.append(SentencePiece(interWhitespace: wsRange, text: bodyRange,
                                        interWhitespaceCount: wsCount, textCount: probe.count))
        } else {
            appendOversizedSpan(in: line, initialWhitespace: wsRange, body: bodyRange,
                                maxChunkCharacters: maxChunkCharacters, into: &pieces)
        }
        return bodyEnd
    }

    private static func appendOversizedSpan(
        in line: String,
        initialWhitespace: Range<String.Index>,
        body: Range<String.Index>,
        maxChunkCharacters: Int,
        into pieces: inout [SentencePiece]
    ) {
        var wsStart = initialWhitespace.lowerBound
        var cursor = body.lowerBound
        let allClosers = unambiguousClosingWrappers.union(asciiQuoteWrappers)

        func afterPunctuation(in window: Substring, at index: String.Index) -> String.Index {
            var next = window.index(after: index)
            while next < window.endIndex, window[next].unicodeScalars.allSatisfy({ allClosers.contains($0) }) {
                next = window.index(after: next)
            }
            return next
        }

        while cursor < body.upperBound {
            while cursor < body.upperBound, line[cursor].isWhitespace {
                cursor = line.index(after: cursor)
            }
            let wsRange = wsStart..<cursor
            guard cursor < body.upperBound else { break }

            let rem = line[cursor..<body.upperBound]
            let window = rem.prefix(maxChunkCharacters)
            if window.endIndex == body.upperBound {
                let wsCount = line.distance(from: wsRange.lowerBound, to: wsRange.upperBound)
                pieces.append(SentencePiece(interWhitespace: wsRange, text: cursor..<body.upperBound,
                                            interWhitespaceCount: wsCount, textCount: window.count))
                break
            }

            let winCount = window.count
            let half = window.dropFirst(winCount / 2)
            let cutEnd: String.Index
            if let major = half.lastIndex(where: { ";；:：—…".contains($0) }) {
                cutEnd = afterPunctuation(in: window, at: major)
            } else if let minor = half.lastIndex(where: { ",，、".contains($0) }) {
                cutEnd = afterPunctuation(in: window, at: minor)
            } else if let term = half.lastIndex(where: { ".?!。！？".contains($0) }) {
                cutEnd = afterPunctuation(in: window, at: term)
            } else if let space = half.lastIndex(where: \.isWhitespace) {
                cutEnd = space
            } else {
                cutEnd = window.endIndex
            }

            var pieceEnd = cutEnd
            while pieceEnd > cursor, line[line.index(before: pieceEnd)].isWhitespace {
                pieceEnd = line.index(before: pieceEnd)
            }
            if pieceEnd == cursor { pieceEnd = window.endIndex }

            let wsCount = line.distance(from: wsRange.lowerBound, to: wsRange.upperBound)
            let pieceCount = line.distance(from: cursor, to: pieceEnd)
            pieces.append(SentencePiece(interWhitespace: wsRange, text: cursor..<pieceEnd,
                                        interWhitespaceCount: wsCount, textCount: pieceCount))
            wsStart = pieceEnd
            cursor = pieceEnd
        }
    }

    private static func isCJKOrFullwidth(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        let v = scalar.value
        return (0x2E80...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v)
            || (0xFE30...0xFE6F).contains(v) || (0xFF01...0xFF60).contains(v)
            || (0x20000...0x2FA1F).contains(v) || (0x30000...0x323AF).contains(v)
    }

    private static func isUnambiguousFullwidthCJKPunctuation(_ character: Character) -> Bool {
        "。！？；：，、（）【】《》「」『』".contains(character)
            || (character.unicodeScalars.first.map { (0x3001...0x303F).contains($0.value) || (0xFF01...0xFF60).contains($0.value) } ?? false)
    }

    private static func endsWithFullwidthCJKSentenceBoundary(_ text: String) -> Bool {
        var idx = text.endIndex
        while idx > text.startIndex {
            idx = text.index(before: idx)
            let ch = text[idx]
            if isUnambiguousFullwidthCJKPunctuation(ch) {
                return true
            }
            if "\"'”’)]".contains(ch) {
                continue
            }
            return false
        }
        return false
    }

    private static func endsWithASCIISentenceBoundary(_ text: String) -> Bool {
        var idx = text.endIndex
        while idx > text.startIndex {
            idx = text.index(before: idx)
            let ch = text[idx]
            if "\"'”’)]".contains(ch) {
                continue
            }
            return ".?!;:".contains(ch)
        }
        return false
    }

    /// Preserves all paragraph breaks and indentation verbatim, while normalizing intra-paragraph
    /// sub-chunk seams when translating between space-delimited scripts and compact CJK scripts.
    private static func joinSeparator(previous: String, whitespace: String, next: String, intraParagraph: Bool) -> String {
        guard intraParagraph, !previous.isEmpty, !next.isEmpty else { return whitespace }
        if whitespace == " ", endsWithFullwidthCJKSentenceBoundary(previous) {
            return ""
        }
        if whitespace.isEmpty,
           let nextFirst = next.first,
           endsWithASCIISentenceBoundary(previous),
           (nextFirst.isLetter || nextFirst.isNumber || "\"'“‘([".contains(nextFirst)),
           !isCJKOrFullwidth(nextFirst) {
            return " "
        }
        return whitespace
    }

    private struct StreamingSpliceContext: Sendable {
        let prefixBeforeActive: String
        let activeWhitespace: String
        let activeIntraParagraph: Bool
        let firstAfterText: String?
        let firstAfterWhitespace: String
        let firstAfterIntraParagraph: Bool
        let remainderAfterFirst: String

        func splice(_ partial: String) -> String {
            var out = prefixBeforeActive
            out += TextTranslationService.joinSeparator(
                previous: out,
                whitespace: activeWhitespace,
                next: partial,
                intraParagraph: activeIntraParagraph
            )
            out += partial
            if let afterText = firstAfterText {
                out += TextTranslationService.joinSeparator(
                    previous: out,
                    whitespace: firstAfterWhitespace,
                    next: afterText,
                    intraParagraph: firstAfterIntraParagraph
                )
                out += afterText + remainderAfterFirst
            } else {
                out += remainderAfterFirst
            }
            return out
        }
    }

    private static func makeStreamingSpliceContext(
        segments: [TextSegment],
        resolved: [String?],
        tail: String,
        activeIndex: Int
    ) -> StreamingSpliceContext {
        var prefix = ""
        for idx in 0..<activeIndex {
            if let piece = resolved[idx] {
                prefix += joinSeparator(previous: prefix, whitespace: segments[idx].leadingWhitespace,
                                        next: piece, intraParagraph: segments[idx].intraParagraph)
                prefix += piece
            }
        }
        var firstAfterIdx: Int?
        for idx in (activeIndex + 1)..<segments.count where resolved[idx] != nil {
            firstAfterIdx = idx
            break
        }
        var remainder = ""
        if let firstIdx = firstAfterIdx, let firstPiece = resolved[firstIdx] {
            var running = firstPiece
            for idx in (firstIdx + 1)..<segments.count {
                if let piece = resolved[idx] {
                    let sep = joinSeparator(previous: running, whitespace: segments[idx].leadingWhitespace,
                                            next: piece, intraParagraph: segments[idx].intraParagraph)
                    remainder += sep + piece
                    running = piece
                }
            }
        }
        let lastResolved = (segments.indices.last == activeIndex)
            || (segments.indices.last.map { resolved[$0] != nil } ?? true)
        if lastResolved {
            remainder += tail
        }
        return StreamingSpliceContext(
            prefixBeforeActive: prefix,
            activeWhitespace: segments[activeIndex].leadingWhitespace,
            activeIntraParagraph: segments[activeIndex].intraParagraph,
            firstAfterText: firstAfterIdx.flatMap { resolved[$0] },
            firstAfterWhitespace: firstAfterIdx.map { segments[$0].leadingWhitespace } ?? "",
            firstAfterIntraParagraph: firstAfterIdx.map { segments[$0].intraParagraph } ?? false,
            remainderAfterFirst: remainder
        )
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
                                cache: TextSegmentCache? = nil,
                                engine: TextSegmentCache.Engine? = nil,
                                maxChunkCharacters: Int = 384,
                                perform: (LocalInferenceInput, ((InferenceResult) -> Void)?) async throws -> InferenceResult) async throws -> [String] {
        let destination = TranslationTarget(target)
        var outputs = [String](repeating: "", count: texts.count)
        var tails = outputs
        let checkCached: (String) -> Bool = { candidate in
            guard let cache, let engine else { return false }
            return cache.contains(candidate, target: target, sourceLanguage: language, engine: engine)
        }
        var segments = [(index: Int, segment: TextSegment)]()
        for (index, text) in texts.enumerated() {
            try Task.checkCancellation()
            if language == nil, let written = destination.chineseOriginal(text) {
                outputs[index] = written
                continue
            }
            let split = splitTextSegments(text, maxChunkCharacters: maxChunkCharacters, isCached: checkCached)
            tails[index] = split.tail
            for seg in split.segments {
                segments.append((index, seg))
            }
        }

        var resolved = [String?](repeating: nil, count: segments.count)
        var pending = [Int]()
        var firstPendingBySource = [String: Int]()
        var duplicateFollowers = [Int: [Int]]()

        for segIdx in segments.indices {
            let src = segments[segIdx].segment.source
            if language == nil, let written = destination.chineseOriginal(src) {
                resolved[segIdx] = written
            } else if let cache, let engine,
                      let hit = cache.lookup(src, target: target, sourceLanguage: language, engine: engine) {
                resolved[segIdx] = hit
            } else if cache != nil, engine != nil, let primary = firstPendingBySource[src] {
                duplicateFollowers[primary, default: []].append(segIdx)
            } else {
                if cache != nil, engine != nil { firstPendingBySource[src] = segIdx }
                pending.append(segIdx)
            }
        }

        let streamInteractive = (texts.count == 1 && onPartial != nil)
        let flatSegments = streamInteractive ? segments.map(\.segment) : []

        var pendingCursor = 0
        while pendingCursor < pending.count {
            try Task.checkCancellation()
            var pendingEnd = pendingCursor + 1
            // When streaming interactive text to the user, decode the first dirty segment immediately with Token-1
            // partials rather than waiting for an entire 8-paragraph batch to complete before showing updates.
            if !(streamInteractive && pendingCursor == 0) {
                var bytes = segments[pending[pendingCursor]].segment.source.utf8.count
                while pendingEnd < pending.count && pendingEnd - pendingCursor < 8 {
                    bytes += segments[pending[pendingEnd]].segment.source.utf8.count
                    if bytes > 32_768 { break }
                    pendingEnd += 1
                }
            }
            let batchIndices = pending[pendingCursor..<pendingEnd]
            var input = batchIndices.count == 1
                ? LocalInferenceInput(targetLanguage: target, text: segments[batchIndices.first!].segment.source)
                : LocalInferenceInput(targetLanguage: target, texts: batchIndices.map { segments[$0].segment.source })
            if let language { input.sourceLanguage = language; input.requiresTranslation = true }
            let partialBridge: ((InferenceResult) -> Void)?
            if streamInteractive, batchIndices.count == 1, let onPartial {
                let activeIdx = batchIndices.first!
                let spliceContext = makeStreamingSpliceContext(
                    segments: flatSegments,
                    resolved: resolved,
                    tail: tails[0],
                    activeIndex: activeIdx
                )
                partialBridge = { reply in
                    guard reply.stage == "partial",
                          let partial = reply.translation,
                          !partial.isEmpty else { return }
                    onPartial(spliceContext.splice(partial))
                }
            } else {
                partialBridge = nil
            }
            let reply = try await perform(input, partialBridge)
            try Task.checkCancellation()
            if let error = reply.translationError { throw PatterError(error) }
            let results = batchIndices.count == 1 ? (reply.translation ?? reply.text).map { [$0] } : reply.translations
            guard let results, results.count == batchIndices.count,
                  results.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw PatterError(l("Missing translation.", "缺少译文。"))
            }
            for (segIdx, translated) in zip(batchIndices, results) {
                resolved[segIdx] = translated
                for dupIdx in duplicateFollowers[segIdx] ?? [] {
                    resolved[dupIdx] = translated
                }
                if let cache, let engine {
                    cache.store(translated, for: segments[segIdx].segment.source,
                                target: target, sourceLanguage: language, engine: engine)
                }
            }
            if streamInteractive, pendingEnd < pending.count, let onPartial {
                var assembled = ""
                for idx in flatSegments.indices {
                    if let piece = resolved[idx] {
                        assembled += joinSeparator(previous: assembled, whitespace: flatSegments[idx].leadingWhitespace,
                                                   next: piece, intraParagraph: flatSegments[idx].intraParagraph)
                        assembled += piece
                    }
                }
                if flatSegments.indices.last.map({ resolved[$0] != nil }) ?? true {
                    assembled += tails[0]
                }
                onPartial(assembled)
            }
            pendingCursor = pendingEnd
        }
        for (segIdx, entry) in segments.enumerated() {
            let piece = resolved[segIdx] ?? ""
            outputs[entry.index] += joinSeparator(
                previous: outputs[entry.index],
                whitespace: entry.segment.leadingWhitespace,
                next: piece,
                intraParagraph: entry.segment.intraParagraph
            )
            outputs[entry.index] += piece
        }
        for index in outputs.indices { outputs[index] += tails[index] }
        return outputs
    }
}
