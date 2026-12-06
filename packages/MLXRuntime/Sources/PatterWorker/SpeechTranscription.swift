import Accelerate
import CryptoKit
import Foundation
import MLX
import MLXAudioCore
import MLXAudioSTT
import Tokenizers

final class SpeechTranscription {
    private var scopes: [String: [SHA256.Digest: ASRTranscript]] = [:]
    private var recent = [String]()
    private(set) var cacheHits = 0
    private(set) var decoderCalls = 0

    // Cached per-model prompt token template, fused runner, & reusable KV cache to eliminate
    // per-utterance BPE regex overhead, GPU->CPU syncs, and Metal KV buffer reallocations.
    private var cachedModelID: ObjectIdentifier?
    private var promptPrefixTokens: [Int32] = []
    private var promptSuffixTokens: [Int32] = []
    private var fastRunner: FastQwen3ASRRunner?
    private var reusableCache: [KVCache]?
    private var reusableCachePeak = 0

    private static let eosTokenIDs: Set<Int> = [151645, 151643]
    private static let compactCacheThreshold = 512

    func finish(_ scope: String?) {
        guard let scope else { return }
        scopes.removeValue(forKey: scope)
        recent.removeAll { $0 == scope }
    }

    func clearTransientCaches() {
        reusableCache = nil
        reusableCachePeak = 0
    }

    func resetModelState() {
        cachedModelID = nil
        promptPrefixTokens.removeAll()
        promptSuffixTokens.removeAll()
        fastRunner = nil
        clearTransientCaches()
    }

