import Foundation
import MLX
import MLXLMCommon
import NaturalLanguage
import PatterLanguageKit

/// High-throughput, low-memory local translation engine with:
/// 1. Token-exact KV prompt prefix caching (in-place `trimPromptCache` rewind, zero per-utterance KV reallocation)
/// 2. Zero-Jinja fast suffix tokenization once chat-template boundaries are verified
/// 3. Compiled static-shape single-token decode segments (Hy-MT3 & Qwen3) + true batched multi-item decode
/// 4. Complete dual-EOS detection, zero-cost n-gram repetition loop guard, and Qwen3 non-thinking mode
/// 5. Bounded LRU translation result cache (instant 0 ms repeat hits)
final class TranslationEngine {
    private struct ResultKey: Hashable, Sendable {
        let modelKey: String
        let target: String
        let source: String
        let written: Bool
        let text: String
        let maxTokens: Int
    }

    private final class PrefixSlot: @unchecked Sendable {
        let key: String
        let prefixTokens: [Int]
        let suffixTokens: [Int]?
        var cache: [KVCache]
        var state: LMOutput.State?
        var peakOffset: Int
        var draftRetainedTokens: [Int] = []
        var draftOutputTokens: [Int] = []
        var lookahead: GreedyLookahead?

        init(key: String, prefixTokens: [Int], suffixTokens: [Int]?, cache: [KVCache], state: LMOutput.State?) {
            self.key = key
            self.prefixTokens = prefixTokens
            self.suffixTokens = suffixTokens
            self.cache = cache
            self.state = state
            self.peakOffset = prefixTokens.count
        }
    }

    private struct BatchItem: Sendable {
        let originalIndex: Int
        let text: String
        let cacheKey: ResultKey
        let modeKey: String
        let messages: [[String: any Sendable]]
        let probeMessagesA: [[String: any Sendable]]
        let probeMessagesB: [[String: any Sendable]]
        let additionalContext: [String: any Sendable]?
    }

    private struct TemplateBoundary: Codable, Equatable, Sendable {
        let fingerprint: String
        let prefixTokens: [Int]
        let suffixTokens: [Int]?
    }

    /// Cross-session cache of verified chat-template `(prefixTokens, suffixTokens)` boundaries,
    /// eliminating all 3 Jinja template renders on cold worker starts once a language pair has been seen.
    private final class TemplateBoundaryStore: @unchecked Sendable {
        static let shared = TemplateBoundaryStore()
        private let lock = NSLock()
        private let ioQueue = DispatchQueue(label: "app.patter.worker.template-cache", qos: .utility)
        private var entries: [String: TemplateBoundary]
        private var fingerprints: [String: String] = [:]
        private var dirty = false
        private let cacheURL: URL?

        private init() {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            let url = base?.appending(path: "app.patter.mac/template-boundaries-v1.json")
            cacheURL = url
            if let url,
               let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode([String: TemplateBoundary].self, from: data) {
                entries = decoded
            } else {
                entries = [:]
            }
        }

        func fingerprint(for modelKey: String) -> String {
            let standardized = URL(fileURLWithPath: modelKey, isDirectory: true).standardizedFileURL.path
            if let cached = lock.withLock({ fingerprints[standardized] }) {
                return cached
            }
            let dir = URL(fileURLWithPath: standardized, isDirectory: true)
            var parts = ["v1"]
            for name in ["tokenizer.json", "tokenizer_config.json", "chat_template.jinja", "config.json"] {
                let url = dir.appending(path: name)
                if let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                   let sz = vals.fileSize {
                    let mtime = Int64((vals.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)
                    parts.append("\(name):\(sz):\(mtime)")
                }
            }
            let fp = parts.joined(separator: "|")
            lock.withLock { fingerprints[standardized] = fp }
            return fp
        }

        func lookup(modelKey: String, modeKey: String) -> TemplateBoundary? {
            let fp = fingerprint(for: modelKey)
            let composite = modelKey + "\0" + modeKey
            return lock.withLock {
                guard let hit = entries[composite], hit.fingerprint == fp else { return nil }
                return hit
            }
        }

        func store(_ boundary: TemplateBoundary, modelKey: String, modeKey: String) {
            let composite = modelKey + "\0" + modeKey
            let snapshot: [String: TemplateBoundary]? = lock.withLock {
                if entries[composite] == boundary { return nil }
                if entries.count >= 256 {
                    // Keep bounded if many custom models/languages are imported.
                    if let victim = entries.keys.first { entries.removeValue(forKey: victim) }
                }
                entries[composite] = boundary
                guard !dirty else { return nil }
                dirty = true
                return entries
            }
            guard let snapshot, let url = cacheURL else { return }
            ioQueue.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
                guard let self else { return }
                let latest = self.lock.withLock { () -> [String: TemplateBoundary] in
                    self.dirty = false
                    return self.entries
                }
                let toWrite = latest.isEmpty ? snapshot : latest
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let data = try? JSONEncoder().encode(toWrite) {
                    try? data.write(to: url, options: .atomic)
                }
            }
        }
    }

    private static let maxPrefixSlots = 4
    private static let kvCacheStep = 256
    private static let compactCacheThreshold = 512
    private static let maxBatchSize = 8
    private static let maxResultEntries = 2_048
    private static let maxResultBytes = 2 * 1024 * 1024

    // Reused tokenizer on the worker's serial loop.
    private nonisolated(unsafe) static let wordTokenizer = NLTokenizer(unit: .word)

    private var prefixSlots: [String: PrefixSlot] = [:]
    private var prefixLRU: [String] = []
    private var prefixModelID: ObjectIdentifier?
    private var fastRunner: (any FastTextTranslationRunner)?
    private var fastRunnerInitialized = false
    private var declaredEOSByModelPath: [String: Set<Int>] = [:]
    private var translateGemmaByModelPath: [String: Bool] = [:]

    private var results: [ResultKey: String] = [:]
    private var resultOrder: [ResultKey] = []
    private var resultBytes = 0

    private(set) var resultCacheHits = 0
    private(set) var prefixHits = 0
    private(set) var prefixMisses = 0
    private(set) var draftPrefixReusedTokens = 0
    private(set) var draftSpecVerifiedTokens = 0
    private(set) var decodeCalls = 0
    private(set) var batchedItems = 0

    func clearAll() {
        prefixSlots.removeAll()
        prefixLRU.removeAll()
        prefixModelID = nil
        fastRunner = nil
        fastRunnerInitialized = false
        declaredEOSByModelPath.removeAll()
        translateGemmaByModelPath.removeAll()
        clearResultCache()
    }

    func clearResultCache() {
        results.removeAll()
        resultOrder.removeAll()
        resultBytes = 0
    }

    func clearCachesForPressure() {
        prefixSlots.removeAll()
        prefixLRU.removeAll()
        clearResultCache()
    }

    func shrinkForPressure() {
        clearResultCache()
        reclaimIdleBuffers()
    }

    /// Releases extra GPU KV prefix slots and any retained draft source tokens during routine
    /// 30-second idle reclaim without discarding the lightweight CPU translation result cache.
    func reclaimIdleBuffers() {
        while prefixLRU.count > 1 {
            let oldest = prefixLRU.removeFirst()
            prefixSlots.removeValue(forKey: oldest)
        }
        for slot in prefixSlots.values where !slot.draftRetainedTokens.isEmpty {
            let excess = (slot.cache.first?.offset ?? 0) - slot.prefixTokens.count
            if excess > 0 { _ = trimPromptCache(slot.cache, numTokens: excess) }
            slot.draftRetainedTokens.removeAll(keepingCapacity: true)
            slot.draftOutputTokens.removeAll(keepingCapacity: true)
        }
    }

    func translate(
        _ chunk: String,
        target: String,
        targetScript: TranslationTarget.ChineseScript? = nil,
        source: String?,
        model: ModelContainer,
        modelKey: String,
        hymtVariant: HYMTAdapter.Variant?,
        written: Bool,
        isDraft: Bool = false,
        maxTokens: Int = 512,
        onPartial: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        let prepared = try makeItem(
            index: 0,
            chunk: chunk,
            target: target,
            targetScript: targetScript,
            source: source,
            modelKey: modelKey,
            hymtVariant: hymtVariant,
            written: written,
            maxTokens: maxTokens
        )
        if let cached = results[prepared.cacheKey] {
            resultCacheHits += 1
            touchResultKey(prepared.cacheKey)
            return cached
        }

        syncModelState(for: model)
        let extraEOS = declaredEOS(for: modelKey)
        decodeCalls += 1
        let rawOutput = try await runWithPrefixCache(
            chunk: chunk,
            model: model,
            modelKey: modelKey,
            modeKey: prepared.modeKey,
            messages: prepared.messages,
            probeMessagesA: prepared.probeMessagesA,
            probeMessagesB: prepared.probeMessagesB,
            additionalContext: prepared.additionalContext,
            extraEOS: extraEOS,
            isHYMT: hymtVariant != nil,
            isDraft: isDraft,
            maxTokens: maxTokens,
            onPartial: onPartial
        )
        let output = Self.cleanOutput(rawOutput, isHYMT: hymtVariant != nil)
        storeResult(output, for: prepared.cacheKey)
        return output
    }

