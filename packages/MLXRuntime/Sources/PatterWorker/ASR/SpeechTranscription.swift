import Accelerate
import CryptoKit
import Foundation
import MLX
import MLXAudioCore
import MLXAudioSTT
import Tokenizers
import PatterLanguageKit

final class SpeechTranscription {
    private var scopes: [String: [SHA256.Digest: ASRTranscript]] = [:]
    private var recent = [String]()
    private(set) var cohereFastCalls = 0
    private(set) var cacheHits = 0
    private(set) var decoderCalls = 0
    private(set) var specVerifiedTokens = 0

    // Cached per-model Qwen3-ASR prompt token template, fused runner, & reusable KV cache to eliminate
    // per-utterance BPE regex overhead, GPU->CPU syncs, and Metal KV buffer reallocations.
    private var cachedModelID: ObjectIdentifier?
    private var promptPrefixTokens: [Int32] = []
    private var promptSuffixTokens: [Int32] = []
    private var qwen3Lookahead: GreedyLookahead?
    private var fastRunner: FastQwen3ASRRunner?
    private var reusableCache: [KVCache]?
    private var reusableCachePrefixLen = 0
    private var reusableCachePeak = 0
    private var qwen3AudioScopes: [String: FastQwen3ASRRunner.IncrementalAudioCache] = [:]

    // Per-scope true incremental streaming sessions for Voxtral Mini 4B Realtime.
    private enum VoxtralSessionHandle {
        case fast(FastVoxtralStreamSession)
        case fallback(VoxtralRealtimeStreamSession)

        var isFinished: Bool {
            switch self {
            case .fast(let s): return s.isFinished
            case .fallback(let s): return s.isFinished
            }
        }
        var text: String {
            switch self {
            case .fast(let s): return s.text
            case .fallback(let s): return s.text
            }
        }
        func step(_ samples: [Float], onPartial: ((String) -> Void)? = nil) {
            switch self {
            case .fast(let s): _ = s.step(samples, onPartial: onPartial)
            case .fallback(let s): _ = s.step(samples)
            }
        }
        func finish(onPartial: ((String) -> Void)? = nil) {
            switch self {
            case .fast(let s): _ = s.finish(onPartial: onPartial)
            case .fallback(let s): _ = s.finish()
            }
        }
    }
    private struct VoxtralScopeState {
        let session: VoxtralSessionHandle
        var fedSamples: Int
        var prefixDigest: SHA256.Digest
    }
    private var voxtralScopes: [String: VoxtralScopeState] = [:]
    private var voxtralRecent = [String]()

    // Reusable static-prefix KV cache (long-form) & per-scope persistent chunk sessions (streaming) for VibeVoice-ASR.
    private struct VibeVoiceScopeState {
        var cache: [any MLXAudioCore.KVCache]
        var consumedSamples24k: Int
        var committedRawText: String
        var prefixDigest: SHA256.Digest
    }
    private struct VibeVoiceResampleCache {
        var raw16kCount: Int
        var raw16kDigest: SHA256.Digest
        var resampled24k: [Float]
    }
    private var vibeVoiceResampleScopes: [String: VibeVoiceResampleCache] = [:]
    private var vibeVoiceScopes: [String: VibeVoiceScopeState] = [:]
    private var vibeVoiceRecent = [String]()
    private var vibeVoiceLongFormRunnerID: ObjectIdentifier?
    private var vibeVoiceLongFormCache: [any MLXAudioCore.KVCache]?
    private var vibeVoiceLongFormPrefixLen = 0
    private var vibeVoiceLongFormPeak = 0

    private static let eosTokenIDs: Set<Int> = [151645, 151643]
    private static let compactCacheThreshold = 512
    private static let vibeVoiceStreamingMaxCacheTokens = 1024

    func finish(_ scope: String?) {
        guard let scope else { return }
        scopes.removeValue(forKey: scope)
        recent.removeAll { $0 == scope }
        qwen3AudioScopes.removeValue(forKey: scope)
        voxtralScopes.removeValue(forKey: scope)
        voxtralRecent.removeAll { $0 == scope }
        vibeVoiceResampleScopes.removeValue(forKey: scope)
        vibeVoiceScopes.removeValue(forKey: scope)
        vibeVoiceRecent.removeAll { $0 == scope }
    }

    func clearTransientCaches() {
        reusableCache = nil
        reusableCachePrefixLen = 0
        reusableCachePeak = 0
        qwen3AudioScopes.removeAll()
        voxtralScopes.removeAll()
        voxtralRecent.removeAll()
        vibeVoiceResampleScopes.removeAll()
        vibeVoiceScopes.removeAll()
        vibeVoiceRecent.removeAll()
        vibeVoiceLongFormCache = nil
        vibeVoiceLongFormPrefixLen = 0
        vibeVoiceLongFormPeak = 0
    }

    func resetModelState() {
        cachedModelID = nil
        promptPrefixTokens.removeAll()
        promptSuffixTokens.removeAll()
        qwen3Lookahead = nil
        fastRunner = nil
        vibeVoiceLongFormRunnerID = nil
        clearTransientCaches()
    }

    /// Convenience overload preserving compatibility with callers & tests passing `Qwen3ASRModel` directly.
    func run(
        _ model: Qwen3ASRModel,
        audio: MLXArray,
        samples: [Float]? = nil,
        scope: String?,
        vadSpans: [(start: Int, end: Int)]? = nil,
        allowShortPauseSplit: Bool = false,
        isDraft: Bool = false,
        onPartialText: ((String) -> Void)? = nil
    ) -> ASRTranscript {
        runQwen3(
            model,
            audio: audio,
            samples: samples,
            scope: scope,
            vadSpans: vadSpans,
            allowShortPauseSplit: allowShortPauseSplit,
            onPartialText: onPartialText
        )
    }

