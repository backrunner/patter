import Foundation
import MLX
import MLXLMCommon
import NaturalLanguage

/// High-throughput, low-memory local translation engine with:
/// 1. Token-exact KV prompt prefix caching (in-place `trimPromptCache` rewind, zero per-utterance KV reallocation)
/// 2. Bounded LRU translation result cache (instant 0 ms repeat hits)
/// 3. Dynamic max-token capping proportional to source length
final class TranslationEngine {
    private struct ResultKey: Hashable {
        let modelKey: String
        let target: String
        let source: String
        let written: Bool
        let text: String
    }

    private final class PrefixSlot: @unchecked Sendable {
        let key: String
        let prefixTokens: [Int]
        let suffixTokens: [Int]?
        var cache: [KVCache]
        var state: LMOutput.State?
        var peakOffset: Int

        init(key: String, prefixTokens: [Int], suffixTokens: [Int]?, cache: [KVCache], state: LMOutput.State?) {
            self.key = key
            self.prefixTokens = prefixTokens
            self.suffixTokens = suffixTokens
            self.cache = cache
            self.state = state
            self.peakOffset = prefixTokens.count
        }
    }

    private static let maxPrefixSlots = 4
    private static let compactCacheThreshold = 512
    private static let maxResultEntries = 512
    private static let maxResultBytes = 512 * 1024

    // Reused tokenizer on the worker's serial loop.
    private nonisolated(unsafe) static let wordTokenizer = NLTokenizer(unit: .word)

    private var prefixSlots: [String: PrefixSlot] = [:]
    private var prefixLRU: [String] = []
    private var prefixModelID: ObjectIdentifier?
    private var fastRunner: FastHunyuanRunner?
    private var fastRunnerInitialized = false

    private var results: [ResultKey: String] = [:]
    private var resultOrder: [ResultKey] = []
    private var resultBytes = 0

    private(set) var resultCacheHits = 0
    private(set) var prefixHits = 0
    private(set) var prefixMisses = 0
    private(set) var decodeCalls = 0

    func clearAll() {
        prefixSlots.removeAll()
        prefixLRU.removeAll()
        prefixModelID = nil
        fastRunner = nil
        fastRunnerInitialized = false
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
        // Keep at most the most recently used prefix slot (2-4 MiB) under warning pressure.
        while prefixLRU.count > 1 {
            let oldest = prefixLRU.removeFirst()
            prefixSlots.removeValue(forKey: oldest)
        }
    }

    func translate(
        _ chunk: String,
        target: String,
        source: String?,
        model: ModelContainer,
        modelKey: String,
        hymtVariant: HYMTAdapter.Variant?,
        written: Bool,
        maxTokens: Int = 512,
        onPartial: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        let effectiveSource = source ?? LanguageDetection.dominantName(chunk)
        let cacheKey = ResultKey(
            modelKey: modelKey,
            target: target,
            source: hymtVariant != nil ? (effectiveSource.flatMap { HYMTAdapter.language($0, variant: hymtVariant!)?.isChinese == true ? "zh" : "other" } ?? "other") : "",
            written: written,
            text: chunk
        )
        if let cached = results[cacheKey] {
            resultCacheHits += 1
            touchResultKey(cacheKey)
            return cached
        }

        let currentModelID = ObjectIdentifier(model)
        if prefixModelID != currentModelID {
            prefixSlots.removeAll()
            prefixLRU.removeAll()
            prefixModelID = currentModelID
            fastRunner = nil
            fastRunnerInitialized = false
        }

        let modeKey: String
        let messages: [[String: String]]
        let probeMessagesA: [[String: String]]
        let probeMessagesB: [[String: String]]
        let additionalContext: [String: any Sendable]?

        if let variant = hymtVariant {
            let prefix = try HYMTAdapter.promptPrefix(target: target, source: effectiveSource, variant: variant)
            modeKey = "hymt:\(variant.rawValue):\(prefix)"
            messages = [["role": "user", "content": prefix + chunk]]
            probeMessagesA = [["role": "user", "content": prefix + "Hello."]]
            probeMessagesB = [["role": "user", "content": prefix + "你好。"]]
            additionalContext = ["add_generation_prompt": variant.addGenerationPrompt]
        } else {
            let instructions = Self.genericInstructions(for: chunk, target: target, written: written)
            modeKey = "generic:\(instructions)"
            messages = [
                ["role": "system", "content": instructions],
                ["role": "user", "content": chunk],
            ]
            probeMessagesA = [
                ["role": "system", "content": instructions],
                ["role": "user", "content": "Hello."],
            ]
            probeMessagesB = [
                ["role": "system", "content": instructions],
                ["role": "user", "content": "你好。"],
            ]
            additionalContext = nil
        }

        decodeCalls += 1
        let output = try await runWithPrefixCache(
            chunk: chunk,
            model: model,
            modeKey: modeKey,
            messages: messages,
            probeMessagesA: probeMessagesA,
            probeMessagesB: probeMessagesB,
            additionalContext: additionalContext,
            maxTokens: maxTokens,
            onPartial: onPartial
        )

        storeResult(output, for: cacheKey)
        return output
    }