    /// Prewarms fused weights, Metal prefill + L=1 decode pipelines, verified template boundaries,
    /// and the reusable prompt-prefix KV cache for `target` before the user's text arrives.
    func prewarm(
        target: String,
        targetScript: TranslationTarget.ChineseScript? = nil,
        model: ModelContainer,
        modelKey: String,
        hymtVariant: HYMTAdapter.Variant?
    ) async throws {
        syncModelState(for: model)
        let probeSources: [String?]
        if let variant = hymtVariant {
            let targetIsZh = HYMTAdapter.language(target, variant: variant)?.isChinese == true
            probeSources = targetIsZh ? ["English"] : ["English", "Chinese"]
        } else {
            probeSources = [target.lowercased().hasPrefix("en") ? "Chinese" : "English"]
        }

        var items = [BatchItem]()
        for (idx, src) in probeSources.enumerated() {
            let sample = (src == "Chinese") ? "你好。" : "Hello."
            if let item = try? makeItem(
                index: idx,
                chunk: sample,
                target: target,
                targetScript: targetScript,
                source: src,
                modelKey: modelKey,
                hymtVariant: hymtVariant,
                written: true,
                maxTokens: 16
            ), prefixSlots[item.modeKey] == nil {
                items.append(item)
            }
        }
        if items.isEmpty && fastRunnerInitialized { return }
        let pendingItems = items

        let existingFast = fastRunner
        let shouldInitFast = !fastRunnerInitialized
        let (builtSlots, resolvedFast): ([PrefixSlot], (any FastTextTranslationRunner)?) = try await model.perform { context in
            let fast = existingFast ?? (shouldInitFast ? FastTextRunnerFactory.make(wrapping: context.model) : nil)
            var warmed = [PrefixSlot]()
            for (idx, item) in pendingItems.enumerated() {
                let resolved = try Self.resolvePromptAndBoundary(
                    modelKey: modelKey,
                    modeKey: item.modeKey,
                    chunk: item.text,
                    messages: item.messages,
                    probeMessagesA: item.probeMessagesA,
                    probeMessagesB: item.probeMessagesB,
                    additionalContext: item.additionalContext,
                    tokenizer: context.tokenizer
                )
                guard resolved.common >= 6 && resolved.common < resolved.promptTokens.count else { continue }
                let candidateCache = try context.model.newCache(parameters: nil)
                guard !candidateCache.isEmpty && candidateCache.allSatisfy(\.isTrimmable) else { continue }
                for entry in candidateCache {
                    if let simple = entry as? KVCacheSimple { simple.step = Self.kvCacheStep }
                }
                let prefixSlice = Array(resolved.promptTokens[..<resolved.common])
                if let fast {
                    if idx == 0 {
                        // Compile & warm BOTH the L>1 prefill pipeline AND the L=1 decode pipeline in one shot,
                        // then rewind KV in O(1) back to `prefixSlice.count`.
                        let fullArr = MLXArray(resolved.promptTokens.map(Int32.init))
                        let tok1 = fast.prefillAndFirstToken(fullArr, cache: candidateCache)
                        let tok2 = fast.decodeNextToken(tok1, cache: candidateCache)
                        eval(tok2)
                        let excess = (candidateCache.first?.offset ?? 0) - resolved.common
                        if excess > 0 {
                            _ = trimPromptCache(candidateCache, numTokens: excess)
                        }
                    } else {
                        fast.prefillOnly(MLXArray(prefixSlice.map(Int32.init)), cache: candidateCache)
                        eval(candidateCache)
                    }
                    if candidateCache.allSatisfy({ $0.offset == resolved.common }) {
                        warmed.append(PrefixSlot(
                            key: item.modeKey,
                            prefixTokens: prefixSlice,
                            suffixTokens: resolved.verifiedTail,
                            cache: candidateCache,
                            state: nil
                        ))
                    }
                } else if let slot = try Self.buildPrefixSlot(
                    modelKey: modelKey,
                    modeKey: item.modeKey,
                    chunk: item.text,
                    promptTokens: resolved.promptTokens,
                    common: resolved.common,
                    verifiedTail: resolved.verifiedTail,
                    context: context,
                    fast: nil
                ) {
                    warmed.append(slot)
                }
            }
            return (warmed, fast)
        }

        if shouldInitFast {
            fastRunner = resolvedFast
            fastRunnerInitialized = true
        }
        for slot in builtSlots {
            storePrefixSlot(slot, for: slot.key)
        }
    }

    /// Translates multiple chunks in parallel batches sharing the same prompt prefix KV cache.
    /// Ideal for multi-block Screen OCR, long multi-chunk text, and multi-speaker turns.
    func translateBatch(
        _ items: [(text: String, source: String?)],
        target: String,
        targetScript: TranslationTarget.ChineseScript? = nil,
        model: ModelContainer,
        modelKey: String,
        hymtVariant: HYMTAdapter.Variant?,
        written: Bool,
        maxTokens: Int = 512
    ) async throws -> [String] {
        guard !items.isEmpty else { return [] }
        if items.count == 1 {
            let single = try await translate(
                items[0].text,
                target: target,
                targetScript: targetScript,
                source: items[0].source,
                model: model,
                modelKey: modelKey,
                hymtVariant: hymtVariant,
                written: written,
                maxTokens: maxTokens
            )
            return [single]
        }

        var outputs = [String](repeating: "", count: items.count)
        var uncachedByMode = [String: [BatchItem]]()
        var modeOrder = [String]()
        var firstIndex = [ResultKey: Int]()
        var duplicates = [(index: Int, first: Int)]()

        for (index, item) in items.enumerated() {
            let prepared = try makeItem(
                index: index,
                chunk: item.text,
                target: target,
                targetScript: targetScript,
                source: item.source,
                modelKey: modelKey,
                hymtVariant: hymtVariant,
                written: written,
                maxTokens: maxTokens
            )
            if let cached = results[prepared.cacheKey] {
                resultCacheHits += 1
                touchResultKey(prepared.cacheKey)
                outputs[index] = cached
            } else if let first = firstIndex[prepared.cacheKey] {
                duplicates.append((index, first))
            } else {
                firstIndex[prepared.cacheKey] = index
                if uncachedByMode[prepared.modeKey] == nil {
                    modeOrder.append(prepared.modeKey)
                }
                uncachedByMode[prepared.modeKey, default: []].append(prepared)
            }
        }

        guard !modeOrder.isEmpty else { return outputs }
        syncModelState(for: model)
        let extraEOS = declaredEOS(for: modelKey)
        let isHYMT = hymtVariant != nil

        for modeKey in modeOrder {
            guard let group = uncachedByMode[modeKey], !group.isEmpty else { continue }
            if group.count == 1 {
                let single = group[0]
                decodeCalls += 1
                let raw = try await runWithPrefixCache(
                    chunk: single.text,
                    model: model,
                    modelKey: modelKey,
                    modeKey: single.modeKey,
                    messages: single.messages,
                    probeMessagesA: single.probeMessagesA,
                    probeMessagesB: single.probeMessagesB,
                    additionalContext: single.additionalContext,
                    extraEOS: extraEOS,
                    isHYMT: isHYMT,
                    maxTokens: maxTokens,
                    onPartial: nil
                )
                let cleaned = Self.cleanOutput(raw, isHYMT: isHYMT)
                outputs[single.originalIndex] = cleaned
                storeResult(cleaned, for: single.cacheKey)
                continue
            }

            let groupOutputs = try await runBatchForMode(
                group,
                modeKey: modeKey,
                model: model,
                modelKey: modelKey,
                extraEOS: extraEOS,
                isHYMT: isHYMT,
                maxTokens: maxTokens
            )
            for (item, raw) in zip(group, groupOutputs) {
                let cleaned = Self.cleanOutput(raw, isHYMT: isHYMT)
                outputs[item.originalIndex] = cleaned
                storeResult(cleaned, for: item.cacheKey)
            }
        }

        // A repeated line in the same request cannot hit the LRU until the batch finishes.
        for (index, first) in duplicates { outputs[index] = outputs[first] }
        return outputs
    }