    func run(
        _ model: ASRModel,
        audio: MLXArray,
        samples: [Float]? = nil,
        scope: String?,
        vadSpans: [(start: Int, end: Int)]? = nil,
        allowShortPauseSplit: Bool = false,
        isDraft: Bool = false,
        onPartialText: ((String) -> Void)? = nil,
        cohere: CohereTranscription? = nil
    ) throws -> ASRTranscript {
        switch model {
        case .cohere2(let recognizer):
            decoderCalls += 1
            let output = try recognizer.transcribe(audio, options: cohere ?? .init(), draft: isDraft,
                                                    onPartial: onPartialText)
            if output.accelerated { cohereFastCalls += 1 }
            return output.transcript
        case .qwen3(let qwen):
            return runQwen3(
                qwen,
                audio: audio,
                samples: samples,
                scope: scope,
                vadSpans: vadSpans,
                allowShortPauseSplit: allowShortPauseSplit,
                onPartialText: onPartialText
            )
        case .voxtralRealtime(let voxtral, let fast):
            return runVoxtralRealtime(
                voxtral,
                fastRunner: fast,
                audio: audio,
                samples: samples,
                scope: scope,
                isDraft: isDraft,
                onPartialText: onPartialText
            )
        case .vibeVoice(let vibeVoice, let tokenizer, let fast):
            return runVibeVoice(
                vibeVoice,
                tokenizer: tokenizer,
                fastRunner: fast,
                audio: audio,
                samples: samples,
                scope: scope,
                isDraft: isDraft,
                onPartialText: onPartialText
            )
        }
    }

    // MARK: - Qwen3-ASR