    private func runWithPrefixCache(
        chunk: String,
        model: ModelContainer,
        modeKey: String,
        messages: [[String: String]],
        probeMessagesA: [[String: String]],
        probeMessagesB: [[String: String]],
        additionalContext: [String: any Sendable]?,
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
        let (decoded, returnedSlot, hit, resolvedFast): (String, PrefixSlot?, Bool, FastHunyuanRunner?) = try await model.perform { context in
            let fast = existingFast ?? (shouldInitFast ? FastHunyuanRunner(wrapping: context.model) : nil)
            var slot = box.consume()
            var prefixHit = false
            var suffixTokens = [Int]()

            // Fast path: when both prefix & trailing chat-template suffix are verified-safe,
            // bypass Jinja chat-template rendering completely and tokenize ONLY the raw utterance text.
            if let candidate = slot,
               let tail = candidate.suffixTokens,
               candidate.cache.allSatisfy({ $0.isTrimmable && $0.offset == candidate.prefixTokens.count }) {
                let chunkTokens = context.tokenizer.encode(text: chunk, addSpecialTokens: false)
                if !chunkTokens.isEmpty {
                    suffixTokens = chunkTokens + tail
                    prefixHit = true
                }
            }

            if !prefixHit {
                let promptTokens = try Self.tokenizeMessages(messages, using: context.tokenizer, additionalContext: additionalContext)
                guard !promptTokens.isEmpty else { return ("", slot, false, fast) }

                if let candidate = slot,
                   promptTokens.count > candidate.prefixTokens.count,
                   promptTokens.starts(with: candidate.prefixTokens),
                   candidate.cache.allSatisfy({ $0.isTrimmable && $0.offset == candidate.prefixTokens.count }) {
                    prefixHit = true
                    suffixTokens = Array(promptTokens[candidate.prefixTokens.count...])
                } else {
                    slot = nil
                    let probeA = try Self.tokenizeMessages(probeMessagesA, using: context.tokenizer, additionalContext: additionalContext)
                    let probeB = try Self.tokenizeMessages(probeMessagesB, using: context.tokenizer, additionalContext: additionalContext)
                    let common = min(
                        Self.commonPrefixLength(promptTokens, probeA),
                        Self.commonPrefixLength(probeA, probeB)
                    )
                    // Verify whether the chat template cleanly isolates chunk tokens between fixed prefix & suffix.
                    let suffixLen = Self.commonSuffixLength(probeA, probeB, minIndex: common)
                    var verifiedTail: [Int]?
                    if common >= 6 && suffixLen >= 0 && common + suffixLen <= probeA.count && common + suffixLen <= probeB.count {
                        let tail = Array(probeA[(probeA.count - suffixLen)...])
                        let encA = context.tokenizer.encode(text: "Hello.", addSpecialTokens: false)
                        let encB = context.tokenizer.encode(text: "你好。", addSpecialTokens: false)
                        let midA = Array(probeA[common..<(probeA.count - suffixLen)])
                        let midB = Array(probeB[common..<(probeB.count - suffixLen)])
                        let encChunk = context.tokenizer.encode(text: chunk, addSpecialTokens: false)
                        if midA == encA && midB == encB
                            && promptTokens.count >= common + suffixLen
                            && Array(promptTokens[common..<(promptTokens.count - suffixLen)]) == encChunk
                            && Array(promptTokens[(promptTokens.count - suffixLen)...]) == tail {
                            verifiedTail = tail
                        }
                    }

                    // Only cache when there is a meaningful static prefix (>= 6 tokens) and remaining suffix.
                    if common >= 6 && common < promptTokens.count {
                        let candidateCache = try context.model.newCache(parameters: nil)
                        if !candidateCache.isEmpty && candidateCache.allSatisfy(\.isTrimmable) {
                            for entry in candidateCache {
                                if let simple = entry as? KVCacheSimple { simple.step = 128 }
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
                            if candidateCache.allSatisfy({ $0.offset == common }) {
                                slot = PrefixSlot(
                                    key: modeKey,
                                    prefixTokens: prefixSlice,
                                    suffixTokens: verifiedTail,
                                    cache: candidateCache,
                                    state: prefixState
                                )
                            }
                        }
                    }
                    suffixTokens = slot.map { Array(promptTokens[$0.prefixTokens.count...]) } ?? promptTokens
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
                    if let simple = entry as? KVCacheSimple { simple.step = 128 }
                }
                activeState = nil
            }

            // Cap output tokens tightly relative to the source chunk length to prevent runaway stalls.
            let dynamicMax = min(maxTokens, max(48, suffixTokens.count * 3 + 28))
            let eosTokens = Self.eosTokenIDs(for: context)

            // Direct zero-bubble GPU-pipelined greedy decode loop:
            // Uses fused FastHunyuanRunner when available (last-token-only prefill lm_head,
            // fused QKV + GateUp + SwiGLU + AddRMSNorm) and submits step t+1 BEFORE reading step t on CPU.
            var currentState = activeState
            let suffixArray = MLXArray(suffixTokens.map { Int32($0) })
            var currentTokenArr: MLXArray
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

            var generated = [Int]()
            generated.reserveCapacity(min(dynamicMax, 96))
            var emittedFirstPartial = false
            var lastPartialCount = 0

            for step in 0..<dynamicMax {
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
                    asyncEval(next)
                    nextTokenArr = next
                } else {
                    nextTokenArr = nil
                }

                let token = currentTokenArr.item(Int.self)
                if eosTokens.contains(token) { break }
                generated.append(token)

                // True Token-1/2 streaming TTFT: emit the very first complete valid UTF-8 token
                // immediately instead of waiting for token 4, then refresh every 4 tokens.
                if let onPartial, (!emittedFirstPartial || generated.count - lastPartialCount >= 4) {
                    let rawPartial = context.tokenizer.decode(tokenIds: generated, skipSpecialTokens: true)
                    let cleaned = rawPartial
                        .replacingOccurrences(of: "\u{FFFD}", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty && (emittedFirstPartial || !rawPartial.contains("\u{FFFD}")) {
                        emittedFirstPartial = true
                        lastPartialCount = generated.count
                        onPartial(cleaned)
                    }
                }

                // O(1) trailing repetition loop guard (replaces expensive 128k-vocab repetition penalty).
                if generated.count >= 24 && Set(generated.suffix(24)).count <= 4 { break }
                if let nextTokenArr { currentTokenArr = nextTokenArr }
            }

            let text = context.tokenizer.decode(tokenIds: generated, skipSpecialTokens: true)

            // Rewind the reusable KV cache back to the cached prefix boundary in O(1) without reallocating.
            var preservedSlot: PrefixSlot?
            if let slot {
                let currentOffset = slot.cache.first?.offset ?? 0
                slot.peakOffset = max(slot.peakOffset, currentOffset)
                let extra = currentOffset - slot.prefixTokens.count
                if extra >= 0 && slot.peakOffset <= Self.compactCacheThreshold {
                    if extra > 0 {
                        let trimmed = trimPromptCache(slot.cache, numTokens: extra)
                        if trimmed == extra && slot.cache.allSatisfy({ $0.offset == slot.prefixTokens.count }) {
                            preservedSlot = slot
                        }
                    } else if slot.cache.allSatisfy({ $0.offset == slot.prefixTokens.count }) {
                        preservedSlot = slot
                    }
                }
            }
            return (text, preservedSlot, prefixHit, fast)
        }

        if shouldInitFast {
            fastRunner = resolvedFast
            fastRunnerInitialized = true
        }
        if hit { prefixHits += 1 } else { prefixMisses += 1 }
        if let slot = returnedSlot {
            prefixSlots[modeKey] = slot
            prefixLRU.append(modeKey)
            while prefixLRU.count > Self.maxPrefixSlots {
                let evicted = prefixLRU.removeFirst()
                prefixSlots.removeValue(forKey: evicted)
            }
        }
        return decoded
    }

    private static func tokenizeMessages(
        _ messages: [[String: String]],
        using tokenizer: Tokenizer,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        if let additionalContext {
            return try tokenizer.applyChatTemplate(messages: messages, tools: nil, additionalContext: additionalContext)
        }
        return try tokenizer.applyChatTemplate(messages: messages)
    }

    private static func eosTokenIDs(for context: ModelContext) -> Set<Int> {
        var ids = context.configuration.eosTokenIds
        if let eos = context.tokenizer.eosTokenId { ids.insert(eos) }
        for extra in context.configuration.extraEOSTokens {
            if let id = context.tokenizer.convertTokenToId(extra) { ids.insert(id) }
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
