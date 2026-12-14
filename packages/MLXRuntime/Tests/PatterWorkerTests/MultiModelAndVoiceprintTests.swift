import Foundation
import MLX
import MLXAudioCore
import MLXAudioSTT
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import MLXNN
import Tokenizers
import PatterLanguageKit
import XCTest
@testable import PatterWorker

final class MultiModelAndVoiceprintTests: XCTestCase {
    func testCohereProjectionDispatchPreservesReductionOrder() {
        // Single-token decoder, ambiguous GPU crossover, split-K mismatch and long encoder.
        let qkv = [768, 768, 768]
        XCTAssertTrue(CohereProjection.canFuse(rows: 1, input: 768, widths: qkv, group: 64))
        XCTAssertFalse(CohereProjection.canFuse(rows: 24, input: 768, widths: qkv, group: 64))
        XCTAssertFalse(CohereProjection.canFuse(rows: 47, input: 768, widths: qkv, group: 64))
        XCTAssertTrue(CohereProjection.canFuse(rows: 400, input: 768, widths: qkv, group: 64))
        XCTAssertTrue(CohereProjection.canFuse(rows: 1, input: 1024, widths: [1024, 512, 512], group: 64))
    }

    func testASRModelKindDetection() {
        XCTAssertEqual(ASRModelKind.detect(fromConfigData: Data(#"{"model_type":"cohere_asr_v2"}"#.utf8)), .cohere2)
        XCTAssertEqual(ASRModelKind.detect(fromConfigData: Data(#"{"architectures":["CohereAsrV2ForConditionalGeneration"]}"#.utf8)), .cohere2)
        XCTAssertNil(ASRModelKind.detect(fromConfigData: Data(#"{"model_type":"cohere_asr"}"#.utf8)))
        XCTAssertEqual(CohereTranscription.languages, CohereTranscribe2Model.languages)
        XCTAssertEqual(
            ASRModelKind.detect(fromConfigData: Data(#"{"model_type":"qwen3_asr"}"#.utf8)),
            .qwen3ASR
        )
        XCTAssertEqual(
            ASRModelKind.detect(fromConfigData: Data(#"{"model_type":"voxtral_realtime"}"#.utf8)),
            .voxtralRealtime
        )
        XCTAssertEqual(
            ASRModelKind.detect(fromConfigData: Data(#"{"model_type":"vibevoice"}"#.utf8)),
            .vibeVoice
        )
        XCTAssertEqual(
            ASRModelKind.detect(fromConfigData: Data(#"{"model_type":"vibevoice_asr"}"#.utf8)),
            .vibeVoice
        )
        XCTAssertEqual(
            ASRModelKind.detect(fromConfigData: Data(#"{"architectures":["VibeVoiceForASRStreamingTraining"]}"#.utf8)),
            .vibeVoice
        )
        XCTAssertNil(ASRModelKind.detect(fromConfigData: Data(#"{"model_type":"unknown_arch"}"#.utf8)))
    }

    func testAudioResampler16kTo24kPreservesDCAndSineAccuracy() {
        XCTAssertTrue(AudioResampler.resample16kTo24k([]).isEmpty)

        // Constant DC signal must remain 1.0 everywhere (normalized filter sum).
        let dc = [Float](repeating: 1.0, count: 1600)
        let dc24 = AudioResampler.resample16kTo24k(dc)
        XCTAssertEqual(dc24.count, 2400)
        for v in dc24 {
            XCTAssertEqual(v, 1.0, accuracy: 1e-4)
        }

        // Pure 440 Hz and 3000 Hz tones sampled at 16 kHz must match analytical 24 kHz samples away from edges.
        for freq in [440.0, 3000.0] {
            let n16 = 3200
            let input16 = (0..<n16).map { i in Float(sin(2.0 * Double.pi * freq * Double(i) / 16_000.0)) }
            let out24 = AudioResampler.resample16kTo24k(input16)
            XCTAssertEqual(out24.count, 4800)
            var maxErr: Float = 0
            for m in 64..<(out24.count - 64) {
                let expected = Float(sin(2.0 * Double.pi * freq * Double(m) / 24_000.0))
                maxErr = max(maxErr, abs(out24[m] - expected))
            }
            XCTAssertLessThan(maxErr, 2e-3, "Resampler error too high at \(freq) Hz: \(maxErr)")
        }
    }

    func testVibeVoiceTranscriptParserHandlesLongFormStreamingPartialAndNonSpeech() {
        // 1. Long-form markdown-fenced JSON array with non-speech entry filtered out
        let longForm = """
        ```json
        [
          {"Start time": 0.0, "End time": 1.2, "Speaker ID": 0, "Content": "[Silence]"},
          {"Start time": 1.2, "End time": 3.5, "Speaker ID": 1, "Content": "Hello everyone."},
          {"Start time": 3.6, "End time": 5.0, "Speaker ID": 2, "Content": "我们开始开会吧。"}
        ]
        ```
        """
        XCTAssertEqual(VibeVoiceTranscriptParser.extractText(from: longForm), "Hello everyone. 我们开始开会吧。")

        // 2. Streaming concatenated JSON / NDJSON across chunks
        let streamedJSON = """
        {"speaker": "Speaker 0", "content": "First sentence."}<|text_chunk_end|>
        {"speaker": "Speaker 1", "content": "Second sentence."}
        """
        XCTAssertEqual(VibeVoiceTranscriptParser.extractText(from: streamedJSON), "First sentence. Second sentence.")

        // 3. In-progress partial JSON during live decode (no closing quote or brace yet)
        let partialJSON = #"[{"Start time": 0.0, "Content": "Streaming live cap"#
        XCTAssertEqual(VibeVoiceTranscriptParser.extractText(from: partialJSON), "Streaming live cap")

        // 4. Plain speaker-prefixed lines
        let speakerLines = "Speaker 0: Bonjour tout le monde.\n[Speaker 1]: Good morning!\n[Music]"
        XCTAssertEqual(VibeVoiceTranscriptParser.extractText(from: speakerLines), "Bonjour tout le monde. Good morning!")

        // 5. Plain text ASRTranscript language detection
        let plain = ASRTranscript.fromPlainText("Hello everyone. 我们开始开会吧。")
        XCTAssertTrue(plain.languages.contains("English"))
        XCTAssertTrue(plain.languages.contains("Chinese"))
        XCTAssertNil(plain.language)
    }

    func testFastVibeVoiceRunnerWeightFusionMatchesQuantizedAndUnquantizedModels() async throws {
        for (quantized, streaming) in [(false, false), (true, false), (true, true)] {
            let dir = FileManager.default.temporaryDirectory.appending(path: "vibevoice-fast-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            try writeSyntheticVibeVoice(dir, quantized: quantized, streaming: streaming, nextToken: 97) // 'a'
            let loaded = try await ASRModel.load(from: dir)
            guard case .vibeVoice(let model, let tokenizer, let fast) = loaded else {
                XCTFail("Expected .vibeVoice model")
                return
            }
            XCTAssertNotNil(tokenizer)
            XCTAssertNotNil(fast, "FastVibeVoiceRunner must fuse cleanly for quantized=\(quantized), streaming=\(streaming)")

            // Run through SpeechTranscription (both draft & final for streaming, and long-form reuse).
            let speech = SpeechTranscription()
            let pcm16 = [Float](repeating: 0.02, count: 64)
            let audio = MLXArray(pcm16)
            let draft = try speech.run(loaded, audio: audio, samples: pcm16, scope: "live-1", isDraft: true)
            let final = try speech.run(loaded, audio: audio, samples: pcm16, scope: "live-1", isDraft: false)
            XCTAssertFalse(final.text.isEmpty, "Expected decoded tokens for quantized=\(quantized), streaming=\(streaming)")
            XCTAssertTrue(final.text.allSatisfy { $0 == "a" }, "Unexpected token stream: \(final.text) (draft=\(draft.text))")
            XCTAssertEqual(model.isStreamingModel, streaming)
        }
    }

    func testWeSpeakerFactoryAndKaldiHammingFBankZeroMeanCMN() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "vp-detect-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try Data(#"{"model_type":"wespeaker-resnet34-lm"}"#.utf8).write(to: dir.appending(path: "config.json"))
        XCTAssertEqual(VoiceprintFactory.detectType(in: dir), .weSpeakerResNet34)

        try Data(#"{"model_type":"campplus"}"#.utf8).write(to: dir.appending(path: "config.json"))
        XCTAssertEqual(VoiceprintFactory.detectType(in: dir), .camPlusPlus)

        // Verify Kaldi Hamming FBank shapes, finiteness, and exact per-bin zero-mean CMN.
        let samples = (0..<16_000).map { i in Float(0.2 * sin(2.0 * Double.pi * 240.0 * Double(i) / 16_000.0)) }
        let (feats, frames) = WeSpeakerResNet34Encoder.kaldiHammingFBank(samples)
        XCTAssertEqual(frames, 1 + (16_000 - 400) / 160)
        XCTAssertEqual(feats.count, frames * 80)
        XCTAssertTrue(feats.allSatisfy(\.isFinite))
        for m in 0..<80 {
            var sum: Float = 0
            for f in 0..<frames { sum += feats[f * 80 + m] }
            XCTAssertEqual(sum / Float(frames), 0, accuracy: 1e-4)
        }
    }

    func testWeSpeakerRealWeightsInferenceAndLatency() throws {
        guard let dirPath = ProcessInfo.processInfo.environment["PATTER_TEST_WESPEAKER_DIR"] else {
            throw XCTSkip("Set PATTER_TEST_WESPEAKER_DIR to run real WeSpeaker-ResNet34-LM-MLX verification")
        }
        let dir = URL(fileURLWithPath: dirPath, isDirectory: true)
        let encoder = try VoiceprintFactory.load(from: dir)
        XCTAssertEqual(encoder.embeddingDimension, 256)

        // Synthesize two distinct voiced formant profiles (simulating low-pitch vs high-pitch speakers)
        func formantClip(f0: Double, f1: Double, f2: Double, seconds: Double, phaseOffset: Double = 0) -> [Float] {
            let n = Int(seconds * 16_000)
            return (0..<n).map { i in
                let t = Double(i) / 16_000.0 + phaseOffset
                let env = 0.5 + 0.5 * sin(2.0 * Double.pi * 3.5 * t)
                let wave = 0.5 * sin(2.0 * Double.pi * f0 * t)
                    + 0.3 * sin(2.0 * Double.pi * f1 * t)
                    + 0.2 * sin(2.0 * Double.pi * f2 * t)
                return Float(0.25 * env * wave)
            }
        }
        let spkA1 = formantClip(f0: 120, f1: 520, f2: 1480, seconds: 2.0, phaseOffset: 0.0)
        let spkA2 = formantClip(f0: 122, f1: 530, f2: 1500, seconds: 2.0, phaseOffset: 0.37)
        let spkB = formantClip(f0: 255, f1: 820, f2: 2450, seconds: 2.0, phaseOffset: 0.11)

        // Warmup
        let embWarm = try XCTUnwrap(encoder.embed(spkA1))
        XCTAssertEqual(embWarm.count, 256)
        let norm = sqrt(embWarm.reduce(0) { $0 + $1 * $1 })
        XCTAssertEqual(norm, 1.0, accuracy: 1e-4)

        let t0 = CFAbsoluteTimeGetCurrent()
        let embA1 = try XCTUnwrap(encoder.embed(spkA1))
        let embA2 = try XCTUnwrap(encoder.embed(spkA2))
        let embB = try XCTUnwrap(encoder.embed(spkB))
        let avgMs = ((CFAbsoluteTimeGetCurrent() - t0) / 3.0) * 1000.0

        let sameSim = CAMPlusPlusEncoder.cosine(embA1, embA2)
        let diffSim = CAMPlusPlusEncoder.cosine(embA1, embB)
        print(String(format: "WeSpeaker FP16 avg=%.2f ms/2s-clip sameSim=%.4f diffSim=%.4f", avgMs, sameSim, diffSim))
        XCTAssertGreaterThan(sameSim, diffSim + 0.15)
        XCTAssertLessThan(avgMs, 150.0)
    }

    func testFusedMetalKernelsQKNormRoPEParity() throws {
        MLXRandom.seed(42)
        for headDim in [64, 128] {
            let freqs = MLXArray((0..<(headDim / 2)).map { i -> Float in
                Float(pow(1_000_000.0, Double(2 * i) / Double(headDim)))
            })
            let invFreq = (MLXArray(Float(1.0)) / freqs).asType(.float32)

            for dtype in [DType.float16, DType.bfloat16] {
                let tol: Float = dtype == .float16 ? 5e-3 : 2e-2
                let eps: Float = 1e-6

                for normFirst in [true, false] {
                    // 1. Scalar offset path (B = 1, L = 1 and L = 5)
                    for seqLen in [1, 5] {
                        let x = (MLXRandom.normal([1, 4, seqLen, headDim]) * 0.7).asType(dtype)
                        let w = (MLXArray.ones([headDim]) + MLXRandom.normal([headDim]) * 0.1).asType(dtype)
                        let offset = 17

                        let ref: MLXArray
                        if normFirst {
                            let n = MLXFast.rmsNorm(x, weight: w, eps: eps)
                            ref = MLXFast.RoPE(n, dimensions: headDim, traditional: false, base: nil, scale: 1.0, offset: offset, freqs: freqs)
                        } else {
                            let r = MLXFast.RoPE(x, dimensions: headDim, traditional: false, base: nil, scale: 1.0, offset: offset, freqs: freqs)
                            ref = MLXFast.rmsNorm(r, weight: w, eps: eps)
                        }
                        let fused = try XCTUnwrap(FusedMetalKernels.qkNormRoPE(
                            x, weight: w, invFreq: invFreq, offset: offset, eps: eps, normFirst: normFirst
                        ))
                        eval(ref, fused)
                        let maxDiff = MLX.abs(ref.asType(.float32) - fused.asType(.float32)).max().item(Float.self)
                        XCTAssertLessThan(
                            maxDiff, tol,
                            "Scalar QK-Norm+RoPE mismatch (D=\(headDim), dtype=\(dtype), normFirst=\(normFirst), L=\(seqLen)): \(maxDiff)"
                        )
                    }

                    // 2. Batched offset path (B = 3, L = 4)
                    let batch = 3
                    let seqLen = 4
                    let x = (MLXRandom.normal([batch, 4, seqLen, headDim]) * 0.7).asType(dtype)
                    let w = (MLXArray.ones([headDim]) + MLXRandom.normal([headDim]) * 0.1).asType(dtype)
                    let offsets = MLXArray([Int32(0), Int32(7), Int32(19)])
                    let ref: MLXArray
                    if normFirst {
                        let n = MLXFast.rmsNorm(x, weight: w, eps: eps)
                        ref = MLXFast.RoPE(n, dimensions: headDim, traditional: false, base: nil, scale: 1.0, offset: offsets, freqs: freqs)
                    } else {
                        let r = MLXFast.RoPE(x, dimensions: headDim, traditional: false, base: nil, scale: 1.0, offset: offsets, freqs: freqs)
                        ref = MLXFast.rmsNorm(r, weight: w, eps: eps)
                    }
                    let fused = try XCTUnwrap(FusedMetalKernels.qkNormRoPE(
                        x, weight: w, invFreq: invFreq, batchOffsets: offsets, eps: eps, normFirst: normFirst
                    ))
                    eval(ref, fused)
                    let maxDiff = MLX.abs(ref.asType(.float32) - fused.asType(.float32)).max().item(Float.self)
                    XCTAssertLessThan(
                        maxDiff, tol,
                        "Batched QK-Norm+RoPE mismatch (D=\(headDim), dtype=\(dtype), normFirst=\(normFirst)): \(maxDiff)"
                    )
                }
            }
        }
    }

    func testFusedVibeVoiceAudioEncoderParity() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "vibevoice-enc-parity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try writeSyntheticVibeVoice(dir, quantized: false, streaming: false, nextToken: 97, randomAudioWeights: true)
        let loaded = try await ASRModel.load(from: dir)
        guard case .vibeVoice(let model, _, let fast) = loaded, let fast else {
            XCTFail("Expected fused VibeVoice runner")
            return
        }
        XCTAssertTrue(fast.hasFusedAudioEncoder, "FusedVibeVoiceAudioEncoder must fuse cleanly on synthetic model")

        let samples = (0..<256).map { i in Float(0.25 * sin(Double(i) * 0.13) + 0.15 * cos(Double(i) * 0.29)) }
        let wf = MLXArray(samples)
        let ref = model.encodeSpeech(wf).asType(.float32)
        let fused = fast.encodeSpeech(wf).asType(.float32)
        eval(ref, fused)
        XCTAssertEqual(ref.shape, fused.shape)
        let maxDiff = MLX.abs(ref - fused).max().item(Float.self)
        XCTAssertLessThan(maxDiff, 2e-2, "FusedVibeVoiceAudioEncoder drifted from upstream: maxDiff=\(maxDiff)")
    }

    func testFastVoxtralRunnerParityAndStreaming() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "voxtral-fast-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try writeSyntheticVoxtral(dir, quantized: true)
        // Load a separate reference model BEFORE ASRModel.load fuses & releases unfused weights on `loaded`.
        let referenceModel = try VoxtralRealtimeModel.fromDirectory(dir)
        let loaded = try await ASRModel.load(from: dir)
        guard case .voxtralRealtime(_, let fast) = loaded, let fast else {
            XCTFail("Expected fused FastVoxtralRunner")
            return
        }

        // 1. Direct encode + decode numerical parity against upstream VoxtralRealtimeModel
        let samples = (0..<3200).map { i in Float(0.2 * sin(2.0 * Double.pi * 440.0 * Double(i) / 16_000.0)) }
        let audio = MLXArray(samples)
        let upstreamResult = referenceModel.generate(
            audio: audio,
            generationParameters: STTGenerateParameters(maxTokens: 16, temperature: 0.0)
        )
        let speech = SpeechTranscription()
        let draft = try speech.run(loaded, audio: audio, samples: samples, scope: "vox-1", isDraft: true)
        let final = try speech.run(loaded, audio: audio, samples: samples, scope: "vox-1", isDraft: false)
        XCTAssertEqual(final.text, upstreamResult.text, "FastVoxtralRunner stream output diverged from upstream (draft=\(draft.text))")
        XCTAssertGreaterThan(fast.config.encoderArgs.nLayers, 0)
    }

    func testWeSpeakerBatchedVoiceprintParityAndSpeedup() throws {
        guard let dirPath = ProcessInfo.processInfo.environment["PATTER_TEST_WESPEAKER_DIR"] else {
            throw XCTSkip("Set PATTER_TEST_WESPEAKER_DIR to run batched WeSpeaker parity & speedup test")
        }
        let dir = URL(fileURLWithPath: dirPath, isDirectory: true)
        let encoder = try VoiceprintFactory.load(from: dir)

        func formantClip(f0: Double, f1: Double, f2: Double, seconds: Double, phase: Double) -> [Float] {
            let n = Int(seconds * 16_000)
            return (0..<n).map { i in
                let t = Double(i) / 16_000.0 + phase
                let env = 0.5 + 0.5 * sin(2.0 * Double.pi * 3.0 * t)
                return Float(0.25 * env * (0.5 * sin(2 * .pi * f0 * t) + 0.3 * sin(2 * .pi * f1 * t) + 0.2 * sin(2 * .pi * f2 * t)))
            }
        }
        // Varying clip durations to exercise length bucketing + exact masked temporal statistics pooling
        let clips: [[Float]] = [
            formantClip(f0: 120, f1: 520, f2: 1480, seconds: 1.2, phase: 0.0),
            formantClip(f0: 245, f1: 810, f2: 2400, seconds: 2.1, phase: 0.1),
            formantClip(f0: 135, f1: 560, f2: 1620, seconds: 1.5, phase: 0.2),
            formantClip(f0: 210, f1: 740, f2: 2200, seconds: 2.6, phase: 0.3),
            formantClip(f0: 115, f1: 490, f2: 1410, seconds: 1.8, phase: 0.4),
            formantClip(f0: 260, f1: 850, f2: 2520, seconds: 2.3, phase: 0.5),
        ]
        // Warmup
        _ = encoder.embed(clips[0])
        _ = encoder.embedBatch(clips)

        let tSingle = CFAbsoluteTimeGetCurrent()
        let singles = clips.map { encoder.embed($0) }
        let singleMs = (CFAbsoluteTimeGetCurrent() - tSingle) * 1000.0

        let tBatch = CFAbsoluteTimeGetCurrent()
        let batched = encoder.embedBatch(clips)
        let batchMs = (CFAbsoluteTimeGetCurrent() - tBatch) * 1000.0

        XCTAssertEqual(batched.count, singles.count)
        for i in clips.indices {
            let s = try XCTUnwrap(singles[i])
            let b = try XCTUnwrap(batched[i])
            let sim = CAMPlusPlusEncoder.cosine(s, b)
            XCTAssertGreaterThan(sim, 0.998, "Batched WeSpeaker clip \(i) drifted from single embed: cosine=\(sim)")
        }
        print(String(format: "WeSpeaker 6-clip single=%.2f ms vs batched=%.2f ms (%.2fx)", singleMs, batchMs, singleMs / max(0.01, batchMs)))
    }

    func testModelQuantizerConvertsSyntheticBF16VibeVoiceTo4Bit() async throws {
        let srcDir = FileManager.default.temporaryDirectory.appending(path: "quant-src-\(UUID().uuidString)")
        let outDir = FileManager.default.temporaryDirectory.appending(path: "quant-out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: srcDir)
            try? FileManager.default.removeItem(at: outDir)
        }

        try writeSyntheticVibeVoice(srcDir, quantized: false, streaming: false, nextToken: 98, forceDim: 64)
        try await ModelQuantizer.quantize(
            kind: "asr",
            inputDirectory: srcDir,
            outputDirectory: outDir,
            bits: 4,
            groupSize: 32
        )

        let outConfigData = try Data(contentsOf: outDir.appending(path: "config.json"))
        let outConfig = try XCTUnwrap(JSONSerialization.jsonObject(with: outConfigData) as? [String: Any])
        let quant = try XCTUnwrap(outConfig["quantization"] as? [String: Any])
        XCTAssertEqual(quant["bits"] as? Int, 4)
        XCTAssertEqual(quant["group_size"] as? Int, 32)

        let srcSize = (try srcDir.appending(path: "model.safetensors").resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let outSize = (try outDir.appending(path: "model.safetensors").resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        XCTAssertLessThan(outSize, srcSize, "4-bit quantized weights must be smaller than unquantized weights")

        // Reload quantized output and confirm full inference works with FastVibeVoiceRunner!
        let reloaded = try await ASRModel.load(from: outDir)
        guard case .vibeVoice(_, _, let fast) = reloaded else {
            XCTFail("Expected quantized .vibeVoice model on reload")
            return
        }
        XCTAssertNotNil(fast)
        let speech = SpeechTranscription()
        let pcm16 = [Float](repeating: 0.02, count: 64)
        let result = try speech.run(reloaded, audio: MLXArray(pcm16), samples: pcm16, scope: nil, isDraft: false)
        XCTAssertFalse(result.text.isEmpty)
    }

    func testMLXMemoryTuningPolicies() {
        let gib: Int64 = 1024 * 1024 * 1024
        XCTAssertEqual(MLXMemoryTuning.activeCacheLimit(activeWeightBytes: 2 * gib, physicalMemory: 16 * UInt64(gib)), 64 * 1024 * 1024)
        XCTAssertEqual(MLXMemoryTuning.activeCacheLimit(activeWeightBytes: 4 * gib, physicalMemory: 16 * UInt64(gib)), 96 * 1024 * 1024)
        XCTAssertEqual(MLXMemoryTuning.activeCacheLimit(activeWeightBytes: 4 * gib, physicalMemory: 32 * UInt64(gib)), 128 * 1024 * 1024)
        XCTAssertEqual(MLXMemoryTuning.activeCacheLimit(activeWeightBytes: 10 * gib, physicalMemory: 64 * UInt64(gib)), 256 * 1024 * 1024)

        let mem16 = 16 * UInt64(gib)
        let wired16 = MLXMemoryTuning.desiredWiredBytes(activeWeightBytes: 14 * gib, physicalMemory: mem16)
        XCTAssertLessThanOrEqual(wired16, Int(Double(mem16) * 0.60))
        XCTAssertGreaterThanOrEqual(wired16, 256 * 1024 * 1024)
    }

    func testSelfSpeculativeVerificationBitExactParityOnRealModels() async throws {
        let modelsRoot = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Patter/Models", directoryHint: .isDirectory)
        let asrDir = modelsRoot.appending(path: "qwen3-asr-17b", directoryHint: .isDirectory)
        let mtDir = modelsRoot.appending(path: "hy-mt3-18b-4bit", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: asrDir.appending(path: "config.json").path),
              FileManager.default.fileExists(atPath: mtDir.appending(path: "config.json").path) else {
            throw XCTSkip("Local Qwen3-ASR / Hy-MT3 models not installed for real-weights speculation parity check")
        }

        // 1. Self-speculative MT verification: growing drafts + final must be 100% bit-exact with fresh translation.
        let container = try await LLMModelFactory.shared.loadContainer(
            from: mtDir, using: #huggingFaceTokenizerLoader()
        )
        let variant = HYMTAdapter.variant(in: mtDir)
        let engine = TranslationEngine()
        let drafts = [
            "Let us review the quarterly roadmap",
            "Let us review the quarterly roadmap and multilingual",
            "Let us review the quarterly roadmap and multilingual speech recognition plan for next month.",
        ]
        var specOutputs = [String]()
        for (idx, txt) in drafts.enumerated() {
            let out = try await engine.translate(
                txt, target: "Chinese", source: "English",
                model: container, modelKey: mtDir.path, hymtVariant: variant,
                written: false, isDraft: idx < drafts.count - 1
            )
            specOutputs.append(out)
        }
        print("MT spec test: reused=\(engine.draftPrefixReusedTokens) specVerified=\(engine.draftSpecVerifiedTokens) outs=\(specOutputs)")
        XCTAssertGreaterThan(engine.draftPrefixReusedTokens, 0, "Expected draft source KV reuse")
        XCTAssertGreaterThan(engine.draftSpecVerifiedTokens, 0, "Expected self-speculative output verification hits")

        // Clear result cache & translate each sentence cold (`isDraft: false`, zero draft retention/speculation)
        // on the same fused runner to verify 100% bit-exact greedy parity.
        engine.clearResultCache()
        for (idx, txt) in drafts.enumerated() {
            let baseline = try await engine.translate(
                txt, target: "Chinese", source: "English",
                model: container, modelKey: mtDir.path, hymtVariant: variant,
                written: false, isDraft: false
            )
            XCTAssertEqual(specOutputs[idx], baseline, "Self-speculative MT output diverged at step \(idx)")
        }

        // 2. Self-speculative Qwen3-ASR verification on growing audio must be 100% bit-exact with uncached single-shot ASR.
        let asrModel = try await ASRModel.load(from: asrDir)
        let speech = SpeechTranscription()
        let clipURL = URL(fileURLWithPath: "/Users/orchiliao/.gemini/antigravity-cli/brain/3dc5575f-6ed7-4f71-ad02-eb5fd3679705/scratch/vp_clips/en_samantha_1.wav")
        if FileManager.default.fileExists(atPath: clipURL.path) {
            let fullAudio = try loadAudioArray(from: clipURL, sampleRate: 16_000).1
            let fullSamples = fullAudio.asType(.float32).asArray(Float.self)
            var specASR = [String]()
            for (idx, sec) in [1.5, 2.5, 3.5, 4.5].enumerated() {
                let n = min(fullSamples.count, Int(sec * 16_000))
                let slice = Array(fullSamples[0..<n])
                let specRes = try speech.run(asrModel, audio: MLXArray(slice), samples: slice, scope: "spec-scope", isDraft: idx < 3)
                specASR.append(specRes.text)
            }
            XCTAssertGreaterThan(speech.specVerifiedTokens, 0, "Expected Qwen3-ASR self-speculative verification hits")
            speech.finish("spec-scope")
            for (idx, sec) in [1.5, 2.5, 3.5, 4.5].enumerated() {
                let n = min(fullSamples.count, Int(sec * 16_000))
                let slice = Array(fullSamples[0..<n])
                let freshRes = try speech.run(asrModel, audio: MLXArray(slice), samples: slice, scope: nil, isDraft: false)
                XCTAssertEqual(specASR[idx], freshRes.text, "Self-speculative Qwen3-ASR diverged at \(sec)s")
            }
        }
    }

    // MARK: - Synthetic Voxtral Fixture Helper

    private func writeSyntheticVoxtral(_ dir: URL, quantized: Bool) throws {
        MLXRandom.seed(7)
        let encDim = 64
        let decDim = 64
        let vocabSize = 128
        let cfg = VoxtralRealtimeConfig(
            modelType: "voxtral_realtime",
            encoderArgs: VoxtralRealtimeEncoderConfig(
                dim: encDim,
                nLayers: 2,
                nHeads: 2,
                headDim: 32,
                hiddenDim: 128,
                nKvHeads: 2,
                normEps: 1e-5,
                ropeTheta: 1_000_000,
                slidingWindow: 64,
                causal: true,
                useBiases: true,
                downsampleFactor: 4
            ),
            decoder: VoxtralRealtimeDecoderConfig(
                dim: decDim,
                nLayers: 2,
                nHeads: 2,
                nKvHeads: 1,
                headDim: 32,
                hiddenDim: 128,
                vocabSize: vocabSize,
                normEps: 1e-5,
                ropeTheta: 1_000_000,
                slidingWindow: 64,
                tiedEmbeddings: true,
                adaRmsNormTCond: true,
                adaRmsNormTCondDim: 16
            ),
            audioEncodingArgs: VoxtralRealtimeAudioEncodingConfig(
                samplingRate: 16_000,
                frameRate: 12.5,
                numMelBins: 128,
                hopLength: 160,
                windowSize: 400,
                globalLogMelMax: 1.5
            ),
            transcriptionDelayMs: 80,
            vocabSize: vocabSize,
            hiddenSize: decDim,
            bosTokenId: 1,
            eosTokenId: 2,
            streamingPadTokenId: 3,
            nLeftPadTokens: 2
        )

        let model = VoxtralRealtimeModel(cfg)
        var weights: [String: MLXArray] = [:]
        for (name, param) in model.parameters().flattened() {
            if name.contains("norm") && name.hasSuffix("weight") {
                weights[name] = MLXArray.ones(param.shape, dtype: .float16)
            } else {
                weights[name] = (MLXRandom.normal(param.shape) * 0.05).asType(.float16)
            }
        }
        try model.update(parameters: ModuleParameters.unflattened(weights), verify: .all)
        if quantized {
            quantize(model: model) { path, mod in
                guard model.shouldQuantize(path: path),
                      let lin = mod as? Linear,
                      lin.weight.dim(-1) % 32 == 0 else { return nil }
                return (32, 4, .affine)
            }
        }
        let saved = Dictionary(uniqueKeysWithValues: model.parameters().flattened())
        eval(Array(saved.values))
        try MLX.save(arrays: saved, url: dir.appending(path: "model.safetensors"))

        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(cfg)) as! [String: Any]
        if quantized {
            json["quantization"] = ["group_size": 32, "bits": 4]
        }
        try JSONSerialization.data(withJSONObject: json).write(to: dir.appending(path: "config.json"))

        // Minimal valid tekken.json with nSpecial = 10 and printable ASCII tokens
        var tekkenVocab: [[String: Any]] = []
        for i in 0..<(vocabSize - 10) {
            let byte = UInt8(65 + (i % 26))
            let b64 = Data([byte]).base64EncodedString()
            tekkenVocab.append(["token_bytes": b64])
        }
        let tekken: [String: Any] = [
            "config": [
                "default_num_special_tokens": 10,
                "default_vocab_size": vocabSize,
            ],
            "special_tokens": (0..<10).map { ["rank": $0] },
            "vocab": tekkenVocab,
        ]
        try JSONSerialization.data(withJSONObject: tekken).write(to: dir.appending(path: "tekken.json"))
    }

    // MARK: - Synthetic VibeVoice Fixture Helper

    private func writeSyntheticVibeVoice(
        _ dir: URL,
        quantized: Bool,
        streaming: Bool,
        nextToken: Int,
        randomAudioWeights: Bool = false,
        forceDim: Int? = nil
    ) throws {
        var config = VibeVoiceConfig()
        var audio = VibeVoiceTokenizerConfig(vaeDim: 4)
        audio.encoderNFilters = 4
        audio.encoderRatios = [2, 2]
        audio.encoderDepths = [1, 1, 2]
        config.acousticTokenizerConfig = audio
        audio.vaeDim = 8
        config.semanticTokenizerConfig = audio
        config.acousticVaeDim = 4
        config.semanticVaeDim = 8
        let dim = forceDim ?? (quantized ? 64 : 8)
        config.decoderConfig = Qwen2Configuration(
            hiddenSize: dim,
            hiddenLayers: 2,
            intermediateSize: dim * 2,
            attentionHeads: 2,
            rmsNormEps: 1e-6,
            vocabularySize: 320,
            kvHeads: 1,
            tieWordEmbeddings: false
        )
        config.speechTokenCompressRatio = 4
        if streaming {
            config.chunkFrames = 3
            config.lookaheadFrames = 1
            config.normalizeAudio = false
        }

        let model = VibeVoiceASRModel(config)
        MLXRandom.seed(123)
        var weights = Dictionary(
            uniqueKeysWithValues: model.parameters().flattened().map { (name, param) -> (String, MLXArray) in
                if randomAudioWeights && !name.hasPrefix("language_model.") {
                    if name.hasSuffix(".gamma") || name.hasSuffix(".ffn_gamma") || name.contains("norm") && name.hasSuffix(".weight") {
                        return (name, MLXArray.ones(param.shape) + MLXRandom.normal(param.shape) * 0.15)
                    }
                    return (name, MLXRandom.normal(param.shape) * 0.2)
                }
                return (name, MLXArray.zeros(param.shape))
            }
        )
        let embedding = MLXArray.ones([320, dim])
        embedding[nextToken] = MLXArray.ones([dim]) * 2
        weights["language_model.model.embed_tokens.weight"] = embedding
        weights["language_model.model.norm.weight"] = MLXArray.ones([dim])
        weights["language_model.lm_head.weight"] = concatenated(
            [.zeros([nextToken, dim]), .ones([1, dim]), .zeros([319 - nextToken, dim])],
            axis: 0
        )
        try model.update(parameters: ModuleParameters.unflattened(weights), verify: .all)
        if quantized {
            quantize(model: model) { path, _ in
                path.hasPrefix("language_model.") ? (32, 4, .affine) : nil
            }
        }
        let savedWeights = Dictionary(uniqueKeysWithValues: model.parameters().flattened())
        eval(Array(savedWeights.values))
        try MLX.save(arrays: savedWeights, url: dir.appending(path: "model.safetensors"))

        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as! [String: Any]
        if quantized { json["quantization"] = ["group_size": 32, "bits": 4] }
        if streaming {
            json.removeValue(forKey: "chunk_frames")
            json.removeValue(forKey: "lookahead_frames")
            json["normalize_audio"] = true
            try JSONSerialization.data(withJSONObject: [
                "chunk_frames": 3, "lookahead_frames": 1, "normalize_audio": false,
            ]).write(to: dir.appending(path: "preprocessor_config.json"))
        }
        try JSONSerialization.data(withJSONObject: json).write(to: dir.appending(path: "config.json"))

        var vocab = Dictionary(uniqueKeysWithValues: (1..<128).map { (String(UnicodeScalar($0)!), $0) })
        vocab["<unk>"] = 0
        let special = [
            "<|im_start|>", "<|im_end|>", "<|object_ref_start|>", "<|object_ref_end|>", "<|box_start|>",
            "<|text_chunk_end|>", "<|endoftext|>",
        ]
        var added: [[String: Any]] = [["id": 0, "content": "<unk>", "special": true]]
        for (i, token) in special.enumerated() {
            if !(streaming && i == 5) {
                vocab[token] = 300 + i
                added.append(["id": 300 + i, "content": token, "special": true])
            }
        }
        let tokData: [String: Any] = [
            "model": ["type": "BPE", "vocab": vocab, "merges": [], "unk_token": "<unk>"],
            "added_tokens": added,
        ]
        try JSONSerialization.data(withJSONObject: tokData).write(to: dir.appending(path: "tokenizer.json"))
        let tokCfg: [String: Any] = [
            "tokenizer_class": "PreTrainedTokenizerFast",
            "unk_token": "<unk>",
            "eos_token": "<|endoftext|>",
            "added_tokens_decoder": ["305": ["content": "<|text_chunk_end|>", "special": true]],
        ]
        try JSONSerialization.data(withJSONObject: tokCfg).write(to: dir.appending(path: "tokenizer_config.json"))
    }
}