    private func runQwen3(
        _ model: Qwen3ASRModel,
        audio: MLXArray,
        samples: [Float]? = nil,
        scope: String?,
        vadSpans: [(start: Int, end: Int)]? = nil,
        allowShortPauseSplit: Bool = false,
        onPartialText: ((String) -> Void)? = nil
    ) -> ASRTranscript {
        // Longer pauses often separate speakers and languages. Decode both sides independently
        // so the first language token does not force every later sentence into that language.
        // Scoped live audio (and diarized live spans) cuts at >= 1.5s across >= 240ms pauses
        // using clean silence, Silero VAD gaps, or an adaptive noise-floor threshold so growing
        // drafts reuse completed prefix segments and noisy pauses still isolate language switches.
        let count = audio.dim(0)
        let alignedSamples = samples?.count == count ? samples : nil
        let liveSplit = scope != nil || allowShortPauseSplit
        let minSplitSamples = liveSplit ? 24_000 : 80_000
        if count < minSplitSamples && scope == nil {
            return decodeQwen3(model, audio: audio, samples: alignedSamples, onPartialText: onPartialText)
        }
        let pcm = alignedSamples ?? audio.asType(.float32).asArray(Float.self)
        if let scope {
            recent.removeAll { $0 == scope }
            recent.append(scope)
            if recent.count > 16 {
                let evicted = recent.removeFirst()
                scopes.removeValue(forKey: evicted)
                qwen3AudioScopes.removeValue(forKey: evicted)
            }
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
            let isWholeUtterance = range.lowerBound == 0 && range.count == count
            let chunk = isWholeUtterance ? audio : audio[range]
            let chunkSamples = isWholeUtterance ? pcm : Array(pcm[range])
            let chunkPartial: ((String) -> Void)? = onPartialText.map { emitPartial in
                { partial in
                    if partialPrefix.isEmpty {
                        emitPartial(partial)
                    } else {
                        emitPartial(partialPrefix + " " + partial)
                    }
                }
            }
            let result = decodeQwen3(
                model,
                audio: chunk,
                samples: chunkSamples,
                audioScope: isWholeUtterance ? scope : nil,
                onPartialText: chunkPartial
            )
            if let scope, let key {
                if scopes[scope, default: [:]].count >= 32 { scopes[scope] = [:] }
                scopes[scope, default: [:]][key] = result
            }
            return result
        }

        guard count >= minSplitSamples else { return recognize(0..<count) }
        let minPauseSamples = liveSplit ? 3_840 : 7_680
        let minSegmentSamples = liveSplit ? 9_600 : 12_000
        let minTailSamples = liveSplit ? 4_800 : 6_400

        var cuts = Self.findPauseCuts(
            pcm: pcm,
            vadSpans: vadSpans,
            minSplitSamples: minSplitSamples,
            minPauseSamples: minPauseSamples,
            minSegmentSamples: minSegmentSamples,
            minTailSamples: minTailSamples
        )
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

    // MARK: - Voxtral Mini 4B Realtime (Incremental O(1) Streaming)

    private static func prefixSignature(_ samples: [Float], length: Int) -> SHA256.Digest {
        let clamped = min(length, samples.count)
        var hash = SHA256()
        var len64 = UInt64(clamped)
        withUnsafeBytes(of: &len64) { hash.update(bufferPointer: $0) }
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress, clamped > 0 else { return }
            let headLen = min(clamped, 8_000)
            hash.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: headLen * MemoryLayout<Float>.stride))
            if clamped > headLen {
                let tailLen = min(clamped - headLen, 4_000)
                let tailStart = base + (clamped - tailLen)
                hash.update(bufferPointer: UnsafeRawBufferPointer(start: tailStart, count: tailLen * MemoryLayout<Float>.stride))
            }
        }
        return hash.finalize()
    }

    private func runVoxtralRealtime(
        _ model: VoxtralRealtimeModel,
        fastRunner: FastVoxtralRunner?,
        audio: MLXArray,
        samples: [Float]?,
        scope: String?,
        isDraft: Bool,
        onPartialText: ((String) -> Void)?
    ) -> ASRTranscript {
        let count = audio.dim(0)
        guard count > 0 else { return ASRTranscript.fromPlainText("") }
        let pcm = (samples?.count == count ? samples : nil) ?? audio.asType(.float32).asArray(Float.self)
        let audioSeconds = Double(max(count, 16_000)) / 16_000.0
        let maxTokens = min(1024, max(96, Int(ceil(audioSeconds * 16.0)) + 48))

        func makeHandle() -> VoxtralSessionHandle {
            if let fastRunner {
                return .fast(fastRunner.makeStreamSession(maxTokens: maxTokens))
            }
            return .fallback(model.makeStreamSession(temperature: 0.0, maxTokens: maxTokens))
        }

        if let scope {
            voxtralRecent.removeAll { $0 == scope }
            voxtralRecent.append(scope)
            if voxtralRecent.count > 8 {
                voxtralScopes.removeValue(forKey: voxtralRecent.removeFirst())
            }

            let state: VoxtralScopeState
            if let existing = voxtralScopes[scope],
               !existing.session.isFinished,
               pcm.count >= existing.fedSamples,
               Self.prefixSignature(pcm, length: existing.fedSamples) == existing.prefixDigest {
                cacheHits += 1
                var updated = existing
                if pcm.count > existing.fedSamples {
                    let delta = Array(pcm[existing.fedSamples..<pcm.count])
                    updated.session.step(delta, onPartial: onPartialText)
                    updated.fedSamples = pcm.count
                    updated.prefixDigest = Self.prefixSignature(pcm, length: pcm.count)
                }
                state = updated
            } else {
                decoderCalls += 1
                let session = makeHandle()
                session.step(pcm, onPartial: onPartialText)
                state = VoxtralScopeState(
                    session: session,
                    fedSamples: pcm.count,
                    prefixDigest: Self.prefixSignature(pcm, length: pcm.count)
                )
            }

            if isDraft {
                voxtralScopes[scope] = state
                let partial = state.session.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !partial.isEmpty { onPartialText?(partial) }
                return ASRTranscript.fromPlainText(partial)
            } else {
                state.session.finish(onPartial: onPartialText)
                let finalText = state.session.text.trimmingCharacters(in: .whitespacesAndNewlines)
                voxtralScopes.removeValue(forKey: scope)
                voxtralRecent.removeAll { $0 == scope }
                Memory.clearCache()
                return ASRTranscript.fromPlainText(finalText)
            }
        }

        // Non-scoped clip (diarized track or file): stream through fused online session when available.
        decoderCalls += 1
        if let fastRunner {
            let session = fastRunner.makeStreamSession(maxTokens: maxTokens)
            let chunkSamples = 16_000 * 480 / 1000
            var idx = 0
            while idx < pcm.count {
                let end = min(idx + chunkSamples, pcm.count)
                _ = session.step(Array(pcm[idx..<end]), onPartial: onPartialText)
                idx = end
            }
            _ = session.finish(onPartial: onPartialText)
            return ASRTranscript.fromPlainText(session.text)
        }
        var accumulated = ""
        let output = model.transcribeStreaming(
            audio: audio,
            generationParameters: STTGenerateParameters(maxTokens: maxTokens, temperature: 0.0),
            chunkMs: 480
        ) { delta in
            accumulated += delta
            let clean = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { onPartialText?(clean) }
        }
        return ASRTranscript.fromPlainText(output.text)
    }

    // MARK: - Microsoft VibeVoice-ASR (Fused Qwen2 + 24 kHz Resampler + Streaming/Long-Form)

    private func obtainVibeVoiceLongFormCache(for fast: FastVibeVoiceRunner) -> [any MLXAudioCore.KVCache] {
        let runnerID = ObjectIdentifier(fast)
        if vibeVoiceLongFormRunnerID == runnerID,
           let existing = vibeVoiceLongFormCache,
           existing.allSatisfy({ $0.offset == vibeVoiceLongFormPrefixLen }) {
            cacheHits += 1
            return existing
        }
        let cache = fast.makeCache()
        fast.prefillEmbeddingsOnly(fast.longFormPrefixEmbeds, cache: cache)
        eval(cache)
        vibeVoiceLongFormRunnerID = runnerID
        vibeVoiceLongFormCache = cache
        vibeVoiceLongFormPrefixLen = cache.first?.offset ?? fast.longFormPrefixEmbeds.dim(1)
        vibeVoiceLongFormPeak = vibeVoiceLongFormPrefixLen
        return cache
    }

    private func releaseVibeVoiceLongFormCache(_ cache: [any MLXAudioCore.KVCache]) {
        let used = cache.first?.offset ?? 0
        vibeVoiceLongFormPeak = max(vibeVoiceLongFormPeak, used)
        if vibeVoiceLongFormPeak > Self.compactCacheThreshold + vibeVoiceLongFormPrefixLen {
            vibeVoiceLongFormCache = nil
            vibeVoiceLongFormPrefixLen = 0
            vibeVoiceLongFormPeak = 0
            return
        }
        let delta = used - vibeVoiceLongFormPrefixLen
        if delta > 0 {
            _ = trimPromptCache(cache, numTokens: delta)
        }
        if !cache.allSatisfy({ $0.offset == vibeVoiceLongFormPrefixLen }) {
            vibeVoiceLongFormCache = nil
            vibeVoiceLongFormPrefixLen = 0
            vibeVoiceLongFormPeak = 0
        }
    }

    private func runVibeVoice(
        _ model: VibeVoiceASRModel,
        tokenizer: Tokenizers.Tokenizer?,
        fastRunner: FastVibeVoiceRunner?,
        audio: MLXArray,
        samples: [Float]?,
        scope: String?,
        isDraft: Bool,
        onPartialText: ((String) -> Void)?
    ) -> ASRTranscript {
        let count16k = audio.dim(0)
        guard count16k > 0 else { return ASRTranscript.fromPlainText("") }
        let pcm16k = (samples?.count == count16k ? samples : nil) ?? audio.asType(.float32).asArray(Float.self)
        let pcm24k: [Float]
        if model.sampleRate == 24_000 {
            if let scope {
                if var cached = vibeVoiceResampleScopes[scope],
                   pcm16k.count >= cached.raw16kCount,
                   Self.prefixSignature(pcm16k, length: cached.raw16kCount) == cached.raw16kDigest {
                    if pcm16k.count > cached.raw16kCount {
                        AudioResampler.appendIncremental16kTo24k(
                            samples: pcm16k,
                            previous16kCount: cached.raw16kCount,
                            into: &cached.resampled24k
                        )
                        cached.raw16kCount = pcm16k.count
                        cached.raw16kDigest = Self.prefixSignature(pcm16k, length: pcm16k.count)
                    }
                    pcm24k = cached.resampled24k
                    if isDraft {
                        vibeVoiceResampleScopes[scope] = cached
                    } else {
                        vibeVoiceResampleScopes.removeValue(forKey: scope)
                    }
                } else {
                    let full = AudioResampler.resample16kTo24k(pcm16k)
                    if isDraft {
                        vibeVoiceResampleScopes[scope] = VibeVoiceResampleCache(
                            raw16kCount: pcm16k.count,
                            raw16kDigest: Self.prefixSignature(pcm16k, length: pcm16k.count),
                            resampled24k: full
                        )
                    } else {
                        vibeVoiceResampleScopes.removeValue(forKey: scope)
                    }
                    pcm24k = full
                }
            } else {
                pcm24k = AudioResampler.resample16kTo24k(pcm16k)
            }
        } else {
            pcm24k = pcm16k
        }
        guard !pcm24k.isEmpty else { return ASRTranscript.fromPlainText("") }

        guard let fast = fastRunner else {
            // Safe fallback when weight fusion was skipped (e.g. non-standard custom checkpoint).
            decoderCalls += 1
            let audioSeconds = Double(pcm24k.count) / Double(max(1, model.sampleRate))
            let maxTokens = min(1024, max(96, Int(ceil(audioSeconds * 24.0)) + 96))
            let output = model.generate(
                audio: MLXArray(pcm24k),
                generationParameters: STTGenerateParameters(maxTokens: maxTokens, temperature: 0)
            )
            let clean = VibeVoiceTranscriptParser.extractText(from: output.text)
            return ASRTranscript.fromPlainText(clean)
        }

        if fast.isStreamingModel {
            return runVibeVoiceStreaming(
                fast: fast,
                pcm24k: pcm24k,
                scope: scope,
                isDraft: isDraft,
                onPartialText: onPartialText
            )
        } else {
            return runVibeVoiceLongForm(
                fast: fast,
                pcm24k: pcm24k,
                onPartialText: onPartialText
            )
        }
    }

    /// Runs one fused 1-step async GPU/CPU decode window for VibeVoice-ASR-Streaming.
    /// When `commitDelimiter` is true, guarantees `<|text_chunk_end|>` is committed cleanly into `cache`
    /// with zero duplicate forward pass when the model naturally stops on `<|text_chunk_end|>`.
    private func decodeVibeVoiceStreamingWindow(
        fast: FastVibeVoiceRunner,
        windowSamples24k: [Float],
        cache: [any MLXAudioCore.KVCache],
        maxTokens: Int,
        commitDelimiter: Bool,
        onPartialRaw: ((String) -> Void)? = nil
    ) -> String {
        let waveform = fast.prepareAudio24k(windowSamples24k)
        let features = fast.encodeSpeech(waveform)
        let alignedFeatures = features.asType(fast.speechStartEmbed.dtype)
        let windowEmbeds = MLX.concatenated([fast.speechStartEmbed, alignedFeatures, fast.speechEndEmbed], axis: 1)

        var stopIDs = fast.eosTokenIDs
        if let chunkEnd = fast.textChunkEndId { stopIDs.insert(chunkEnd) }

        var currentTokenArr = fast.prefillEmbeddingsAndFirstToken(windowEmbeds, cache: cache)
        asyncEval(currentTokenArr)

        var generated = [Int]()
        generated.reserveCapacity(min(maxTokens, 96))
        var stoppedOnChunkEnd = false
        var hadPendingSpeculation = false
        var pendingSpeculatedArray: MLXArray?
        var lastPartialCount = 0

        for index in 0..<maxTokens {
            let nextTokenArr: MLXArray?
            if index + 1 < maxTokens {
                let next = fast.decodeNextToken(currentTokenArr, cache: cache)
                asyncEval(next)
                nextTokenArr = next
            } else {
                nextTokenArr = nil
            }
            let token = currentTokenArr.item(Int.self)
            if stopIDs.contains(token) {
                stoppedOnChunkEnd = (token == fast.textChunkEndId)
                hadPendingSpeculation = (nextTokenArr != nil)
                pendingSpeculatedArray = nextTokenArr
                break
            }
            generated.append(token)

            if let onPartialRaw, lastPartialCount == 0 || generated.count - lastPartialCount >= 3 {
                let partialRaw = fast.tokenizer.decode(tokens: generated, skipSpecialTokens: true)
                if !partialRaw.isEmpty, !partialRaw.contains("\u{FFFD}") {
                    lastPartialCount = generated.count
                    onPartialRaw(partialRaw)
                }
            }

            if generated.count >= 24 && Set(generated.suffix(24)).count <= 3 {
                hadPendingSpeculation = (nextTokenArr != nil)
                pendingSpeculatedArray = nextTokenArr
                break
            }
            if let nextTokenArr { currentTokenArr = nextTokenArr }
        }

        // Wait for any in-flight speculative step so cache mutations are completely synchronized.
        if let pending = pendingSpeculatedArray { eval(pending) }

        if commitDelimiter {
            if stoppedOnChunkEnd && hadPendingSpeculation {
                // Speculative decodeNextToken already fed `textChunkEndId` into `cache` — zero extra work!
                eval(cache)
            } else {
                if hadPendingSpeculation {
                    _ = trimPromptCache(cache, numTokens: 1)
                }
                if let delimEmbed = fast.textChunkEndEmbed {
                    fast.prefillEmbeddingsOnly(delimEmbed, cache: cache)
                    eval(cache)
                }
            }
        }

        return fast.tokenizer.decode(tokens: generated, skipSpecialTokens: true)
    }

    private func runVibeVoiceStreaming(
        fast: FastVibeVoiceRunner,
        pcm24k: [Float],
        scope: String?,
        isDraft: Bool,
        onPartialText: ((String) -> Void)?
    ) -> ASRTranscript {
        let chunkSamples = max(1, fast.model.streamingChunkSamples)
        let windowSamples = max(chunkSamples, fast.model.streamingWindowSamples)
        let maxTokensPerChunk = 256

        func paddedWindow(from slice: ArraySlice<Float>) -> [Float] {
            if slice.count >= windowSamples {
                return Array(slice.prefix(windowSamples))
            }
            var padded = [Float](repeating: 0, count: windowSamples)
            slice.withUnsafeBufferPointer { src in
                if let base = src.baseAddress, !slice.isEmpty {
                    padded.withUnsafeMutableBufferPointer { dst in
                        dst.baseAddress!.update(from: base, count: slice.count)
                    }
                }
            }
            return padded
        }

        if let scope {
            vibeVoiceRecent.removeAll { $0 == scope }
            vibeVoiceRecent.append(scope)
            if vibeVoiceRecent.count > 4 {
                let evicted = vibeVoiceRecent.removeFirst()
                vibeVoiceScopes.removeValue(forKey: evicted)
                vibeVoiceResampleScopes.removeValue(forKey: evicted)
            }

            var state: VibeVoiceScopeState
            if let existing = vibeVoiceScopes[scope],
               pcm24k.count >= existing.consumedSamples24k,
               (existing.cache.first?.offset ?? 0) < Self.vibeVoiceStreamingMaxCacheTokens,
               Self.prefixSignature(pcm24k, length: existing.consumedSamples24k) == existing.prefixDigest {
                state = existing
                cacheHits += 1
            } else {
                let cache = fast.makeCache()
                fast.prefillEmbeddingsOnly(fast.streamingSystemEmbeds, cache: cache)
                eval(cache)
                state = VibeVoiceScopeState(
                    cache: cache,
                    consumedSamples24k: 0,
                    committedRawText: "",
                    prefixDigest: Self.prefixSignature(pcm24k, length: 0)
                )
            }

            // Permanently commit every complete window (`chunk + lookahead`) so earlier audio is never re-decoded.
            while pcm24k.count - state.consumedSamples24k >= windowSamples {
                decoderCalls += 1
                let start = state.consumedSamples24k
                let window = Array(pcm24k[start..<(start + windowSamples)])
                let committedPrefix = state.committedRawText
                let partRaw = decodeVibeVoiceStreamingWindow(
                    fast: fast,
                    windowSamples24k: window,
                    cache: state.cache,
                    maxTokens: maxTokensPerChunk,
                    commitDelimiter: true
                ) { partialChunk in
                    let clean = VibeVoiceTranscriptParser.extractText(from: committedPrefix + partialChunk)
                    if !clean.isEmpty { onPartialText?(clean) }
                }
                state.committedRawText += partRaw
                state.consumedSamples24k += chunkSamples
                state.prefixDigest = Self.prefixSignature(pcm24k, length: state.consumedSamples24k)
                let committedClean = VibeVoiceTranscriptParser.extractText(from: state.committedRawText)
                if !committedClean.isEmpty { onPartialText?(committedClean) }

                if (state.cache.first?.offset ?? 0) >= Self.vibeVoiceStreamingMaxCacheTokens {
                    let freshCache = fast.makeCache()
                    fast.prefillEmbeddingsOnly(fast.streamingSystemEmbeds, cache: freshCache)
                    eval(freshCache)
                    state.cache = freshCache
                }
            }

            // Handle the remaining tail audio (< 1 full window).
            let tailCount = pcm24k.count - state.consumedSamples24k
            var combinedRaw = state.committedRawText
            if tailCount > 0 && (!isDraft || tailCount >= 9_600) {
                let savedOffset = state.cache.first?.offset ?? 0
                let tailWindow = paddedWindow(from: pcm24k[state.consumedSamples24k..<pcm24k.count])
                decoderCalls += 1
                let committedPrefix = state.committedRawText
                let tailRaw = decodeVibeVoiceStreamingWindow(
                    fast: fast,
                    windowSamples24k: tailWindow,
                    cache: state.cache,
                    maxTokens: maxTokensPerChunk,
                    commitDelimiter: !isDraft
                ) { partialTail in
                    let clean = VibeVoiceTranscriptParser.extractText(from: committedPrefix + partialTail)
                    if !clean.isEmpty { onPartialText?(clean) }
                }
                combinedRaw += tailRaw
                if isDraft {
                    // O(1) rewind back to committed chunk boundary so real audio replaces the zero-padded tail cleanly.
                    let added = (state.cache.first?.offset ?? savedOffset) - savedOffset
                    if added > 0 { _ = trimPromptCache(state.cache, numTokens: added) }
                }
            }

            if isDraft {
                vibeVoiceScopes[scope] = state
            } else {
                vibeVoiceResampleScopes.removeValue(forKey: scope)
        vibeVoiceScopes.removeValue(forKey: scope)
                vibeVoiceRecent.removeAll { $0 == scope }
                Memory.clearCache()
            }
            let cleanText = VibeVoiceTranscriptParser.extractText(from: combinedRaw)
            return ASRTranscript.fromPlainText(cleanText)
        }

        // Non-scoped streaming transcription (diarized track or file).
        let cache = fast.makeCache()
        fast.prefillEmbeddingsOnly(fast.streamingSystemEmbeds, cache: cache)
        eval(cache)
        var fullRaw = ""
        for start in Swift.stride(from: 0, to: pcm24k.count, by: chunkSamples) {
            decoderCalls += 1
            let end = min(start + windowSamples, pcm24k.count)
            let window = paddedWindow(from: pcm24k[start..<end])
            let prefix = fullRaw
            let partRaw = decodeVibeVoiceStreamingWindow(
                fast: fast,
                windowSamples24k: window,
                cache: cache,
                maxTokens: maxTokensPerChunk,
                commitDelimiter: true
            ) { partialChunk in
                let clean = VibeVoiceTranscriptParser.extractText(from: prefix + partialChunk)
                if !clean.isEmpty { onPartialText?(clean) }
            }
            fullRaw += partRaw
            let clean = VibeVoiceTranscriptParser.extractText(from: fullRaw)
            if !clean.isEmpty { onPartialText?(clean) }
        }
        return ASRTranscript.fromPlainText(VibeVoiceTranscriptParser.extractText(from: fullRaw))
    }

    private func runVibeVoiceLongForm(
        fast: FastVibeVoiceRunner,
        pcm24k: [Float],
        onPartialText: ((String) -> Void)?
    ) -> ASRTranscript {
        decoderCalls += 1
        let cache = obtainVibeVoiceLongFormCache(for: fast)
        defer { releaseVibeVoiceLongFormCache(cache) }

        let audioSeconds = Double(pcm24k.count) / Double(max(1, fast.model.sampleRate))
        let maxTokens = min(1024, max(96, Int(ceil(audioSeconds * 28.0)) + 96))

        var currentTokenArr: MLXArray = {
            let waveform = fast.prepareAudio24k(pcm24k)
            let features = fast.encodeSpeech(waveform)
            let suffixEmbeds = fast.buildLongFormSuffixEmbeds(durationSeconds: audioSeconds)
            let alignedFeatures = features.asType(suffixEmbeds.dtype)
            let suffixInput = MLX.concatenated([alignedFeatures, suffixEmbeds], axis: 1)
            let first = fast.prefillEmbeddingsAndFirstToken(suffixInput, cache: cache)
            asyncEval(first)
            return first
        }()

        var generated = [Int]()
        generated.reserveCapacity(min(maxTokens, 128))
        var lastPartialCount = 0
        var pendingSpeculated: MLXArray?

        for index in 0..<maxTokens {
            let nextTokenArr: MLXArray?
            if index + 1 < maxTokens {
                let next = fast.decodeNextToken(currentTokenArr, cache: cache)
                asyncEval(next)
                nextTokenArr = next
            } else {
                nextTokenArr = nil
            }
            let token = currentTokenArr.item(Int.self)
            if fast.eosTokenIDs.contains(token) {
                pendingSpeculated = nextTokenArr
                break
            }
            generated.append(token)

            if let onPartialText, lastPartialCount == 0 || generated.count - lastPartialCount >= 4 {
                let rawPartial = fast.tokenizer.decode(tokens: generated, skipSpecialTokens: true)
                let clean = VibeVoiceTranscriptParser.extractText(from: rawPartial)
                    .replacingOccurrences(of: "\u{FFFD}", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    lastPartialCount = generated.count
                    onPartialText(clean)
                }
            }

            if generated.count >= 32 && Set(generated.suffix(32)).count <= 3 {
                pendingSpeculated = nextTokenArr
                break
            }
            if let nextTokenArr { currentTokenArr = nextTokenArr }
        }

        if let pendingSpeculated { eval(pendingSpeculated) }
        let rawText = fast.tokenizer.decode(tokens: generated, skipSpecialTokens: true)
        let clean = VibeVoiceTranscriptParser.extractText(from: rawText)
        return ASRTranscript.fromPlainText(clean)
    }

    // MARK: - Pause Splitting (Qwen3-ASR)

    /// Finds split offsets (always beginning with `0`) across inter-phrase pauses so Qwen3-ASR
    /// decodes each side with a fresh language header.
    ///
    /// Pass 1: exact low-RMS silence (`< 0.002`) for bit-stable prefix caching on clean audio.
    /// Pass 2: Silero VAD speech-span gaps when VAD timestamps are available (immune to BGM/hum).
    /// Pass 3: adaptive noise-floor RMS valleys snapped to their minimum-RMS frame center.
    static func findPauseCuts(
        pcm: [Float],
        vadSpans: [(start: Int, end: Int)]? = nil,
        minSplitSamples: Int = 24_000,
        minPauseSamples: Int = 3_840,
        minSegmentSamples: Int = 9_600,
        minTailSamples: Int = 4_800
    ) -> [Int] {
        let count = pcm.count
        let window = 320 // 20 ms at 16 kHz
        guard count >= minSplitSamples, count >= window else { return [0] }

        let frameCount = count / window
        var frameRMS = [Float](repeating: 0, count: frameCount)
        pcm.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for f in 0..<frameCount {
                var rms = Float.zero
                vDSP_rmsqv(base + f * window, 1, &rms, vDSP_Length(window))
                frameRMS[f] = rms
            }
        }

        func minRMSCenter(in frameRange: Range<Int>) -> Int {
            let lo = max(0, min(frameCount - 1, frameRange.lowerBound))
            let hi = max(lo + 1, min(frameCount, frameRange.upperBound))
            var bestFrame = lo
            var bestValue = frameRMS[lo]
            for f in (lo + 1)..<hi where frameRMS[f] < bestValue {
                bestValue = frameRMS[f]
                bestFrame = f
            }
            return min(count - 1, bestFrame * window + window / 2)
        }

        // Pass 1: exact clean silence (< 0.002)
        var cleanCuts = [0]
        var quietStart: Int?
        for f in 0..<frameCount {
            let offset = f * window
            if frameRMS[f] < 0.002 {
                if quietStart == nil { quietStart = offset }
            } else if let start = quietStart {
                if offset - start >= minPauseSamples,
                   start - (cleanCuts.last ?? 0) >= minSegmentSamples,
                   count - offset >= minTailSamples {
                    cleanCuts.append((start + offset) / 2)
                }
                quietStart = nil
            }
        }
        if cleanCuts.count > 1 { return cleanCuts }

        // Pass 2: Silero VAD speech-span pauses (handles noisy backgrounds and BGM)
        if let spans = vadSpans, spans.count >= 2 {
            // SileroVAD applies ~30 ms (480 samples) speech padding on each side of a span.
            let padCompensation = 960
            var vadCuts = [0]
            for idx in 0..<(spans.count - 1) {
                let prev = spans[idx]
                let next = spans[idx + 1]
                let gap = (next.start - prev.end) + padCompensation
                guard gap >= minPauseSamples,
                      prev.end - (vadCuts.last ?? 0) >= minSegmentSamples,
                      count - next.start >= minTailSamples else { continue }
                let searchStart = max((vadCuts.last ?? 0) + minSegmentSamples / 2, prev.end - 480)
                let searchEnd = min(count - minTailSamples / 2, next.start + 480)
                let cut: Int
                if searchEnd > searchStart {
                    cut = minRMSCenter(in: (searchStart / window)..<max(searchStart / window + 1, (searchEnd + window - 1) / window))
                } else {
                    cut = (prev.end + next.start) / 2
                }
                if cut > (vadCuts.last ?? 0) && cut < count {
                    vadCuts.append(cut)
                }
            }
            if vadCuts.count > 1 { return vadCuts }
        }

        // Pass 3: adaptive noise-floor RMS valleys (works even without Silero VAD)
        let sorted = frameRMS.sorted()
        let noiseFloor = sorted[frameCount / 10]
        let speechLevel = sorted[(frameCount * 85) / 100]
        guard speechLevel > max(Float(0.012), noiseFloor * 2.8) else { return [0] }
        let quietThreshold = max(Float(0.002), min(speechLevel * 0.22, noiseFloor * 1.6 + 0.0015))
        guard quietThreshold > 0.002 else { return [0] }

        var adaptiveCuts = [0]
        var valleyStartFrame: Int?
        for f in 0..<frameCount {
            if frameRMS[f] < quietThreshold {
                if valleyStartFrame == nil { valleyStartFrame = f }
            } else if let startF = valleyStartFrame {
                let start = startF * window
                let offset = f * window
                if offset - start >= minPauseSamples,
                   start - (adaptiveCuts.last ?? 0) >= minSegmentSamples,
                   count - offset >= minTailSamples {
                    let cut = minRMSCenter(in: startF..<f)
                    if cut > (adaptiveCuts.last ?? 0) && cut < count {
                        adaptiveCuts.append(cut)
                    }
                }
                valleyStartFrame = nil
            }
        }
        return adaptiveCuts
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
        qwen3Lookahead = GreedyLookahead(unknownTokenID: tokenizer.unknownTokenId) {
            tokenizer.encode(text: $0, addSpecialTokens: false)
        }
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

    private func obtainCache(for model: Qwen3ASRModel) -> (cache: [KVCache], prefixCached: Bool) {
        if let existing = reusableCache, existing.allSatisfy({ $0.offset == reusableCachePrefixLen }) {
            return (existing, reusableCachePrefixLen > 0)
        }
        let created = model.makeCache()
        for entry in created {
            if let simple = entry as? KVCacheSimple { simple.step = 128 }
        }
        if let fast = fastRunner {
            fast.prefillPrefixOnly(cache: created)
            eval(created)
            reusableCachePrefixLen = created.first?.offset ?? fast.prefixTokenCount
        } else {
            reusableCachePrefixLen = 0
        }
        reusableCache = created
        reusableCachePeak = reusableCachePrefixLen
        return (created, reusableCachePrefixLen > 0)
    }

    private func releaseCache(_ cache: [KVCache]) {
        let used = cache.first?.offset ?? 0
        reusableCachePeak = max(reusableCachePeak, used)
        if reusableCachePeak > Self.compactCacheThreshold + reusableCachePrefixLen {
            // Reclaim oversized buffers after unusually long clips.
            reusableCache = nil
            reusableCachePrefixLen = 0
            reusableCachePeak = 0
            return
        }
        let delta = used - reusableCachePrefixLen
        if delta > 0 {
            _ = trimPromptCache(cache, numTokens: delta)
        }
        if !cache.allSatisfy({ $0.offset == reusableCachePrefixLen }) {
            reusableCache = nil
            reusableCachePrefixLen = 0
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

    private func decodeQwen3(
        _ model: Qwen3ASRModel,
        audio: MLXArray,
        samples: [Float]? = nil,
        audioScope: String? = nil,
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
                parts.append(decodeQwen3(model, audio: audio[offset..<end], samples: sliceSamples, audioScope: nil, onPartialText: nil))
                offset = end
            }
            return ASRTranscript.joined(parts)
        }

        decoderCalls += 1
        guard let tokenizer = model.tokenizer, ensurePromptTemplate(for: model) else {
            let result = model.generate(audio: audio, maxTokens: 256, temperature: 0)
            return ASRTranscript.decode(result.text, reported: result.language, supported: model.config.supportLanguages)
        }

        let (cache, prefixCached) = obtainCache(for: model)
        defer { releaseCache(cache) }
        let fast = fastRunner

        // Scope prefill intermediates (mel spectrogram, audio embeddings)
        // so Metal frees them immediately before the autoregressive decode loop begins.
        let prefillResult: (
            initialGenerated: [Int],
            firstToken: MLXArray,
            hitEOS: Bool,
            incCache: FastQwen3ASRRunner.IncrementalAudioCache?
        ) = {
            var working = audio
            var appliedGain: Float = 1.0
            if let pcm = samples, pcm.count == sampleCount, sampleCount >= 320 {
                var rms: Float = 0
                vDSP_rmsqv(pcm, 1, &rms, vDSP_Length(sampleCount))
                if rms > 0.002 && rms < 0.035 {
                    var maxAbs: Float = 0
                    vDSP_maxmgv(pcm, 1, &maxAbs, vDSP_Length(sampleCount))
                    let gain = min(0.065 / rms, 0.92 / max(maxAbs, 1e-6))
                    if gain > 1.05 {
                        working = audio * gain
                        appliedGain = gain
                    }
                }
            }

            let paddedAudio: MLXArray
            if sampleCount < 16_000 {
                paddedAudio = MLX.padded(working, widths: [IntOrPair((0, 16_000 - sampleCount))])
            } else {
                paddedAudio = working
            }

            // Prepare incremental audio-chunk & self-speculative decoder cache for growing scoped drafts (>= 0.5 s).
            let incCache: FastQwen3ASRRunner.IncrementalAudioCache? = {
                guard let audioScope, let pcm = samples, pcm.count == sampleCount, sampleCount >= 8_000 else {
                    return nil
                }
                let slot = qwen3AudioScopes[audioScope] ?? FastQwen3ASRRunner.IncrementalAudioCache()
                let sameUtterance = slot.sampleCount > 0
                    && sampleCount >= slot.sampleCount
                    && Data(Self.prefixSignature(pcm, length: slot.sampleCount)) == slot.prefixSignature
                let sameGain = sameUtterance && abs(slot.gain - appliedGain) < 1e-4
                if !sameGain {
                    slot.completedWindows.removeAll(keepingCapacity: true)
                    slot.activeWindowIndex = 0
                    slot.activeWindowConvChunks.removeAll(keepingCapacity: true)
                    slot.lastMaxLogMel = -.infinity
                }
                if !sameUtterance {
                    slot.lastDecodedTokens.removeAll(keepingCapacity: true)
                }
                slot.sampleCount = sampleCount
                slot.prefixSignature = Data(Self.prefixSignature(pcm, length: sampleCount))
                slot.gain = appliedGain
                qwen3AudioScopes[audioScope] = slot
                return slot
            }()

            if let fast,
               let prev = incCache?.lastDecodedTokens,
               prev.count >= 5 {
                // 100%-lossless self-speculative prefix verification: verify up to 48 previously
                // decoded prefix tokens in ONE parallel prefill pass (~1.5 ms instead of ~35 ms).
                let specCandidate = Array(prev.prefix(min(prev.count - 2, 48)))
                let predsArr = fast.prefillAudioAndSpeculate(
                    paddedAudio,
                    specTokens: specCandidate.map(Int32.init),
                    cache: cache,
                    prefixCached: prefixCached,
                    incrementalCache: incCache
                )
                eval(predsArr)
                let preds = predsArr.asArray(Int32.self).map(Int.init)
                let k = specCandidate.count
                var matched = 0
                var hitEOS = false
                var nextTok = preds.last ?? 0
                for i in 0..<k {
                    let p = preds[i]
                    if Self.eosTokenIDs.contains(p) {
                        hitEOS = true
                        break
                    }
                    if p != specCandidate[i] {
                        nextTok = p
                        break
                    }
                    matched += 1
                }
                if !hitEOS && matched == k {
                    let finalP = preds[k]
                    if Self.eosTokenIDs.contains(finalP) {
                        hitEOS = true
                    } else {
                        nextTok = finalP
                    }
                }
                let trimCount = k - matched
                if trimCount > 0 {
                    _ = trimPromptCache(cache, numTokens: trimCount)
                }
                specVerifiedTokens += matched
                return (
                    Array(specCandidate.prefix(matched)),
                    MLXArray([Int32(nextTok)]),
                    hitEOS,
                    incCache
                )
            }

            let firstToken: MLXArray
            if let fast {
                // Zero-sync cached Mel + incremental 1s/8s audio cache + cached prefix KV + fused 28-layer backbone.
                firstToken = fast.prefillAudioAndFirstToken(
                    paddedAudio,
                    cache: cache,
                    prefixCached: prefixCached,
                    incrementalCache: incCache
                )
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
            return ([], firstToken, false, incCache)
        }()

        let audioSeconds = Double(max(sampleCount, 16_000)) / 16_000.0
        let maxTokens = min(256, max(40, Int(ceil(audioSeconds * 12.0)) + 24))

        var generated = prefillResult.initialGenerated
        generated.reserveCapacity(min(maxTokens, 96))
        var currentTokenArr = prefillResult.firstToken
        var emittedFirstASRPartial = false
        var lastASRPartialCount = 0
        var pendingSpeculated: MLXArray?

        if !prefillResult.hitEOS {
            // Immediately emit the verified prefix from self-speculative prefill (~35 ms TTFT).
            if let onPartialText, generated.count >= 4 {
                let rawPartial = tokenizer.decode(tokens: generated)
                let decoded = ASRTranscript.decode(rawPartial, reported: nil, supported: model.config.supportLanguages)
                let clean = decoded.text
                    .replacingOccurrences(of: "\u{FFFD}", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    emittedFirstASRPartial = true
                    lastASRPartialCount = generated.count
                    onPartialText(clean)
                }
            }

            // Keep the one-step GPU pipeline except when a sentence boundary warrants
            // checking for EOS before computing another full token.
            for index in generated.count..<maxTokens {
                let earlyToken = qwen3Lookahead?.readAfterBoundary(generated.last) {
                    currentTokenArr.item(Int.self)
                }
                if let earlyToken, Self.eosTokenIDs.contains(earlyToken) { break }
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
                let token = earlyToken ?? currentTokenArr.item(Int.self)
                if Self.eosTokenIDs.contains(token) {
                    pendingSpeculated = nextTokenArr
                    break
                }
                generated.append(token)

                // Stream early ASR words smoothly every 2 tokens (~5 ms) once past the ~3-token language header.
                if let onPartialText, generated.count >= 4,
                   (!emittedFirstASRPartial || generated.count - lastASRPartialCount >= 2) {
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

                if generated.count >= 24 && Set(generated.suffix(24)).count <= 3 {
                    pendingSpeculated = nextTokenArr
                    break
                }
                if let nextTokenArr { currentTokenArr = nextTokenArr }
            }
        }

        if let pendingSpeculated { eval(pendingSpeculated) }
        prefillResult.incCache?.lastDecodedTokens = generated
        let rawText = tokenizer.decode(tokens: generated)
        return ASRTranscript.decode(rawText, reported: nil, supported: model.config.supportLanguages)
    }
}