    func run(
        _ model: Qwen3ASRModel,
        audio: MLXArray,
        samples: [Float]? = nil,
        scope: String?,
        onPartialText: ((String) -> Void)? = nil
    ) -> ASRTranscript {
        // Longer pauses often separate speakers and languages. Decode both sides independently
        // so the first language token does not force every later sentence into that language.
        // Scoped live drafts cut at >= 2.0s (32,000 samples) across >= 250ms pauses so growing
        // drafts reuse completed prefix segments instead of re-decoding the entire utterance.
        let count = audio.dim(0)
        let alignedSamples = samples?.count == count ? samples : nil
        if count < 80_000 && scope == nil {
            return decode(model, audio: audio, samples: alignedSamples, onPartialText: onPartialText)
        }
        let pcm = alignedSamples ?? audio.asType(.float32).asArray(Float.self)
        if let scope {
            recent.removeAll { $0 == scope }
            recent.append(scope)
            if recent.count > 16 { scopes.removeValue(forKey: recent.removeFirst()) }
        }
        func recognize(_ range: Range<Int>, partialPrefix: String = "") -> ASRTranscript {
            let key = scope.map { _ in
                pcm.withUnsafeBufferPointer { buffer -> SHA256.Digest in
                    let bytes = UnsafeRawBufferPointer(UnsafeBufferPointer(rebasing: buffer[range]))
                    var hash = SHA256()
                    hash.update(bufferPointer: bytes)
                    return hash.finalize()
                }
            }
            if let scope, let key, let previous = scopes[scope]?[key] {
                cacheHits += 1
                return previous
            }
            let chunk = range.count == count ? audio : audio[range]
            let chunkSamples = range.count == count ? pcm : Array(pcm[range])
            let chunkPartial: ((String) -> Void)? = onPartialText.map { emitPartial in
                { partial in
                    if partialPrefix.isEmpty {
                        emitPartial(partial)
                    } else {
                        emitPartial(partialPrefix + " " + partial)
                    }
                }
            }
            let result = decode(model, audio: chunk, samples: chunkSamples, onPartialText: chunkPartial)
            if let scope, let key {
                if scopes[scope, default: [:]].count >= 32 { scopes[scope] = [:] }
                scopes[scope, default: [:]][key] = result
            }
            return result
        }

        let minSplitSamples = scope != nil ? 32_000 : 80_000
        guard count >= minSplitSamples else { return recognize(0..<count) }
        let minPauseSamples = scope != nil ? 4_000 : 7_680
        let minSegmentSamples = scope != nil ? 10_000 : 12_000
        let minTailSamples = scope != nil ? 4_800 : 6_400

        var cuts = [0]
        var quietStart: Int?
        let window = 320
        pcm.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for offset in stride(from: 0, through: count - window, by: window) {
                var rms = Float.zero
                vDSP_rmsqv(base + offset, 1, &rms, vDSP_Length(window))
                if rms < 0.002 {
                    if quietStart == nil { quietStart = offset }
                } else if let start = quietStart {
                    if offset - start >= minPauseSamples,
                       start - (cuts.last ?? 0) >= minSegmentSamples,
                       count - offset >= minTailSamples {
                        cuts.append((start + offset) / 2)
                    }
                    quietStart = nil
                }
            }
        }
        guard cuts.count > 1 else { return recognize(0..<count) }
        cuts.append(count)
        var segments = [ASRTranscript]()
        var runningPrefix = ""
        for (start, end) in zip(cuts, cuts.dropFirst()) {
            let seg = recognize(start..<end, partialPrefix: runningPrefix)
            segments.append(seg)
            let segText = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !segText.isEmpty {
                runningPrefix = runningPrefix.isEmpty ? segText : runningPrefix + " " + segText
                onPartialText?(runningPrefix)
            }
        }
        return ASRTranscript.joined(segments)
    }

    private func ensurePromptTemplate(for model: Qwen3ASRModel) -> Bool {
        let modelID = ObjectIdentifier(model)
        if cachedModelID == modelID && !promptPrefixTokens.isEmpty && !promptSuffixTokens.isEmpty {
            return true
        }
        guard let tokenizer = model.tokenizer else { return false }
        let prefix = "<|im_start|>system\n<|im_end|>\n<|im_start|>user\n<|audio_start|>"
        let suffix = "<|audio_end|><|im_end|>\n<|im_start|>assistant\n"
        promptPrefixTokens = tokenizer.encode(text: prefix).map(Int32.init)
        promptSuffixTokens = tokenizer.encode(text: suffix).map(Int32.init)
        cachedModelID = modelID
        reusableCache = nil
        reusableCachePeak = 0
        if !promptPrefixTokens.isEmpty && !promptSuffixTokens.isEmpty {
            fastRunner = FastQwen3ASRRunner(
                wrapping: model,
                prefixTokens: promptPrefixTokens,
                suffixTokens: promptSuffixTokens
            )
        } else {
            fastRunner = nil
        }
        return !promptPrefixTokens.isEmpty && !promptSuffixTokens.isEmpty
    }

    private func obtainCache(for model: Qwen3ASRModel) -> [KVCache] {
        if let existing = reusableCache, existing.allSatisfy({ $0.offset == 0 }) {
            return existing
        }
        let created = model.makeCache()
        for entry in created {
            if let simple = entry as? KVCacheSimple { simple.step = 128 }
        }
        reusableCache = created
        reusableCachePeak = 0
        return created
    }

    private func releaseCache(_ cache: [KVCache]) {
        let used = cache.first?.offset ?? 0
        reusableCachePeak = max(reusableCachePeak, used)
        if reusableCachePeak > Self.compactCacheThreshold {
            // Reclaim oversized buffers after unusually long clips.
            reusableCache = nil
            reusableCachePeak = 0
            return
        }
        if used > 0 {
            _ = trimPromptCache(cache, numTokens: used)
        }
        if !cache.allSatisfy({ $0.offset == 0 }) {
            reusableCache = nil
            reusableCachePeak = 0
        }
    }

    /// Integer equivalent of `getFeatExtractOutputLengths` without a GPU tensor roundtrip.
    private static func featExtractOutputLength(_ numFrames: Int) -> Int {
        let leave = numFrames % 100
        let feat = (leave - 1) >= 0 ? (leave - 1) / 2 + 1 : 0
        let step2 = (feat - 1) >= 0 ? (feat - 1) / 2 + 1 : 0
        let step3 = (step2 - 1) >= 0 ? (step2 - 1) / 2 + 1 : 0
        return step3 + (numFrames / 100) * 13
    }

    private func decode(
        _ model: Qwen3ASRModel,
        audio: MLXArray,
        samples: [Float]? = nil,
        onPartialText: ((String) -> Void)? = nil
    ) -> ASRTranscript {
        let sampleCount = audio.dim(0)
        // Chunk clips > 30 s into bounded 28 s windows so FastQwen3ASRRunner handles every length safely.
        if sampleCount > 16_000 * 30 {
            let chunkLen = 16_000 * 28
            var parts = [ASRTranscript]()
            var offset = 0
            while offset < sampleCount {
                let end = min(sampleCount, offset + chunkLen)
                let sliceSamples = samples.map { Array($0[offset..<end]) }
                parts.append(decode(model, audio: audio[offset..<end], samples: sliceSamples, onPartialText: nil))
                offset = end
            }
            return ASRTranscript.joined(parts)
        }

        decoderCalls += 1
        guard let tokenizer = model.tokenizer, ensurePromptTemplate(for: model) else {
            let result = model.generate(audio: audio, maxTokens: 256, temperature: 0)
            return ASRTranscript.decode(result.text, reported: result.language, supported: model.config.supportLanguages)
        }

        let cache = obtainCache(for: model)
        defer { releaseCache(cache) }
        let fast = fastRunner

        // Scope prefill intermediates (mel spectrogram, audio embeddings)
        // so Metal frees them immediately before the autoregressive decode loop begins.
        var currentTokenArr: MLXArray = {
            var working = audio
            if let pcm = samples, pcm.count == sampleCount, sampleCount >= 320 {
                var rms: Float = 0
                vDSP_rmsqv(pcm, 1, &rms, vDSP_Length(sampleCount))
                if rms > 0.002 && rms < 0.035 {
                    var maxAbs: Float = 0
                    vDSP_maxmgv(pcm, 1, &maxAbs, vDSP_Length(sampleCount))
                    let gain = min(0.065 / rms, 0.92 / max(maxAbs, 1e-6))
                    if gain > 1.05 { working = audio * gain }
                }
            }

            let paddedAudio: MLXArray
            if sampleCount < 16_000 {
                paddedAudio = MLX.padded(working, widths: [IntOrPair((0, 16_000 - sampleCount))])
            } else {
                paddedAudio = working
            }

            let firstToken: MLXArray
            if let fast {
                // Zero-sync cached Mel + GPU audio merge + last-token-only 151k lm_head + fused 28-layer backbone.
                firstToken = fast.prefillAudioAndFirstToken(paddedAudio, cache: cache)
            } else {
                let melSpec = MLXAudioCore.computeMelSpectrogram(
                    audio: paddedAudio,
                    sampleRate: 16_000,
                    nFft: 400,
                    hopLength: 160,
                    nMels: model.config.audioConfig.numMelBins,
                    melScale: .slaney,
                    hannPeriodic: true
                )
                let numFrames = melSpec.dim(0)
                let numAudioTokens = Self.featExtractOutputLength(numFrames)
                let inputFeatures = melSpec.transposed(1, 0).expandedDimensions(axis: 0)
                var tokenIDs = [Int32]()
                tokenIDs.reserveCapacity(promptPrefixTokens.count + numAudioTokens + promptSuffixTokens.count)
                tokenIDs.append(contentsOf: promptPrefixTokens)
                let audioPadID = Int32(model.config.audioTokenId)
                for _ in 0..<numAudioTokens { tokenIDs.append(audioPadID) }
                tokenIDs.append(contentsOf: promptSuffixTokens)
                let inputIds = MLXArray(tokenIDs).expandedDimensions(axis: 0)

                let firstLogits = model(
                    inputIds: inputIds,
                    inputFeatures: inputFeatures,
                    featureAttentionMask: nil,
                    cache: cache
                )
                firstToken = firstLogits[0..., -1, 0...].argMax(axis: -1)
            }
            asyncEval(firstToken)
            return firstToken
        }()

        let audioSeconds = Double(max(sampleCount, 16_000)) / 16_000.0
        let maxTokens = min(256, max(40, Int(ceil(audioSeconds * 12.0)) + 24))

        var generated = [Int]()
        generated.reserveCapacity(min(maxTokens, 96))
        var emittedFirstASRPartial = false
        var lastASRPartialCount = 0

        // True 1-step GPU/CPU async pipeline: submit step t+1 directly from GPU tensor
        // `currentTokenArr` BEFORE reading step t back to CPU, eliminating inter-token GPU stalls.
        for index in 0..<maxTokens {
            let nextTokenArr: MLXArray?
            if index + 1 < maxTokens {
                let next: MLXArray
                if let fast {
                    next = fast.decodeNextToken(currentTokenArr, cache: cache)
                } else {
                    let nextLogits = model(inputIds: currentTokenArr.reshaped(1, 1), cache: cache)
                    next = nextLogits[0..., -1, 0...].argMax(axis: -1)
                }
                asyncEval(next)
                nextTokenArr = next
            } else {
                nextTokenArr = nil
            }
            let token = currentTokenArr.item(Int.self)
            if Self.eosTokenIDs.contains(token) { break }
            generated.append(token)

            // Stream early ASR words progressively once past the ~3-token `language X<asr_text>` header.
            if let onPartialText, generated.count >= 5,
               (!emittedFirstASRPartial || generated.count - lastASRPartialCount >= 6) {
                let rawPartial = tokenizer.decode(tokens: generated)
                let decoded = ASRTranscript.decode(rawPartial, reported: nil, supported: model.config.supportLanguages)
                let clean = decoded.text
                    .replacingOccurrences(of: "\u{FFFD}", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty && (emittedFirstASRPartial || !rawPartial.contains("\u{FFFD}")) {
                    emittedFirstASRPartial = true
                    lastASRPartialCount = generated.count
                    onPartialText(clean)
                }
            }

            if generated.count >= 24 && Set(generated.suffix(24)).count <= 3 { break }
            if let nextTokenArr { currentTokenArr = nextTokenArr }
        }

        let rawText = tokenizer.decode(tokens: generated)
        return ASRTranscript.decode(rawText, reported: nil, supported: model.config.supportLanguages)
    }
}