    private func makeItem(
        index: Int,
        chunk: String,
        target: String,
        targetScript: TranslationTarget.ChineseScript? = nil,
        source: String?,
        modelKey: String,
        hymtVariant: HYMTAdapter.Variant?,
        written: Bool,
        maxTokens: Int
    ) throws -> BatchItem {
        let effectiveSource = source ?? LanguageDetection.dominantName(chunk) ?? LanguageDetection.primaryLanguage(in: chunk)
        let cacheKey = ResultKey(
            modelKey: modelKey,
            target: target,
            source: hymtVariant != nil ? (effectiveSource.flatMap { HYMTAdapter.language($0, variant: hymtVariant!)?.isChinese == true ? "zh" : "other" } ?? "other") : "",
            written: written,
            text: chunk,
            maxTokens: maxTokens
        )

        if let variant = hymtVariant {
            let prefix = try HYMTAdapter.promptPrefix(target: target, source: effectiveSource, variant: variant)
            return BatchItem(
                originalIndex: index,
                text: chunk,
                cacheKey: cacheKey,
                modeKey: "hymt:\(variant.rawValue):\(prefix)",
                messages: [["role": "user", "content": prefix + chunk]],
                probeMessagesA: [["role": "user", "content": prefix + "Hello."]],
                probeMessagesB: [["role": "user", "content": prefix + "你好。"]],
                additionalContext: ["add_generation_prompt": variant.addGenerationPrompt]
            )
        } else if isTranslateGemma(for: modelKey) {
            let main = try TranslateGemmaAdapter.messages(
                text: chunk, source: effectiveSource, target: target, targetScript: targetScript
            )
            let probeA = try TranslateGemmaAdapter.messages(
                text: "Hello.", source: effectiveSource, target: target, targetScript: targetScript
            )
            let probeB = try TranslateGemmaAdapter.messages(
                text: "你好。", source: effectiveSource, target: target, targetScript: targetScript
            )
            return BatchItem(
                originalIndex: index,
                text: chunk,
                cacheKey: ResultKey(
                    modelKey: modelKey,
                    target: main.targetCode,
                    source: main.sourceCode,
                    written: written,
                    text: chunk,
                    maxTokens: maxTokens
                ),
                modeKey: "translategemma:\(main.sourceCode)->\(main.targetCode)",
                messages: main.messages,
                probeMessagesA: probeA.messages,
                probeMessagesB: probeB.messages,
                additionalContext: nil
            )
        } else {
            let instructions = Self.genericInstructions(for: chunk, target: target, written: written)
            return BatchItem(
                originalIndex: index,
                text: chunk,
                cacheKey: cacheKey,
                modeKey: "generic:\(instructions)",
                messages: [
                    ["role": "system", "content": instructions],
                    ["role": "user", "content": chunk],
                ],
                probeMessagesA: [
                    ["role": "system", "content": instructions],
                    ["role": "user", "content": "Hello."],
                ],
                probeMessagesB: [
                    ["role": "system", "content": instructions],
                    ["role": "user", "content": "你好。"],
                ],
                // Suppress reasoning tokens on Qwen3 and other thinking-capable models.
                additionalContext: ["enable_thinking": false]
            )
        }
    }

    private func syncModelState(for model: ModelContainer) {
        let currentModelID = ObjectIdentifier(model)
        if prefixModelID != currentModelID {
            prefixSlots.removeAll()
            prefixLRU.removeAll()
            prefixModelID = currentModelID
            fastRunner = nil
            fastRunnerInitialized = false
        }
    }

    private func declaredEOS(for modelKey: String) -> Set<Int> {
        if let cached = declaredEOSByModelPath[modelKey] { return cached }
        let ids = HYMTAdapter.declaredEOSTokenIDs(in: URL(fileURLWithPath: modelKey, isDirectory: true))
        declaredEOSByModelPath[modelKey] = ids
        return ids
    }

    private func isTranslateGemma(for modelKey: String) -> Bool {
        if let cached = translateGemmaByModelPath[modelKey] { return cached }
        let detected = TranslateGemmaAdapter.isTranslateGemma(
            in: URL(fileURLWithPath: modelKey, isDirectory: true)
        )
        translateGemmaByModelPath[modelKey] = detected
        return detected
    }

    static func isoLanguageCode(for raw: String) -> String {
        TranslateGemmaAdapter.languageCode(for: raw) ?? "en"
    }

    private func runWithPrefixCache(
        chunk: String,
        model: ModelContainer,
        modelKey: String,
        modeKey: String,
        messages: [[String: any Sendable]],
        probeMessagesA: [[String: any Sendable]],
        probeMessagesB: [[String: any Sendable]],
        additionalContext: [String: any Sendable]?,
        extraEOS: Set<Int>,
        isHYMT: Bool,
        isDraft: Bool = false,
        maxTokens: Int,
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> String {
        let existingSlot = prefixSlots.removeValue(forKey: modeKey)
        if existingSlot != nil {
            prefixLRU.removeAll { $0 == modeKey }
        }

        let box = SendableSlotBox(existingSlot)
        let existingFast = fastRunner
        let shouldInitFast = !fastRunnerInitialized
        let (decoded, returnedSlot, hit, reusedDraftTokens, specVerifiedCount, resolvedFast): (String, PrefixSlot?, Bool, Int, Int, (any FastTextTranslationRunner)?) = try await model.perform { context in
            let fast = existingFast ?? (shouldInitFast ? FastTextRunnerFactory.make(wrapping: context.model) : nil)
            var slot = box.consume()
            var prefixHit = false
            var mergedColdPrefill = false
            var suffixTokens = [Int]()
            var currentChunkTokens: [Int]?
            var reusedTokens = 0

            // Fast path: when both prefix & trailing chat-template suffix are verified-safe,
            // bypass Jinja chat-template rendering completely, tokenize ONLY the raw utterance text,
            // and reuse the longest common source-token prefix from any retained live draft KV cache!
            if let candidate = slot,
               let tail = candidate.suffixTokens {
                let expectedOffset = candidate.prefixTokens.count + candidate.draftRetainedTokens.count
                if candidate.cache.allSatisfy({ $0.isTrimmable && $0.offset == expectedOffset }) {
                    let chunkTokens = context.tokenizer.encode(text: chunk, addSpecialTokens: false)
                    if !chunkTokens.isEmpty {
                        var common = 0
                        let limit = min(chunkTokens.count, candidate.draftRetainedTokens.count)
                        while common < limit && chunkTokens[common] == candidate.draftRetainedTokens[common] {
                            common += 1
                        }
                        // Keep at least 1 chunk token (plus template tail) for prefill, or trim excess draft tokens.
                        let keep = common > 0 ? min(common, max(0, chunkTokens.count - 1)) : 0
                        let excessDraft = candidate.draftRetainedTokens.count - keep
                        var trimOK = true
                        if excessDraft > 0 {
                            let trimmed = trimPromptCache(candidate.cache, numTokens: excessDraft)
                            trimOK = trimmed == excessDraft
                                && candidate.cache.allSatisfy({ $0.offset == candidate.prefixTokens.count + keep })
                        }
                        if trimOK {
                            candidate.draftRetainedTokens = Array(candidate.draftRetainedTokens.prefix(keep))
                            suffixTokens = Array(chunkTokens[keep...]) + tail
                            currentChunkTokens = chunkTokens
                            reusedTokens = keep
                            prefixHit = true
                        }
                    }
                }
            }

            if !prefixHit {
                // Rewind any retained draft tokens back to base system prefix before fallback tokenization.
                if let candidate = slot, !candidate.draftRetainedTokens.isEmpty {
                    let excess = (candidate.cache.first?.offset ?? 0) - candidate.prefixTokens.count
                    if excess > 0 { _ = trimPromptCache(candidate.cache, numTokens: excess) }
                    candidate.draftRetainedTokens.removeAll(keepingCapacity: true)
                }

                let resolved = try Self.resolvePromptAndBoundary(
                    modelKey: modelKey,
                    modeKey: modeKey,
                    chunk: chunk,
                    messages: messages,
                    probeMessagesA: probeMessagesA,
                    probeMessagesB: probeMessagesB,
                    additionalContext: additionalContext,
                    tokenizer: context.tokenizer
                )
                let promptTokens = resolved.promptTokens
                guard !promptTokens.isEmpty else { return ("", slot, false, 0, 0, fast) }

                if let candidate = slot,
                   promptTokens.count > candidate.prefixTokens.count,
                   promptTokens.starts(with: candidate.prefixTokens),
                   candidate.cache.allSatisfy({ $0.isTrimmable && $0.offset == candidate.prefixTokens.count }) {
                    prefixHit = true
                    suffixTokens = Array(promptTokens[candidate.prefixTokens.count...])
                    currentChunkTokens = resolved.chunkTokens
                } else if fast != nil,
                          resolved.common >= 6,
                          resolved.common < promptTokens.count {
                    // Single-pass merged cold prefill: run `[prefix | chunk | tail]` in ONE forward pass
                    // to stream Token 1 immediately without a separate prefix-only prefill + `eval` stall,
                    // then rewind KV to `prefix.count` in O(1) after generation completes.
                    let candidateCache = try context.model.newCache(parameters: nil)
                    if !candidateCache.isEmpty && candidateCache.allSatisfy(\.isTrimmable) {
                        for entry in candidateCache {
                            if let simple = entry as? KVCacheSimple { simple.step = Self.kvCacheStep }
                        }
                        let prefixSlice = Array(promptTokens[..<resolved.common])
                        slot = PrefixSlot(
                            key: modeKey,
                            prefixTokens: prefixSlice,
                            suffixTokens: resolved.verifiedTail,
                            cache: candidateCache,
                            state: nil
                        )
                        suffixTokens = promptTokens
                        currentChunkTokens = resolved.chunkTokens
                        mergedColdPrefill = true
                    } else {
                        slot = nil
                        suffixTokens = promptTokens
                    }
                } else {
                    slot = try Self.buildPrefixSlot(
                        modelKey: modelKey,
                        modeKey: modeKey,
                        chunk: chunk,
                        promptTokens: promptTokens,
                        common: resolved.common,
                        verifiedTail: resolved.verifiedTail,
                        context: context,
                        fast: fast
                    )
                    suffixTokens = slot.map { Array(promptTokens[$0.prefixTokens.count...]) } ?? promptTokens
                    currentChunkTokens = resolved.chunkTokens
                }
                if currentChunkTokens == nil,
                   let activeSlot = slot,
                   let tail = activeSlot.suffixTokens {
                    let postPrefixCount = mergedColdPrefill
                        ? (suffixTokens.count - activeSlot.prefixTokens.count)
                        : suffixTokens.count
                    if postPrefixCount > tail.count, suffixTokens.suffix(tail.count).elementsEqual(tail) {
                        let startIdx = mergedColdPrefill ? activeSlot.prefixTokens.count : 0
                        currentChunkTokens = Array(suffixTokens[startIdx..<(suffixTokens.count - tail.count)])
                    }
                }
            }

            let activeCache: [KVCache]
            let activeState: LMOutput.State?
            if let slot {
                activeCache = slot.cache
                activeState = slot.state
            } else {
                activeCache = try context.model.newCache(parameters: nil)
                for entry in activeCache {
                    if let simple = entry as? KVCacheSimple { simple.step = Self.kvCacheStep }
                }
                activeState = nil
            }

            // Cap output tokens tightly relative to the full source chunk length to prevent runaway stalls.
            let minHeadroom = isHYMT ? 32 : 48
            let extraHeadroom = isHYMT ? 24 : 28
            let fullSourceLen = (currentChunkTokens?.count ?? 0) + (slot?.suffixTokens?.count ?? 0)
            let postPrefixTailCount = (mergedColdPrefill && slot != nil)
                ? max(1, suffixTokens.count - slot!.prefixTokens.count)
                : suffixTokens.count
            let effectivePromptTail = max(postPrefixTailCount, fullSourceLen)
            let dynamicMax = min(maxTokens, max(minHeadroom, effectivePromptTail * 3 + extraHeadroom))
            let eosTokens = Self.eosTokenIDs(for: context, extra: extraEOS)

            // Bind the scheduling hints to this tokenizer and reuse them with its prompt cache.
            let useHYMTLookahead = isHYMT && fast is FastHunyuanRunner
            let lookahead: GreedyLookahead?
            if useHYMTLookahead {
                lookahead = slot?.lookahead ?? GreedyLookahead(unknownTokenID: context.tokenizer.unknownTokenId) {
                    context.tokenizer.encode(text: $0, addSpecialTokens: false)
                }
                slot?.lookahead = lookahead
            } else {
                lookahead = nil
            }

            // Verify the output prefix on growing drafts and finals sharing a source-token prefix.
            var currentState = activeState
            var generated = [Int]()
            generated.reserveCapacity(min(dynamicMax, 96))
            var emittedFirstPartial = false
            var lastPartialCount = 0
            var pendingSpeculated: MLXArray?
            var localSpecVerified = 0
            var hitEOSDuringSpec = false

            let specCandidate: [Int]
            if fast != nil,
               reusedTokens >= 3,
               let prevOut = slot?.draftOutputTokens,
               prevOut.count >= 4 {
                // A correction can shorten the prompt and lower this pass's decode budget.
                specCandidate = Array(prevOut.prefix(min(prevOut.count - 2, 48, dynamicMax)))
            } else {
                specCandidate = []
            }

            var currentTokenArr: MLXArray
            if let fast, !specCandidate.isEmpty {
                let combined = (suffixTokens + specCandidate).map(Int32.init)
                let predsArr = fast.prefillAndSpeculate(MLXArray(combined), specCount: specCandidate.count, cache: activeCache)
                eval(predsArr)
                let preds = predsArr.asArray(Int32.self).map(Int.init)
                let k = specCandidate.count
                var matched = 0
                var nextTok = preds.last ?? 0
                for i in 0..<k {
                    let p = preds[i]
                    if eosTokens.contains(p) {
                        hitEOSDuringSpec = true
                        break
                    }
                    if p != specCandidate[i] {
                        nextTok = p
                        break
                    }
                    matched += 1
                }
                if !hitEOSDuringSpec && matched == k {
                    let finalP = preds[k]
                    if eosTokens.contains(finalP) {
                        hitEOSDuringSpec = true
                    } else {
                        nextTok = finalP
                    }
                }
                let trimCount = k - matched
                if trimCount > 0 {
                    _ = trimPromptCache(activeCache, numTokens: trimCount)
                }
                localSpecVerified = matched
                if matched > 0 {
                    generated.append(contentsOf: specCandidate.prefix(matched))
                    if let onPartial, !hitEOSDuringSpec {
                        let rawPartial = context.tokenizer.decode(tokenIds: generated, skipSpecialTokens: true)
                        let cleaned = Self.cleanOutput(
                            rawPartial.replacingOccurrences(of: "\u{FFFD}", with: ""),
                            isHYMT: isHYMT
                        )
                        if !cleaned.isEmpty {
                            emittedFirstPartial = true
                            lastPartialCount = generated.count
                            onPartial(cleaned)
                        }
                    }
                }
                currentTokenArr = MLXArray([Int32(nextTok)])
            } else {
                let suffixArray = MLXArray(suffixTokens.map { Int32($0) })
                if let fast {
                    currentTokenArr = fast.prefillAndFirstToken(suffixArray, cache: activeCache)
                } else {
                    let firstOut: LMOutput
                    switch try context.model.prepare(LMInput(tokens: suffixArray), cache: activeCache, state: currentState, prefill: .init()) {
                    case .tokens(let remaining):
                        firstOut = context.model.nextTokenLogits(remaining[text: .newAxis], cache: activeCache, state: currentState)
                    case .logits(let out):
                        firstOut = out
                    }
                    currentState = firstOut.state
                    currentTokenArr = firstOut.logits[0..., -1, 0...].argMax(axis: -1)
                }
                asyncEval(currentTokenArr)
            }

            if !hitEOSDuringSpec {
                for step in generated.count..<dynamicMax {
                    let earlyToken = lookahead?.readAfterBoundary(generated.last) {
                        currentTokenArr.item(Int.self)
                    }
                    if let earlyToken, eosTokens.contains(earlyToken) { break }

                    // Build the next graph during prefill. Its submission can block on the
                    // Metal queue, so let the first complete UTF-8 piece reach the client first.
                    let deferNext = useHYMTLookahead && onPartial != nil && !emittedFirstPartial
                    let nextTokenArr: MLXArray?
                    if step + 1 < dynamicMax {
                        let next: MLXArray
                        if let fast {
                            next = fast.decodeNextToken(currentTokenArr, cache: activeCache)
                        } else {
                            let nextInput = LMInput.Text(tokens: currentTokenArr.reshaped(1, 1))
                            let out = context.model.nextTokenLogits(nextInput, cache: activeCache, state: currentState)
                            currentState = out.state
                            next = out.logits[0..., -1, 0...].argMax(axis: -1)
                        }
                        if !deferNext { asyncEval(next) }
                        nextTokenArr = next
                    } else {
                        nextTokenArr = nil
                    }

                    let token = earlyToken ?? currentTokenArr.item(Int.self)
                    if eosTokens.contains(token) {
                        pendingSpeculated = nextTokenArr
                        break
                    }
                    generated.append(token)

                    // Zero-cost CPU n-gram repetition loop guard (catches 1..16 token phrase loops immediately).
                    if let trimTo = Self.detectRepetitionTrimLength(generated) {
                        generated.removeSubrange(trimTo...)
                        pendingSpeculated = nextTokenArr
                        break
                    }

                    // Emit the first complete piece, then refresh every two tokens.
                    if let onPartial, (!emittedFirstPartial || generated.count - lastPartialCount >= 2) {
                        let rawPartial = context.tokenizer.decode(tokenIds: generated, skipSpecialTokens: true)
                        let cleaned = Self.cleanOutput(
                            rawPartial.replacingOccurrences(of: "\u{FFFD}", with: ""),
                            isHYMT: isHYMT
                        )
                        if !cleaned.isEmpty && (emittedFirstPartial || !rawPartial.contains("\u{FFFD}")) {
                            emittedFirstPartial = true
                            lastPartialCount = generated.count
                            onPartial(cleaned)
                        }
                    }

                    if let nextTokenArr {
                        if deferNext { asyncEval(nextTokenArr) }
                        currentTokenArr = nextTokenArr
                    }
                }
            }

            // Ensure any in-flight speculative GPU step finishes before trimming KV cache.
            if let pendingSpeculated { eval(pendingSpeculated) }

            let text = context.tokenizer.decode(tokenIds: generated, skipSpecialTokens: true)

            // Rewind the reusable KV cache in O(1):
            // - For growing live drafts, retain `[systemPrefix | currentChunkTokens]` AND `generated`
            //   so the next draft or final reuses both source KV and self-speculative output tokens!
            // - For finals, rewind cleanly back to `slot.prefixTokens.count` and clear draft state.
            var preservedSlot: PrefixSlot?
            if let slot {
                let currentOffset = slot.cache.first?.offset ?? 0
                slot.peakOffset = max(slot.peakOffset, currentOffset)
                let retainChunk = (isDraft && slot.suffixTokens != nil) ? currentChunkTokens : nil
                let targetRetained: [Int]
                if let chunkToks = retainChunk,
                   chunkToks.count <= 192,
                   slot.prefixTokens.count + chunkToks.count <= currentOffset {
                    targetRetained = chunkToks
                } else {
                    targetRetained = []
                }
                let targetOutput = targetRetained.isEmpty ? [] : generated
                let targetOffset = slot.prefixTokens.count + targetRetained.count
                let extra = currentOffset - targetOffset
                if extra >= 0 && slot.peakOffset <= Self.compactCacheThreshold {
                    if extra > 0 {
                        let trimmed = trimPromptCache(slot.cache, numTokens: extra)
                        if trimmed == extra && slot.cache.allSatisfy({ $0.offset == targetOffset }) {
                            slot.draftRetainedTokens = targetRetained
                            slot.draftOutputTokens = targetOutput
                            preservedSlot = slot
                        }
                    } else if slot.cache.allSatisfy({ $0.offset == targetOffset }) {
                        slot.draftRetainedTokens = targetRetained
                        slot.draftOutputTokens = targetOutput
                        preservedSlot = slot
                    }
                }
            }
            return (text, preservedSlot, prefixHit, reusedTokens, localSpecVerified, fast)
        }

        if shouldInitFast {
            fastRunner = resolvedFast
            fastRunnerInitialized = true
        }
        if hit { prefixHits += 1 } else { prefixMisses += 1 }
        draftPrefixReusedTokens += reusedDraftTokens
        draftSpecVerifiedTokens += specVerifiedCount
        if let slot = returnedSlot {
            storePrefixSlot(slot, for: modeKey)
        }
        return decoded
    }

    private func runBatchForMode(
        _ group: [BatchItem],
        modeKey: String,
        model: ModelContainer,
        modelKey: String,
        extraEOS: Set<Int>,
        isHYMT: Bool,
        maxTokens: Int
    ) async throws -> [String] {
        let existingSlot = prefixSlots.removeValue(forKey: modeKey)
        if existingSlot != nil {
            prefixLRU.removeAll { $0 == modeKey }
        }
        let box = SendableSlotBox(existingSlot)
        let existingFast = fastRunner
        let shouldInitFast = !fastRunnerInitialized
        let itemChunks = group.map(\.text)
        let itemMessages = group.map(\.messages)
        let probeA = group[0].probeMessagesA
        let probeB = group[0].probeMessagesB
        let additionalContext = group[0].additionalContext

        let (batchResults, returnedSlot, resolvedFast, hits, misses, batchCount): ([String]?, PrefixSlot?, (any FastTextTranslationRunner)?, Int, Int, Int) = try await model.perform { context in
            let fast = existingFast ?? (shouldInitFast ? FastTextRunnerFactory.make(wrapping: context.model) : nil)
            var slot = box.consume()
            guard let fast else {
                return (nil, slot, fast, 0, 0, 0)
            }

            var localHits = 0
            var localMisses = 0

            // Trim any retained live-draft source tokens back to base system prefix before batching.
            if let existing = slot, !existing.draftRetainedTokens.isEmpty {
                let excess = (existing.cache.first?.offset ?? 0) - existing.prefixTokens.count
                if excess > 0 { _ = trimPromptCache(existing.cache, numTokens: excess) }
                existing.draftRetainedTokens.removeAll(keepingCapacity: true)
                existing.draftOutputTokens.removeAll(keepingCapacity: true)
            }

            // Warm the shared prefix KV cache once if absent.
            if slot == nil || !slot!.cache.allSatisfy({ $0.isTrimmable && $0.currentKeyValues() != nil && $0.offset == slot!.prefixTokens.count }) {
                let resolved = try Self.resolvePromptAndBoundary(
                    modelKey: modelKey,
                    modeKey: modeKey,
                    chunk: itemChunks[0],
                    messages: itemMessages[0],
                    probeMessagesA: probeA,
                    probeMessagesB: probeB,
                    additionalContext: additionalContext,
                    tokenizer: context.tokenizer
                )
                slot = try Self.buildPrefixSlot(
                    modelKey: modelKey,
                    modeKey: modeKey,
                    chunk: itemChunks[0],
                    promptTokens: resolved.promptTokens,
                    common: resolved.common,
                    verifiedTail: resolved.verifiedTail,
                    context: context,
                    fast: fast
                )
                localMisses += 1
            }

            guard let activeSlot = slot,
                  activeSlot.prefixTokens.count >= 6,
                  activeSlot.cache.count == fast.layerCount,
                  activeSlot.cache.allSatisfy({ $0.isTrimmable && $0.currentKeyValues() != nil && $0.offset == activeSlot.prefixTokens.count }) else {
                return (nil, slot, fast, localHits, localMisses, 0)
            }

            // Extract suffix token arrays for every item in the group (reusing fast verified-tail tokenization).
            let prefixLen = activeSlot.prefixTokens.count
            var suffixes = [[Int]]()
            suffixes.reserveCapacity(itemChunks.count)
            for i in itemChunks.indices {
                if let tail = activeSlot.suffixTokens {
                    let encoded = context.tokenizer.encode(text: itemChunks[i], addSpecialTokens: false)
                    if !encoded.isEmpty {
                        suffixes.append(encoded + tail)
                        localHits += 1
                        continue
                    }
                }
                let prompt = try Self.tokenizeMessages(itemMessages[i], using: context.tokenizer, additionalContext: additionalContext)
                guard prompt.count > prefixLen, prompt.starts(with: activeSlot.prefixTokens) else {
                    return (nil, activeSlot, fast, localHits, localMisses, 0)
                }
                suffixes.append(Array(prompt[prefixLen...]))
                localHits += 1
            }

            // Extract read-only prefix K/V snapshots once for tiling across micro-batches.
            var prefixKVs = [(MLXArray, MLXArray)]()
            prefixKVs.reserveCapacity(activeSlot.cache.count)
            for layerCache in activeSlot.cache {
                guard let pair = layerCache.currentKeyValues() else {
                    return (nil, activeSlot, fast, localHits, localMisses, 0)
                }
                prefixKVs.append(pair)
            }

            // Sort indices by suffix length and form length-compatible micro-batches so that:
            // (a) left-padding waste is minimal, and (b) prefillOffset = prefixLen - pad >= 0 ALWAYS.
            let sortedIndices = suffixes.indices.sorted { suffixes[$0].count < suffixes[$1].count }
            var microBatches = [[Int]]()
            var currentBatch = [Int]()
            for idx in sortedIndices {
                if currentBatch.isEmpty {
                    currentBatch.append(idx)
                } else {
                    let minLen = suffixes[currentBatch[0]].count
                    let newSpread = suffixes[idx].count - minLen
                    if currentBatch.count < Self.maxBatchSize && newSpread <= prefixLen {
                        currentBatch.append(idx)
                    } else {
                        microBatches.append(currentBatch)
                        currentBatch = [idx]
                    }
                }
            }
            if !currentBatch.isEmpty { microBatches.append(currentBatch) }
            // Run multi-item batches first (consuming read-only `prefixKVs`) before any single-item
            // fallback that mutates `activeSlot.cache` in place.
            microBatches.sort { ($0.count > 1 ? 0 : 1) < ($1.count > 1 ? 0 : 1) }

            let eosTokens = Self.eosTokenIDs(for: context, extra: extraEOS)
            let minHeadroom = isHYMT ? 32 : 48
            let extraHeadroom = isHYMT ? 24 : 28
            var decodedOut = [String](repeating: "", count: itemChunks.count)
            var totalBatched = 0

            for batchIndices in microBatches {
                let batchSize = batchIndices.count
                if batchSize == 1 {
                    // Single leftover item: run compiled single-token decode path directly on activeSlot.
                    if !activeSlot.cache.allSatisfy({ $0.offset == prefixLen }) {
                        let fresh = try context.model.newCache(parameters: nil)
                        for entry in fresh {
                            if let simple = entry as? KVCacheSimple { simple.step = Self.kvCacheStep }
                        }
                        fast.prefillOnly(MLXArray(activeSlot.prefixTokens.map(Int32.init)), cache: fresh)
                        eval(fresh)
                        activeSlot.cache = fresh
                    }
                    let idx = batchIndices[0]
                    let suffix = suffixes[idx]
                    let dynamicMax = min(maxTokens, max(minHeadroom, suffix.count * 3 + extraHeadroom))
                    let suffixArray = MLXArray(suffix.map { Int32($0) })
                    var curTok = fast.prefillAndFirstToken(suffixArray, cache: activeSlot.cache)
                    asyncEval(curTok)
                    var gen = [Int]()
                    gen.reserveCapacity(min(dynamicMax, 96))
                    var pendingSpec: MLXArray?
                    for step in 0..<dynamicMax {
                        let nextTok: MLXArray? = step + 1 < dynamicMax ? fast.decodeNextToken(curTok, cache: activeSlot.cache) : nil
                        if let nextTok { asyncEval(nextTok) }
                        let token = curTok.item(Int.self)
                        if eosTokens.contains(token) {
                            pendingSpec = nextTok
                            break
                        }
                        gen.append(token)
                        if let trimTo = Self.detectRepetitionTrimLength(gen) {
                            gen.removeSubrange(trimTo...)
                            pendingSpec = nextTok
                            break
                        }
                        if let nextTok { curTok = nextTok }
                    }
                    if let pendingSpec { eval(pendingSpec) }
                    decodedOut[idx] = context.tokenizer.decode(tokenIds: gen, skipSpecialTokens: true)
                    let curOffset = activeSlot.cache.first?.offset ?? prefixLen
                    activeSlot.peakOffset = max(activeSlot.peakOffset, curOffset)
                    let extra = curOffset - prefixLen
                    if extra > 0 {
                        let trimmed = trimPromptCache(activeSlot.cache, numTokens: extra)
                        if trimmed != extra || !activeSlot.cache.allSatisfy({ $0.offset == prefixLen }) {
                            // Force clean cache rebuild if a sliding-window cache wrapped past its maxSize.
                            activeSlot.peakOffset = Self.compactCacheThreshold + 1
                        }
                    }
                    continue
                }

                totalBatched += batchSize
                let batchSuffixes = batchIndices.map { suffixes[$0] }
                let maxSuffix = batchSuffixes.map(\.count).max() ?? 1
                let pads = batchSuffixes.map { maxSuffix - $0.count }
                let dynamicLimits = batchSuffixes.map { min(maxTokens, max(minHeadroom, $0.count * 3 + extraHeadroom)) }
                let maxSteps = dynamicLimits.max() ?? 32

                // Build left-padded [B, maxSuffix] token matrix.
                var flatTokens = [Int32](repeating: 0, count: batchSize * maxSuffix)
                for b in 0..<batchSize {
                    let pad = pads[b]
                    let toks = batchSuffixes[b]
                    for j in 0..<toks.count {
                        flatTokens[b * maxSuffix + pad + j] = Int32(toks[j])
                    }
                }
                let paddedTokens = MLXArray(flatTokens).reshaped(batchSize, maxSuffix)

                // Build prefill boolean mask [B, 1, maxSuffix, prefixLen + maxSuffix]:
                // real tokens attend to [0..<prefixLen] and causally to [prefixLen+pad ..<= prefixLen+q];
                // left-pad queries attend to [0..<prefixLen] so softmax never sees all-false rows.
                let prefillCols = prefixLen + maxSuffix
                var prefillMaskData = [Bool](repeating: false, count: batchSize * maxSuffix * prefillCols)
                for b in 0..<batchSize {
                    let pad = pads[b]
                    let baseB = b * maxSuffix * prefillCols
                    for q in 0..<maxSuffix {
                        let rowBase = baseB + q * prefillCols
                        for k in 0..<prefixLen { prefillMaskData[rowBase + k] = true }
                        if q >= pad {
                            for k in (prefixLen + pad)...(prefixLen + q) {
                                prefillMaskData[rowBase + k] = true
                            }
                        }
                    }
                }
                let prefillMask = MLXArray(prefillMaskData).reshaped(batchSize, 1, maxSuffix, prefillCols)
                let prefillRoPE = MLXArray(pads.map { Int32(prefixLen - $0) })

                // Tile prefix K/V snapshots into isolated batched KVCacheSimple instances.
                let batchStep = max(Self.kvCacheStep, maxSuffix + maxSteps)
                var batchCache = [any KVCache]()
                batchCache.reserveCapacity(prefixKVs.count)
                for (pk, pv) in prefixKVs {
                    let cache = KVCacheSimple()
                    cache.step = batchStep
                    cache.state = [MLX.repeated(pk, count: batchSize, axis: 0), MLX.repeated(pv, count: batchSize, axis: 0)]
                    batchCache.append(cache)
                }

                // Pre-build an optional reusable decode mask buffer [B, 1, 1, prefixLen + maxSuffix + maxSteps]
                // when left-padding is present; skip mask allocation & pass `.none` to SDPA when all pads == 0!
                let maxDecodeCols = prefillCols + maxSteps
                var activeRows = Array(0..<batchSize)
                var activePads = pads
                var activeLengths = batchSuffixes.map { Int32(prefixLen + $0.count) }
                var hasAnyPad = activePads.contains { $0 > 0 }
                var activeDecodeMask: MLXArray?
                if hasAnyPad {
                    var decodeMaskData = [Bool](repeating: true, count: batchSize * maxDecodeCols)
                    for b in 0..<batchSize {
                        let pad = pads[b]
                        if pad > 0 {
                            let baseB = b * maxDecodeCols
                            for k in prefixLen..<(prefixLen + pad) {
                                decodeMaskData[baseB + k] = false
                            }
                        }
                    }
                    // Pre-tile across `numQueryHeads` so step slices `[B, H, 1, totalCols]` satisfy
                    // MLX Metal `sdpa_vector`'s `strides[0] == strides[1] * shape[1]` zero-copy predicate
                    // across all 32 layers instead of triggering 32 `copy_gpu` launches per decode token.
                    let baseRowMask = MLXArray(decodeMaskData).reshaped(batchSize, 1, 1, maxDecodeCols)
                    activeDecodeMask = fast.numQueryHeads > 1
                        ? MLX.repeated(baseRowMask, count: fast.numQueryHeads, axis: 1)
                        : baseRowMask
                }

                var curTokensArr = fast.prefillAndFirstTokensBatch(
                    paddedTokens,
                    cache: batchCache,
                    ropeOffset: prefillRoPE,
                    mask: prefillMask
                )
                asyncEval(curTokensArr)

                var generated = [[Int]](repeating: [], count: batchSize)
                var finished = [Bool](repeating: false, count: batchSize)
                var remaining = batchSize

                for step in 0..<maxSteps {
                    let nextTokensArr: MLXArray?
                    if step + 1 < maxSteps {
                        let next: MLXArray
                        if activeRows.count == 1 && !hasAnyPad {
                            next = fast.decodeNextToken(curTokensArr, cache: batchCache)
                        } else {
                            let totalCols = prefillCols + step + 1
                            let stepMask: MLXArray? = hasAnyPad
                                ? activeDecodeMask?[0..., 0..., 0..., 0..<totalCols]
                                : nil
                            let stepRoPE = MLXArray(activeLengths)
                            next = fast.decodeNextTokensBatch(
                                curTokensArr,
                                cache: batchCache,
                                ropeOffset: stepRoPE,
                                mask: stepMask
                            )
                        }
                        for k in 0..<activeLengths.count { activeLengths[k] += 1 }
                        asyncEval(next)
                        nextTokensArr = next
                    } else {
                        nextTokensArr = nil
                    }

                    let stepTokens = curTokensArr.asArray(Int32.self)
                    for slotIdx in 0..<activeRows.count {
                        let b = activeRows[slotIdx]
                        if finished[b] { continue }
                        let tok = Int(stepTokens[slotIdx])
                        if eosTokens.contains(tok) {
                            finished[b] = true
                            remaining -= 1
                            continue
                        }
                        generated[b].append(tok)
                        if let trimTo = Self.detectRepetitionTrimLength(generated[b]) {
                            generated[b].removeSubrange(trimTo...)
                            finished[b] = true
                            remaining -= 1
                            continue
                        }
                        if generated[b].count >= dynamicLimits[b] {
                            finished[b] = true
                            remaining -= 1
                        }
                    }
                    if remaining == 0 {
                        if let nextTokensArr { eval(nextTokensArr) }
                        break
                    }
                    guard var nextArr = nextTokensArr else { break }

                    // Dynamic Active Batch Compaction: shed finished rows whenever crossing MLX qmv_wide's
                    // 5-row tile boundary (e.g. >5 -> <=5 halves model weight reads!), dropping >= 2 rows,
                    // or reaching M == 1 (switching to single-row qmv_quad + unmasked decodeNextToken).
                    let oldCount = activeRows.count
                    if remaining < oldCount {
                        let crossesWideTile = ((remaining + 4) / 5) < ((oldCount + 4) / 5)
                        if crossesWideTile || remaining == 1 || (oldCount - remaining) >= 2 {
                            var keepSlots = [Int]()
                            keepSlots.reserveCapacity(remaining)
                            for slotIdx in 0..<oldCount where !finished[activeRows[slotIdx]] {
                                keepSlots.append(slotIdx)
                            }
                            let keepIdx = MLXArray(keepSlots.map(Int32.init))
                            nextArr = MLX.take(nextArr, keepIdx, axis: 0)
                            var evalBatch = [nextArr]
                            evalBatch.reserveCapacity(1 + batchCache.count * 2)
                            for cIdx in batchCache.indices {
                                let st = batchCache[cIdx].state
                                if st.count == 2 {
                                    let ck = MLX.take(st[0], keepIdx, axis: 0)
                                    let cv = MLX.take(st[1], keepIdx, axis: 0)
                                    batchCache[cIdx].state = [ck, cv]
                                    evalBatch.append(ck)
                                    evalBatch.append(cv)
                                }
                            }
                            activeRows = keepSlots.map { activeRows[$0] }
                            activePads = keepSlots.map { activePads[$0] }
                            activeLengths = keepSlots.map { activeLengths[$0] }
                            hasAnyPad = activePads.contains { $0 > 0 }
                            if hasAnyPad, let mask = activeDecodeMask {
                                let cm = MLX.take(mask, keepIdx, axis: 0)
                                activeDecodeMask = cm
                                evalBatch.append(cm)
                            } else {
                                activeDecodeMask = nil
                            }
                            asyncEval(evalBatch)
                        }
                    }

                    curTokensArr = nextArr
                }

                for b in 0..<batchSize {
                    decodedOut[batchIndices[b]] = context.tokenizer.decode(tokenIds: generated[b], skipSpecialTokens: true)
                }
            }

            let preservedSlot: PrefixSlot? = (
                activeSlot.peakOffset <= Self.compactCacheThreshold
                && activeSlot.cache.allSatisfy({ $0.offset == prefixLen })
            ) ? activeSlot : nil
            return (decodedOut, preservedSlot, fast, localHits, localMisses, totalBatched)
        }

        if shouldInitFast {
            fastRunner = resolvedFast
            fastRunnerInitialized = true
        }
        prefixHits += hits
        prefixMisses += misses
        batchedItems += batchCount
        if let slot = returnedSlot {
            storePrefixSlot(slot, for: modeKey)
        }

        if let batchResults {
            decodeCalls += 1
            return batchResults
        }

        // Graceful fallback for non-fused model architectures: translate sequentially.
        var fallback = [String]()
        fallback.reserveCapacity(group.count)
        for item in group {
            decodeCalls += 1
            let out = try await runWithPrefixCache(
                chunk: item.text,
                model: model,
                modelKey: modelKey,
                modeKey: item.modeKey,
                messages: item.messages,
                probeMessagesA: item.probeMessagesA,
                probeMessagesB: item.probeMessagesB,
                additionalContext: item.additionalContext,
                extraEOS: extraEOS,
                isHYMT: isHYMT,
                maxTokens: maxTokens,
                onPartial: nil
            )
            fallback.append(out)
        }
        return fallback
    }

    private func storePrefixSlot(_ slot: PrefixSlot, for modeKey: String) {
        prefixSlots[modeKey] = slot
        prefixLRU.append(modeKey)
        while prefixLRU.count > Self.maxPrefixSlots {
            let evicted = prefixLRU.removeFirst()
            prefixSlots.removeValue(forKey: evicted)
        }
    }

    private static func resolvePromptAndBoundary(
        modelKey: String,
        modeKey: String,
        chunk: String,
        messages: [[String: any Sendable]],
        probeMessagesA: [[String: any Sendable]],
        probeMessagesB: [[String: any Sendable]],
        additionalContext: [String: any Sendable]?,
        tokenizer: Tokenizer
    ) throws -> (promptTokens: [Int], common: Int, verifiedTail: [Int]?, chunkTokens: [Int]?) {
        if let cached = TemplateBoundaryStore.shared.lookup(modelKey: modelKey, modeKey: modeKey),
           let tail = cached.suffixTokens {
            let chunkTokens = tokenizer.encode(text: chunk, addSpecialTokens: false)
            if !chunkTokens.isEmpty {
                var full = [Int]()
                full.reserveCapacity(cached.prefixTokens.count + chunkTokens.count + tail.count)
                full.append(contentsOf: cached.prefixTokens)
                full.append(contentsOf: chunkTokens)
                full.append(contentsOf: tail)
                return (full, cached.prefixTokens.count, tail, chunkTokens)
            }
        }

        let promptTokens = try tokenizeMessages(messages, using: tokenizer, additionalContext: additionalContext)
        guard !promptTokens.isEmpty else { return ([], 0, nil, nil) }

        if let cached = TemplateBoundaryStore.shared.lookup(modelKey: modelKey, modeKey: modeKey),
           promptTokens.count > cached.prefixTokens.count,
           promptTokens.starts(with: cached.prefixTokens) {
            return (promptTokens, cached.prefixTokens.count, cached.suffixTokens, nil)
        }

        let probeA = try tokenizeMessages(probeMessagesA, using: tokenizer, additionalContext: additionalContext)
        let probeB = try tokenizeMessages(probeMessagesB, using: tokenizer, additionalContext: additionalContext)
        let common = min(
            commonPrefixLength(promptTokens, probeA),
            commonPrefixLength(probeA, probeB)
        )
        let suffixLen = commonSuffixLength(probeA, probeB, minIndex: common)
        var verifiedTail: [Int]?
        var verifiedChunk: [Int]?
        if common >= 6 && suffixLen >= 0 && common + suffixLen <= probeA.count && common + suffixLen <= probeB.count {
            let tail = Array(probeA[(probeA.count - suffixLen)...])
            let encA = tokenizer.encode(text: "Hello.", addSpecialTokens: false)
            let encB = tokenizer.encode(text: "你好。", addSpecialTokens: false)
            let midA = Array(probeA[common..<(probeA.count - suffixLen)])
            let midB = Array(probeB[common..<(probeB.count - suffixLen)])
            let encChunk = tokenizer.encode(text: chunk, addSpecialTokens: false)
            if midA == encA && midB == encB
                && promptTokens.count >= common + suffixLen
                && Array(promptTokens[common..<(promptTokens.count - suffixLen)]) == encChunk
                && Array(promptTokens[(promptTokens.count - suffixLen)...]) == tail {
                verifiedTail = tail
                verifiedChunk = encChunk
            }
        }
        if common >= 6 && common < promptTokens.count {
            let fp = TemplateBoundaryStore.shared.fingerprint(for: modelKey)
            TemplateBoundaryStore.shared.store(
                TemplateBoundary(
                    fingerprint: fp,
                    prefixTokens: Array(promptTokens[..<common]),
                    suffixTokens: verifiedTail
                ),
                modelKey: modelKey,
                modeKey: modeKey
            )
        }
        return (promptTokens, common, verifiedTail, verifiedChunk)
    }

    private static func buildPrefixSlot(
        modelKey: String,
        modeKey: String,
        chunk: String,
        promptTokens: [Int],
        common: Int,
        verifiedTail: [Int]?,
        context: ModelContext,
        fast: (any FastTextTranslationRunner)?
    ) throws -> PrefixSlot? {
        // Only cache when there is a meaningful static prefix (>= 6 tokens) and remaining suffix.
        guard common >= 6 && common < promptTokens.count else { return nil }
        let candidateCache = try context.model.newCache(parameters: nil)
        guard !candidateCache.isEmpty && candidateCache.allSatisfy(\.isTrimmable) else { return nil }
        for entry in candidateCache {
            if let simple = entry as? KVCacheSimple { simple.step = kvCacheStep }
        }
        let prefixSlice = Array(promptTokens[..<common])
        let prefixArray = MLXArray(prefixSlice.map { Int32($0) })
        let prefixState: LMOutput.State?
        if let fast {
            // Skip 128k-vocab lm_head completely during static prefix cache warmup.
            fast.prefillOnly(prefixArray, cache: candidateCache)
            prefixState = nil
        } else {
            let prefixInput = LMInput(tokens: prefixArray)
            let prefillResult = try context.model.prepare(prefixInput, cache: candidateCache, state: nil, prefill: .init())
            switch prefillResult {
            case .tokens(let remaining):
                let out = context.model.nextTokenLogits(remaining[text: .newAxis], cache: candidateCache, state: nil)
                prefixState = out.state
            case .logits(let out):
                prefixState = out.state
            }
        }
        eval(candidateCache)
        guard candidateCache.allSatisfy({ $0.offset == common }) else { return nil }
        return PrefixSlot(
            key: modeKey,
            prefixTokens: prefixSlice,
            suffixTokens: verifiedTail,
            cache: candidateCache,
            state: prefixState
        )
    }

    /// Detects consecutive n-gram repetition loops (`period = 1...16`) in generated token IDs.
    /// Returns the trimmed prefix length (keeping one copy of the phrase) when a loop is confirmed.
    static func detectRepetitionTrimLength(_ tokens: [Int]) -> Int? {
        let n = tokens.count
        guard n >= 6 else { return nil }
        // Fast check for single-token spam (6 identical tokens in a row).
        let last = tokens[n - 1]
        if tokens[n - 2] == last && tokens[n - 3] == last
            && tokens[n - 4] == last && tokens[n - 5] == last && tokens[n - 6] == last {
            return n - 5
        }
        // Check phrase cycles of length 2...16 repeating >= 3 times consecutively (or 4x for len 2).
        let maxPeriod = min(16, n / 3)
        if maxPeriod >= 2 {
            for period in 2...maxPeriod {
                let requiredRepeats = period <= 2 ? 4 : 3
                let span = period * requiredRepeats
                guard n >= span else { continue }
                let start = n - span
                var matched = true
                for offset in 0..<(span - period) {
                    if tokens[start + offset] != tokens[start + offset + period] {
                        matched = false
                        break
                    }
                }
                if matched {
                    return start + period
                }
            }
        }
        return nil
    }

    /// Strips accidental `<think>...</think>` blocks or trailing turn markers emitted by non-HY-MT models.
    static func cleanOutput(_ raw: String, isHYMT: Bool) -> String {
        var text = raw
        if !isHYMT, text.contains("<think>") {
            if let endRange = text.range(of: "</think>") {
                text = String(text[endRange.upperBound...])
            } else if let startRange = text.range(of: "<think>") {
                text = String(text[..<startRange.lowerBound])
            }
        }
        if let eot = text.range(of: "<end_of_turn>") {
            text = String(text[..<eot.lowerBound])
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func tokenizeMessages(
        _ messages: [[String: any Sendable]],
        using tokenizer: Tokenizer,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            if let additionalContext {
                return try tokenizer.applyChatTemplate(messages: messages, tools: nil, additionalContext: additionalContext)
            }
            return try tokenizer.applyChatTemplate(messages: messages)
        } catch {
            // Automatic NoSystemMessage fallback for Hub checkpoints (Gemma, Gemma2, Gemma3, Mistral)
            // whose Jinja chat_template rejects `"role": "system"`.
            guard messages.count >= 2,
                  (messages[0]["role"] as? String) == "system",
                  let sys = messages[0]["content"] as? String,
                  (messages[1]["role"] as? String) == "user",
                  let usr = messages[1]["content"] as? String else {
                throw error
            }
            var folded: [[String: any Sendable]] = [["role": "user", "content": sys + "\n\n" + usr]]
            if messages.count > 2 {
                folded.append(contentsOf: messages.dropFirst(2))
            }
            if let additionalContext {
                return try tokenizer.applyChatTemplate(messages: folded, tools: nil, additionalContext: additionalContext)
            }
            return try tokenizer.applyChatTemplate(messages: folded)
        }
    }

    private static func eosTokenIDs(for context: ModelContext, extra: Set<Int>) -> Set<Int> {
        var ids = context.configuration.eosTokenIds.union(extra)
        if let eos = context.tokenizer.eosTokenId { ids.insert(eos) }
        for token in context.configuration.extraEOSTokens {
            if let id = context.tokenizer.convertTokenToId(token) { ids.insert(id) }
        }
        let unk = context.tokenizer.unknownTokenId
        for turnEnd in ["<end_of_turn>", "<turn|>", "<|eot_id|>", "<|im_end|>"] {
            if let id = context.tokenizer.convertTokenToId(turnEnd), id != unk {
                ids.insert(id)
            }
        }
        return ids
    }

    private static func commonPrefixLength(_ a: [Int], _ b: [Int]) -> Int {
        let limit = min(a.count, b.count)
        var i = 0
        while i < limit && a[i] == b[i] { i += 1 }
        return i
    }

    private static func commonSuffixLength(_ a: [Int], _ b: [Int], minIndex: Int) -> Int {
        let maxLen = min(a.count - minIndex, b.count - minIndex)
        guard maxLen > 0 else { return 0 }
        var len = 0
        while len < maxLen && a[a.count - 1 - len] == b[b.count - 1 - len] {
            len += 1
        }
        return len
    }

    private func touchResultKey(_ key: ResultKey) {
        if let idx = resultOrder.firstIndex(of: key) {
            resultOrder.remove(at: idx)
            resultOrder.append(key)
        }
    }

    private func storeResult(_ value: String, for key: ResultKey) {
        guard !value.isEmpty else { return }
        let cost = key.text.utf8.count + value.utf8.count
        guard cost <= Self.maxResultBytes / 4 else { return }
        if let old = results.removeValue(forKey: key) {
            resultBytes -= key.text.utf8.count + old.utf8.count
            resultOrder.removeAll { $0 == key }
        }
        while resultOrder.count >= Self.maxResultEntries || resultBytes + cost > Self.maxResultBytes {
            guard let oldest = resultOrder.first else { break }
            resultOrder.removeFirst()
            if let evicted = results.removeValue(forKey: oldest) {
                resultBytes -= oldest.text.utf8.count + evicted.utf8.count
            }
        }
        results[key] = value
        resultOrder.append(key)
        resultBytes += cost
    }

    private static func genericInstructions(for text: String, target: String, written: Bool) -> String {
        wordTokenizer.string = text
        let words = wordTokenizer.tokens(for: text.startIndex..<text.endIndex)
        if words.count == 1, text[words[0]].contains(where: \.isLetter) {
            return "You are a bilingual dictionary. Translate the user's word into \(target) "
                + "in its usual conversational sense. Output just the word or short phrase."
        }
        if written {
            return "Translate the following text accurately into \(target). Do not summarize. "
                + "Render negative statements as negative; retain the complete subject and all named entities. "
                + "Output only the translation."
        }
        return "Translate the following source subtitle into \(target). "
            + "Output only the translation, preserving names, numbers and meaning. "
            + "Translate every sentence in order. Keep times, locations and dates exactly as stated."
    }

    /// Transfers a non-Sendable KV cache slot into `ModelContainer.perform`'s serial isolation boundary.
    private final class SendableSlotBox: @unchecked Sendable {
        private var slot: PrefixSlot?
        init(_ slot: PrefixSlot?) { self.slot = slot }
        func consume() -> PrefixSlot? {
            defer { slot = nil }
            return slot
        }
    }
}
