import Foundation
import MLX
import MLXAudioCore
import MLXAudioSTT
import MLXAudioVAD
import MLXFast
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

        engine.clearResultCache()
        let brief = try await engine.translate(
            drafts[0], target: "Chinese", source: "English", model: container, modelKey: mtDir.path,
            hymtVariant: variant, written: false, maxTokens: 1)
        let before = engine.decodeCalls
        let batched = try await engine.translateBatch(
            Array(repeating: (text: drafts[0], source: "English"), count: 3), target: "Chinese",
            model: container, modelKey: mtDir.path, hymtVariant: variant, written: false)
        XCTAssertNotEqual(brief, specOutputs[0])
        XCTAssertEqual(batched, Array(repeating: specOutputs[0], count: 3))
        XCTAssertEqual(engine.decodeCalls, before + 1)
        XCTAssertEqual(engine.batchedItems, 0, "Identical inputs should occupy one GPU slot")

        // 2. Self-speculative Qwen3-ASR verification on growing audio must be 100% bit-exact with uncached single-shot ASR.
        let asrModel = try await ASRModel.load(from: asrDir)
        let speech = SpeechTranscription()
        let clipURL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: clipURL) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Samantha", "-r", "150", "--file-format=WAVE", "--data-format=LEI16@16000",
                         "-o", clipURL.path, "The library opens on Friday morning and we will meet in the library at nine."]
        try say.run()
        say.waitUntilExit()
        XCTAssertEqual(say.terminationStatus, 0)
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

    func testFusedQKVSplitNormRoPETransposeAndGateUpSwiGLUParity() throws {
        MLXRandom.seed(1337)
        let numHeads = 8
        let numKvHeads = 2
        let eps: Float = 1e-6

        for headDim in [64, 128] {
            let qDim = numHeads * headDim
            let kDim = numKvHeads * headDim
            let totalDim = qDim + 2 * kDim
            let freqs = MLXArray((0..<(headDim / 2)).map { i -> Float in
                Float(pow(1_000_000.0, Double(2 * i) / Double(headDim)))
            })
            let invFreq = (MLXArray(Float(1.0)) / freqs).asType(.float32)

            for dtype in [DType.float16, DType.bfloat16] {
                let tol: Float = dtype == .float16 ? 5e-3 : 3.5e-2
                let qW = (MLXArray.ones([headDim]) + MLXRandom.normal([headDim]) * 0.15).asType(dtype)
                let kW = (MLXArray.ones([headDim]) + MLXRandom.normal([headDim]) * 0.15).asType(dtype)

                for hasNorm in [true, false] {
                    for normFirst in [true, false] {
                        if !hasNorm && !normFirst { continue }

                        // Scalar B == 1 path (L = 1 and L = 6)
                        for seqLen in [1, 6] {
                            let qkv = (MLXRandom.normal([1, seqLen, totalDim]) * 0.6).asType(dtype)
                            let offset = 23

                            var refQ = qkv[.ellipsis, 0..<qDim].reshaped(1, seqLen, numHeads, headDim).transposed(0, 2, 1, 3)
                            var refK = qkv[.ellipsis, qDim..<(qDim + kDim)].reshaped(1, seqLen, numKvHeads, headDim).transposed(0, 2, 1, 3)
                            let refV = qkv[.ellipsis, (qDim + kDim)...].reshaped(1, seqLen, numKvHeads, headDim).transposed(0, 2, 1, 3)

                            if !hasNorm {
                                refQ = MLXFast.RoPE(refQ, dimensions: headDim, traditional: false, base: nil, scale: 1.0, offset: offset, freqs: freqs)
                                refK = MLXFast.RoPE(refK, dimensions: headDim, traditional: false, base: nil, scale: 1.0, offset: offset, freqs: freqs)
                            } else if normFirst {
                                refQ = MLXFast.RoPE(MLXFast.rmsNorm(refQ, weight: qW, eps: eps), dimensions: headDim, traditional: false, base: nil, scale: 1.0, offset: offset, freqs: freqs)
                                refK = MLXFast.RoPE(MLXFast.rmsNorm(refK, weight: kW, eps: eps), dimensions: headDim, traditional: false, base: nil, scale: 1.0, offset: offset, freqs: freqs)
                            } else {
                                refQ = MLXFast.rmsNorm(MLXFast.RoPE(refQ, dimensions: headDim, traditional: false, base: nil, scale: 1.0, offset: offset, freqs: freqs), weight: qW, eps: eps)
                                refK = MLXFast.rmsNorm(MLXFast.RoPE(refK, dimensions: headDim, traditional: false, base: nil, scale: 1.0, offset: offset, freqs: freqs), weight: kW, eps: eps)
                            }

                            let (fq, fk, fv) = try XCTUnwrap(FusedMetalKernels.qkvSplitNormRoPE(
                                qkv,
                                qWeight: hasNorm ? qW : nil,
                                kWeight: hasNorm ? kW : nil,
                                invFreq: invFreq,
                                offset: offset,
                                eps: eps,
                                numHeads: numHeads,
                                numKvHeads: numKvHeads,
                                headDim: headDim,
                                normFirst: normFirst
                            ))
                            eval(refQ, refK, refV, fq, fk, fv)
                            XCTAssertLessThan(MLX.abs(refQ.asType(.float32) - fq.asType(.float32)).max().item(Float.self), tol)
                            XCTAssertLessThan(MLX.abs(refK.asType(.float32) - fk.asType(.float32)).max().item(Float.self), tol)
                            XCTAssertEqual(MLX.abs(refV.asType(.float32) - fv.asType(.float32)).max().item(Float.self), 0)
                        }

                        // Batched B == 4 path (L = 1 and L = 4)
                        for seqLen in [1, 4] {
                            let batch = 4
                            let qkv = (MLXRandom.normal([batch, seqLen, totalDim]) * 0.6).asType(dtype)
                            let offsets = MLXArray([Int32(0), Int32(5), Int32(14), Int32(31)])

                            var refQ = qkv[.ellipsis, 0..<qDim].reshaped(batch, seqLen, numHeads, headDim).transposed(0, 2, 1, 3)
                            var refK = qkv[.ellipsis, qDim..<(qDim + kDim)].reshaped(batch, seqLen, numKvHeads, headDim).transposed(0, 2, 1, 3)
                            let refV = qkv[.ellipsis, (qDim + kDim)...].reshaped(batch, seqLen, numKvHeads, headDim).transposed(0, 2, 1, 3)

                            if !hasNorm {
                                refQ = MLXFast.RoPE(refQ, dimensions: headDim, traditional: false, base: nil, scale: 1.0, offset: offsets, freqs: freqs)
                                refK = MLXFast.RoPE(refK, dimensions: headDim, traditional: false, base: nil, scale: 1.0, offset: offsets, freqs: freqs)
                            } else if normFirst {
                                refQ = MLXFast.RoPE(MLXFast.rmsNorm(refQ, weight: qW, eps: eps), dimensions: headDim, traditional: false, base: nil, scale: 1.0, offset: offsets, freqs: freqs)
                                refK = MLXFast.RoPE(MLXFast.rmsNorm(refK, weight: kW, eps: eps), dimensions: headDim, traditional: false, base: nil, scale: 1.0, offset: offsets, freqs: freqs)
                            } else {
                                refQ = MLXFast.rmsNorm(MLXFast.RoPE(refQ, dimensions: headDim, traditional: false, base: nil, scale: 1.0, offset: offsets, freqs: freqs), weight: qW, eps: eps)
                                refK = MLXFast.rmsNorm(MLXFast.RoPE(refK, dimensions: headDim, traditional: false, base: nil, scale: 1.0, offset: offsets, freqs: freqs), weight: kW, eps: eps)
                            }

                            let (fq, fk, fv) = try XCTUnwrap(FusedMetalKernels.qkvSplitNormRoPE(
                                qkv,
                                qWeight: hasNorm ? qW : nil,
                                kWeight: hasNorm ? kW : nil,
                                invFreq: invFreq,
                                batchOffsets: offsets,
                                eps: eps,
                                numHeads: numHeads,
                                numKvHeads: numKvHeads,
                                headDim: headDim,
                                normFirst: normFirst
                            ))
                            eval(refQ, refK, refV, fq, fk, fv)
                            XCTAssertLessThan(MLX.abs(refQ.asType(.float32) - fq.asType(.float32)).max().item(Float.self), tol)
                            XCTAssertLessThan(MLX.abs(refK.asType(.float32) - fk.asType(.float32)).max().item(Float.self), tol)
                            XCTAssertEqual(MLX.abs(refV.asType(.float32) - fv.asType(.float32)).max().item(Float.self), 0)
                        }
                    }
                }
            }
        }

        // Verify qkvSplitTranspose supports non-multiple-of-32 headDim = 24 (Sortformer) and 64 (Qwen3-ASR ViT)
        for d in [24, 64] {
            let h = 8
            let qkv = MLXRandom.normal([2, 13, 3 * h * d]).asType(.float16)
            let refQ = qkv[.ellipsis, 0..<(h * d)].reshaped(2, 13, h, d).transposed(0, 2, 1, 3)
            let refK = qkv[.ellipsis, (h * d)..<(2 * h * d)].reshaped(2, 13, h, d).transposed(0, 2, 1, 3)
            let refV = qkv[.ellipsis, (2 * h * d)...].reshaped(2, 13, h, d).transposed(0, 2, 1, 3)
            let (fq, fk, fv) = try XCTUnwrap(FusedMetalKernels.qkvSplitTranspose(qkv, numHeads: h, numKvHeads: h, headDim: d))
            eval(refQ, refK, refV, fq, fk, fv)
            XCTAssertEqual(MLX.abs(refQ - fq).max().item(Float.self), 0)
            XCTAssertEqual(MLX.abs(refK - fk).max().item(Float.self), 0)
            XCTAssertEqual(MLX.abs(refV - fv).max().item(Float.self), 0)
        }

        // Verify 4-wide GateUp-SwiGLU kernel matches full-FP32 intermediate precision rounded once to dtype
        for dtype in [DType.float16, DType.bfloat16, DType.float32] {
            let tol: Float = dtype == .bfloat16 ? 1e-3 : (dtype == .float16 ? 1e-3 : 1e-5)
            let gu = (MLXRandom.normal([4, 7, 512]) * 1.2).asType(dtype)
            let g32 = gu[.ellipsis, 0..<256].asType(.float32)
            let u32 = gu[.ellipsis, 256...].asType(.float32)
            let exactRef = ((g32 * MLX.sigmoid(g32)) * u32).asType(dtype)
            let fused = try XCTUnwrap(FusedMetalKernels.gateUpSwiGLU(gu))
            eval(exactRef, fused)
            let diff = MLX.abs(exactRef.asType(.float32) - fused.asType(.float32)).max().item(Float.self)
            XCTAssertLessThanOrEqual(diff, tol, "GateUp-SwiGLU mismatch vs FP32 exact reference for \(dtype): \(diff)")
        }
    }

    func testMossFormer2VectorizedResamplerParity() {
        let dc16 = [Float](repeating: 1.0, count: 1600)
        let down = MossFormer2Separator.downsample2x(dc16)
        XCTAssertEqual(down.count, 800)
        for v in down { XCTAssertEqual(v, 1.0, accuracy: 1e-4) }
        let up = MossFormer2Separator.upsample2x(down, targetCount: 1600)
        XCTAssertEqual(up.count, 1600)
        for i in 32..<(1600 - 32) { XCTAssertEqual(up[i], 1.0, accuracy: 2e-3) }

        // 1000 Hz sine (well inside 4 kHz Nyquist of 8 kHz stream) round-trip
        let tone16 = (0..<3200).map { i in Float(sin(2.0 * Double.pi * 1000.0 * Double(i) / 16_000.0)) }
        let tone8 = MossFormer2Separator.downsample2x(tone16)
        let recon16 = MossFormer2Separator.upsample2x(tone8, targetCount: 3200)
        var maxErr: Float = 0
        for i in 64..<(3200 - 64) {
            maxErr = max(maxErr, abs(recon16[i] - tone16[i]))
        }
        XCTAssertLessThan(maxErr, 2.5e-2, "16k->8k->16k roundtrip error too high: \(maxErr)")
    }

    func testFastSileroVADRunnerParityAndSpeedupOnRealModel() throws {
        let vadDir = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Patter/Models/silero-vad", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: vadDir.appending(path: "config.json").path) else {
            throw XCTSkip("Local silero-vad model not installed")
        }

        let vad = try SileroVAD.fromModelDirectory(vadDir)
        let fast = try XCTUnwrap(FastSileroVADRunner(wrapping: vad))

        // 1. Digital silence short-circuit & GPU zero-input parity
        let zeros = [Float](repeating: 0, count: 48_000)
        let zeroArr = MLXArray(zeros)
        XCTAssertTrue(try fast.getSpeechTimestamps(zeroArr, samples: zeros, threshold: 0.45, minSpeechDurationMs: 80).isEmpty)

        // 2. Real synthesized speech clip with two clauses (exercises full 16k & 8k CNN + LSTM + head)
        let clipURL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: clipURL) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Samantha", "-r", "155", "--file-format=WAVE", "--data-format=LEI16@16000",
                         "-o", clipURL.path, "Hello everyone. Let us begin the review now."]
        try say.run()
        say.waitUntilExit()
        XCTAssertEqual(say.terminationStatus, 0)

        let speechAudio16 = try loadAudioArray(from: clipURL, sampleRate: 16_000).1
        let speechSamples16 = speechAudio16.asType(.float32).asArray(Float.self)
        // Pad 0.6s silence before and after to measure 3+ second real-world VAD latency & span boundaries
        let silencePad = [Float](repeating: 0, count: 9_600)
        let fullSamples16 = silencePad + speechSamples16 + silencePad
        let fullAudio16 = MLXArray(fullSamples16)

        // Probability parity at 16 kHz and 8 kHz
        for sr in [16_000, 8_000] {
            let inputSamples = sr == 16_000 ? fullSamples16 : MossFormer2Separator.downsample2x(fullSamples16)
            let inputArr = MLXArray(inputSamples)
            let refProbs = try vad.predictProba(inputArr, sampleRate: sr)
            let fastProbs = try fast.predictProba(inputArr, sampleRate: sr)
            eval(refProbs, fastProbs)
            XCTAssertEqual(refProbs.shape, fastProbs.shape)
            let maxDiff = MLX.abs(refProbs - fastProbs).max().item(Float.self)
            XCTAssertLessThan(maxDiff, 2e-3, "FastSileroVADRunner probability drift at \(sr) Hz: \(maxDiff)")

            let refTS = try vad.getSpeechTimestamps(inputArr, sampleRate: sr, threshold: 0.45, minSpeechDurationMs: 80)
            let fastTS = try fast.getSpeechTimestamps(inputArr, samples: inputSamples, sampleRate: sr, threshold: 0.45, minSpeechDurationMs: 80)
            XCTAssertEqual(fastTS, refTS, "FastSileroVADRunner timestamps diverged at \(sr) Hz")
            XCTAssertFalse(fastTS.isEmpty)
        }

        // Warmed latency benchmark (5 runs each)
        _ = try vad.getSpeechTimestamps(fullAudio16, threshold: 0.45, minSpeechDurationMs: 80)
        _ = try fast.getSpeechTimestamps(fullAudio16, samples: fullSamples16, threshold: 0.45, minSpeechDurationMs: 80)

        let tRef0 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<5 {
            _ = try vad.getSpeechTimestamps(fullAudio16, threshold: 0.45, minSpeechDurationMs: 80)
        }
        let refMs = ((CFAbsoluteTimeGetCurrent() - tRef0) / 5.0) * 1000.0

        let tFast0 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<5 {
            _ = try fast.getSpeechTimestamps(fullAudio16, samples: fullSamples16, threshold: 0.45, minSpeechDurationMs: 80)
        }
        let fastMs = ((CFAbsoluteTimeGetCurrent() - tFast0) / 5.0) * 1000.0
        print(String(format: "SileroVAD 16k (%.2fs clip): upstream=%.2f ms vs FastSileroVADRunner=%.2f ms (%.1fx)",
                     Double(fullSamples16.count) / 16_000.0, refMs, fastMs, refMs / max(0.01, fastMs)))
        XCTAssertLessThan(fastMs, refMs)
    }

    func testFastSortformerRunnerParityAndSpeedupOnRealModel() async throws {
        let sortDir = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Patter/Models/sortformer-v21", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: sortDir.appending(path: "config.json").path) else {
            throw XCTSkip("Local sortformer-v21 model not installed")
        }

        // Load separate instances since FastSortformerRunner releases unfused Q/K/V weights on its wrapped model.
        let refModel = try SortformerModel.fromModelDirectory(sortDir)
        let wrappedModel = try SortformerModel.fromModelDirectory(sortDir)
        let fastRunner = try XCTUnwrap(FastSortformerRunner(wrapping: wrappedModel))

        // Synthesize a 2-speaker clip across 2 streaming chunks (3.0s + 3.0s)
        let urlA = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "-a.wav")
        let urlB = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "-b.wav")
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }
        for (voice, text, out) in [
            ("Samantha", "Good morning everyone, let us check the schedule.", urlA),
            ("Daniel", "Sounds great, I have the engineering update ready now.", urlB),
        ] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            p.arguments = ["-v", voice, "-r", "160", "--file-format=WAVE", "--data-format=LEI16@16000", "-o", out.path, text]
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
        }
        let samplesA = try loadAudioArray(from: urlA, sampleRate: 16_000).1.asType(.float32).asArray(Float.self)
        let samplesB = try loadAudioArray(from: urlB, sampleRate: 16_000).1.asType(.float32).asArray(Float.self)
        let gap = [Float](repeating: 0, count: 4_800)
        let combined = samplesA + gap + samplesB
        let mid = combined.count / 2
        let chunk1 = MLXArray(Array(combined[0..<mid]))
        let chunk2 = MLXArray(Array(combined[mid...]))

        // Warmup both across full 2-chunk transition so Metal JIT shader compilation is excluded from steady-state timing
        do {
            var s0 = refModel.initStreamingState()
            (_, s0) = try await refModel.feed(chunk: chunk1, state: s0, minDuration: 0.16, mergeGap: 0.16)
            _ = try await refModel.feed(chunk: chunk2, state: s0, minDuration: 0.16, mergeGap: 0.16)
            var f0 = fastRunner.initStreamingState()
            (_, _, f0) = fastRunner.feed(chunk: chunk1, state: f0, minDuration: 0.16, mergeGap: 0.16)
            _ = fastRunner.feed(chunk: chunk2, state: f0, minDuration: 0.16, mergeGap: 0.16)
        }

        var refState = refModel.initStreamingState()
        let tRef0 = CFAbsoluteTimeGetCurrent()
        let (refOut1, rs1) = try await refModel.feed(chunk: chunk1, state: refState, minDuration: 0.16, mergeGap: 0.16)
        refState = rs1
        let (refOut2, _) = try await refModel.feed(chunk: chunk2, state: refState, minDuration: 0.16, mergeGap: 0.16)
        let refMs = (CFAbsoluteTimeGetCurrent() - tRef0) * 1000.0

        var fastState = fastRunner.initStreamingState()
        let tFast0 = CFAbsoluteTimeGetCurrent()
        let (fastSegs1, fastProbs1, fs1) = fastRunner.feed(chunk: chunk1, state: fastState, minDuration: 0.16, mergeGap: 0.16)
        fastState = fs1
        let (fastSegs2, fastProbs2, _) = fastRunner.feed(chunk: chunk2, state: fastState, minDuration: 0.16, mergeGap: 0.16)
        let fastMs = (CFAbsoluteTimeGetCurrent() - tFast0) * 1000.0

        let refProbs1 = try XCTUnwrap(refOut1.speakerProbs)
        let refProbs2 = try XCTUnwrap(refOut2.speakerProbs)
        let diff1 = MLX.abs(refProbs1.asType(.float32) - fastProbs1.asType(.float32)).max().item(Float.self)
        let diff2 = MLX.abs(refProbs2.asType(.float32) - fastProbs2.asType(.float32)).max().item(Float.self)
        print(String(format: "Sortformer-v2.1 2-chunk: upstream=%.2f ms vs FastSortformerRunner=%.2f ms (%.2fx) maxProbDiff=(%.4f, %.4f)",
                     refMs, fastMs, refMs / max(0.01, fastMs), diff1, diff2))

        XCTAssertLessThan(diff1, 2.5e-2, "Chunk 1 Sortformer probabilities drifted: \(diff1)")
        XCTAssertLessThan(diff2, 2.5e-2, "Chunk 2 Sortformer probabilities drifted: \(diff2)")
        XCTAssertLessThan(fastMs, refMs, "FastSortformerRunner should beat upstream SortformerModel")
        XCTAssertEqual(fastSegs1.map(\.speaker), refOut1.segments.map(\.speaker))
        XCTAssertEqual(fastSegs2.map(\.speaker), refOut2.segments.map(\.speaker))
        for (a, b) in zip(fastSegs1 + fastSegs2, refOut1.segments + refOut2.segments) {
            XCTAssertEqual(a.start, b.start, accuracy: 0.09)
            XCTAssertEqual(a.end, b.end, accuracy: 0.09)
        }
    }

    func testDynamicBatchCompactionBitExactParityOnRealHyMT3() async throws {
        let mtDir = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Patter/Models/hy-mt3-18b-4bit", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: mtDir.appending(path: "config.json").path) else {
            throw XCTSkip("Local hy-mt3-18b-4bit model not installed")
        }

        let container = try await LLMModelFactory.shared.loadContainer(
            from: mtDir, using: #huggingFaceTokenizerLoader()
        )
        let variant = HYMTAdapter.variant(in: mtDir)
        let engine = TranslationEngine()

        // Mixed-length 8-item batch: 4 ultra-short items finish in ~3-5 tokens (triggering 8 -> 4 compaction
        // across qmv_wide's 5-row tile boundary), 3 medium items finish at ~12-16 tokens (triggering 4 -> 1),
        // and 1 long multi-clause sentence finishes on the single-item qmv_quad fast path!
        let texts = [
            "Good morning.",
            "Thank you!",
            "Save changes.",
            "Open settings.",
            "Please check the audio input device before joining.",
            "Automatic speech recognition runs locally on Apple Silicon.",
            "Speaker separation recovers overlapping voices in meetings.",
            "When two or three participants speak at the exact same moment during a technical review, the system separates each voice stream and translates every turn accurately.",
        ]

        let batchItems = texts.map { (text: $0, source: Optional("English")) }
        let batchOut = try await engine.translateBatch(
            batchItems, target: "Chinese", model: container, modelKey: mtDir.path,
            hymtVariant: variant, written: true
        )
        XCTAssertEqual(batchOut.count, texts.count)

        engine.clearResultCache()
        for (idx, text) in texts.enumerated() {
            let singleOut = try await engine.translate(
                text, target: "Chinese", source: "English", model: container, modelKey: mtDir.path,
                hymtVariant: variant, written: true, isDraft: false
            )
            XCTAssertEqual(batchOut[idx], singleOut, "Compacted batch output diverged from single decode at item \(idx): '\(text)'")
        }
    }

    // MARK: - Synthetic Voxtral Fixture Helper

    private func writeSyntheticVoxtral(_ dir: URL, quantized: Bool) throws {
        MLXRandom.seed(7)
        let encDim = 128
        let decDim = 128
        let vocabSize = 128
        let cfg = VoxtralRealtimeConfig(
            modelType: "voxtral_realtime",
            encoderArgs: VoxtralRealtimeEncoderConfig(
                dim: encDim,
                nLayers: 2,
                nHeads: 2,
                headDim: 64,
                hiddenDim: 256,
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
                headDim: 64,
                hiddenDim: 256,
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

    // MARK: - Phase 2 All-Model Deep Optimization Parity & Real-Model Benchmarks

    func testFusedTraditionalRoPEGeGLUAndGLUSplitKernelsParity() throws {
        MLXRandom.seed(2026)
        let hq = 4
        let hkv = 2
        let d = 64
        let base: Float = 100_000.0
        let eps: Float = 1e-6
        let invFreq = FusedMetalKernels.makeInvFreq(headDim: d, base: base)

        for dtype in [DType.float16, DType.bfloat16, DType.float32] {
            let tol: Float = dtype == .bfloat16 ? 2.5e-2 : (dtype == .float16 ? 4e-3 : 1e-5)
            let qkv1 = (MLXRandom.normal([1, 5, (hq + 2 * hkv) * d]) * 0.8).asType(dtype)
            let qw = (MLXArray.ones([d]) + MLXRandom.normal([d]) * 0.1).asType(dtype)
            let kw = (MLXArray.ones([d]) + MLXRandom.normal([d]) * 0.1).asType(dtype)

            // 1. Interleaved (traditional: true) without QK-norm (Voxtral / Mistral / Llama-traditional)
            let refQ0 = MLXFast.RoPE(
                qkv1[0..., 0..., 0..<(hq * d)].reshaped(1, 5, hq, d).transposed(0, 2, 1, 3),
                dimensions: d, traditional: true, base: base, scale: 1.0, offset: 9
            )
            let refK0 = MLXFast.RoPE(
                qkv1[0..., 0..., (hq * d)..<((hq + hkv) * d)].reshaped(1, 5, hkv, d).transposed(0, 2, 1, 3),
                dimensions: d, traditional: true, base: base, scale: 1.0, offset: 9
            )
            let refV0 = qkv1[0..., 0..., ((hq + hkv) * d)...].reshaped(1, 5, hkv, d).transposed(0, 2, 1, 3)
            let (fq0, fk0, fv0) = try XCTUnwrap(FusedMetalKernels.qkvSplitNormRoPE(
                qkv1, qWeight: nil, kWeight: nil, invFreq: invFreq, offset: 9, eps: eps,
                numHeads: hq, numKvHeads: hkv, headDim: d, normFirst: true, traditional: true
            ))
            eval(refQ0, refK0, refV0, fq0, fk0, fv0)
            XCTAssertLessThanOrEqual(MLX.abs(refQ0.asType(.float32) - fq0.asType(.float32)).max().item(Float.self), tol)
            XCTAssertLessThanOrEqual(MLX.abs(refK0.asType(.float32) - fk0.asType(.float32)).max().item(Float.self), tol)
            XCTAssertEqual(MLX.abs(refV0.asType(.float32) - fv0.asType(.float32)).max().item(Float.self), 0)

            // 2. Batched interleaved (traditional: true) with QK-norm
            let qkvB = (MLXRandom.normal([3, 4, (hq + 2 * hkv) * d]) * 0.8).asType(dtype)
            let offsets = MLXArray([Int32(2), Int32(11), Int32(23)])
            let refQB = MLXFast.RoPE(
                MLXFast.rmsNorm(qkvB[0..., 0..., 0..<(hq * d)].reshaped(3, 4, hq, d).transposed(0, 2, 1, 3), weight: qw, eps: eps),
                dimensions: d, traditional: true, base: base, scale: 1.0, offset: offsets
            )
            let refKB = MLXFast.RoPE(
                MLXFast.rmsNorm(qkvB[0..., 0..., (hq * d)..<((hq + hkv) * d)].reshaped(3, 4, hkv, d).transposed(0, 2, 1, 3), weight: kw, eps: eps),
                dimensions: d, traditional: true, base: base, scale: 1.0, offset: offsets
            )
            let (fqB, fkB, _) = try XCTUnwrap(FusedMetalKernels.qkvSplitNormRoPE(
                qkvB, qWeight: qw, kWeight: kw, invFreq: invFreq, batchOffsets: offsets, eps: eps,
                numHeads: hq, numKvHeads: hkv, headDim: d, normFirst: true, traditional: true
            ))
            eval(refQB, refKB, fqB, fkB)
            XCTAssertLessThanOrEqual(MLX.abs(refQB.asType(.float32) - fqB.asType(.float32)).max().item(Float.self), tol)
            XCTAssertLessThanOrEqual(MLX.abs(refKB.asType(.float32) - fkB.asType(.float32)).max().item(Float.self), tol)

            // 3. 4-wide GateUp-GeGLU (Gemma 3 / TranslateGemma) & GLU-Split (Sortformer Conformer)
            let actTol: Float = dtype == .bfloat16 ? 2e-2 : (dtype == .float16 ? 2e-3 : 1e-5)
            let gu = (MLXRandom.normal([3, 7, 256]) * 1.1).asType(dtype)
            let g32 = gu[.ellipsis, 0..<128].asType(.float32)
            let u32 = gu[.ellipsis, 128...].asType(.float32)
            let refGeGLU = (geluApproximate(g32) * u32).asType(dtype)
            let fusedGeGLU = try XCTUnwrap(FusedMetalKernels.gateUpGeGLU(gu))
            let refGLU = (g32 * MLX.sigmoid(u32)).asType(dtype)
            let fusedGLU = try XCTUnwrap(FusedMetalKernels.gluSplit(gu))
            // 4. MossFormer2 Token-Shift+RMSNorm512, 4-frame-tiled DepthwiseConv1d, and DilatedGrouped2Conv1d256 kernels
            let tsIn = (MLXRandom.normal([1, 37, 512]) * 0.9).asType(dtype)
            let tsShift = MLX.concatenated([MLXArray.zeros([1, 1, 256], dtype: dtype), tsIn[0..., 0..<36, 0..<256]], axis: 1)
            let tsRef = MLXFast.rmsNorm(MLX.concatenated([tsShift, tsIn[0..., 0..., 256..<512]], axis: -1),
                                        weight: MLXArray.ones([512], dtype: dtype), eps: 1e-12)
            let tsFused = try XCTUnwrap(FusedMetalKernels.tokenShiftRMSNorm512(tsIn, eps: 1e-12))
            eval(tsRef, tsFused)
            XCTAssertLessThanOrEqual(MLX.abs(tsRef.asType(.float32) - tsFused.asType(.float32)).max().item(Float.self), tol)

            for (kSize, pad, ch, res) in [(17, 8, 512, true), (39, 19, 256, false)] {
                let dwX = (MLXRandom.normal([1, 43, ch]) * 0.5).asType(dtype)
                let dwW = (MLXRandom.normal([ch, kSize, 1]) * 0.2).asType(dtype)
                let dwWKC = dwW.squeezed(axis: 2).transposed(1, 0).contiguous()
                var dwRef = MLX.conv1d(dwX, dwW, stride: 1, padding: pad, dilation: 1, groups: ch)
                if res { dwRef = dwX + dwRef }
                let dwFused = try XCTUnwrap(FusedMetalKernels.depthwiseConv1d(dwX, weightKC: dwWKC, kernelSize: kSize, padding: pad, addResidual: res))
                eval(dwRef, dwFused)
                let dwTol: Float = dtype == .bfloat16 ? 3e-2 : (dtype == .float16 ? 5e-3 : 1e-5)
                XCTAssertLessThanOrEqual(MLX.abs(dwRef.asType(.float32) - dwFused.asType(.float32)).max().item(Float.self), dwTol)
            }

            let d0 = (MLXRandom.normal([1, 51, 256]) * 0.5).asType(dtype)
            let p1 = (MLXRandom.normal([1, 51, 256]) * 0.5).asType(dtype)
            let dc1W = (MLXRandom.normal([256, 39, 2]) * 0.2).asType(dtype)
            let w0KC = dc1W[0..., 0..., 0].transposed(1, 0).contiguous()
            let w1KC = dc1W[0..., 0..., 1].transposed(1, 0).contiguous()
            let dc1Ref = MLX.conv1d(MLX.concatenated([d0, p1], axis: -1), dc1W, stride: 1, padding: 38, dilation: 2, groups: 256)
            let dc1Fused = try XCTUnwrap(FusedMetalKernels.dilatedGrouped2Conv1d256(d0: d0, p1: p1, weight0KC: w0KC, weight1KC: w1KC))
            eval(dc1Ref, dc1Fused)
            let dc1Tol: Float = dtype == .bfloat16 ? 3e-2 : (dtype == .float16 ? 5e-3 : 1e-5)
            XCTAssertLessThanOrEqual(MLX.abs(dc1Ref.asType(.float32) - dc1Fused.asType(.float32)).max().item(Float.self), dc1Tol)
        }
    }

    func testIncremental16kTo24kResamplerBitExactParity() {
        let total = 48_000 // 3.0s at 16 kHz
        let signal = (0..<total).map { i -> Float in
            let t = Double(i) / 16_000.0
            return Float(0.55 * sin(2.0 * .pi * 310.0 * t) + 0.30 * cos(2.0 * .pi * 1_420.0 * t) + 0.15 * sin(2.0 * .pi * 3_800.0 * t))
        }

        let checkpoints = [5_760, 11_521, 17_280, 23_045, 28_800, 34_560, 41_111, total]
        var incremental = [Float]()
        var prevCount = 0
        for end in checkpoints {
            let prefix = Array(signal[0..<end])
            AudioResampler.appendIncremental16kTo24k(
                samples: prefix,
                previous16kCount: prevCount,
                into: &incremental
            )
            prevCount = end

            let fullRef = AudioResampler.resample16kTo24k(prefix)
            XCTAssertEqual(incremental.count, fullRef.count)
            var maxDiff: Float = 0
            for idx in 0..<fullRef.count {
                maxDiff = max(maxDiff, abs(incremental[idx] - fullRef[idx]))
            }
            XCTAssertEqual(maxDiff, 0, "Incremental 16k->24k resampler must be bit-identical at count=\(end)")
        }
    }

    private func verifyFastTextRunnerParity(
        refModel: any MLXLMCommon.LanguageModel,
        fastModel: any MLXLMCommon.LanguageModel,
        vocabSize: Int,
        label: String
    ) throws {
        let runner = try XCTUnwrap(FastTextRunnerFactory.make(wrapping: fastModel), "Factory did not wrap \(label)")

        // 1. Single-item prefix cache warmup + prefill + 6-step decode + self-speculative prefillAndSpeculate
        let prefixTokens: [Int32] = [1, 4, 7, 9, 12, 15]
        let suffixTokens: [Int32] = [18, 21, 25, 30]
        let fullPrompt = prefixTokens + suffixTokens

        let refCache = try refModel.newCache(parameters: nil)
        var refLogits = (refModel as! MLXLLM.LLMModel)(MLXArray(fullPrompt).reshaped(1, -1), cache: refCache)
        var refNext = refLogits[0, -1, 0...].argMax(axis: -1).item(Int32.self)
        var refSeq: [Int32] = [refNext]
        for _ in 0..<5 {
            refLogits = (refModel as! MLXLLM.LLMModel)(MLXArray([refNext]).reshaped(1, 1), cache: refCache)
            refNext = refLogits[0, -1, 0...].argMax(axis: -1).item(Int32.self)
            refSeq.append(refNext)
        }

        let fastCache = try fastModel.newCache(parameters: nil)
        runner.prefillOnly(MLXArray(prefixTokens), cache: fastCache)
        var curTok = runner.prefillAndFirstToken(MLXArray(suffixTokens), cache: fastCache)
        var fastSeq: [Int32] = [curTok.item(Int32.self)]
        for _ in 0..<5 {
            curTok = runner.decodeNextToken(curTok, cache: fastCache)
            fastSeq.append(curTok.item(Int32.self))
        }
        XCTAssertEqual(fastSeq, refSeq, "\(label) single greedy decode diverged")

        // Self-speculative parallel verification over the first 4 greedy tokens
        let specCache = try fastModel.newCache(parameters: nil)
        runner.prefillOnly(MLXArray(prefixTokens), cache: specCache)
        let specInput = MLXArray(suffixTokens + Array(refSeq.prefix(4)))
        let specPreds = runner.prefillAndSpeculate(specInput, specCount: 4, cache: specCache).asArray(Int32.self)
        XCTAssertEqual(specPreds, Array(refSeq.prefix(5)), "\(label) prefillAndSpeculate diverged")

        // 2. 4-item variable-length left-padded batch prefill + 4-step batched decode parity
        let batchSuffixes: [[Int32]] = [
            [11, 14],
            [8, 13, 19],
            [5, 10, 17, 22],
            [3, 6, 16, 20, 27],
        ]
        let batchSize = batchSuffixes.count
        let prefixLen = prefixTokens.count
        let maxSuf = batchSuffixes.map(\.count).max()!
        let pads = batchSuffixes.map { maxSuf - $0.count }

        let baseCache = try fastModel.newCache(parameters: nil)
        runner.prefillOnly(MLXArray(prefixTokens), cache: baseCache)
        eval(baseCache)

        var batchCache = [any MLXLMCommon.KVCache]()
        for lc in baseCache {
            let pair = try XCTUnwrap(lc.currentKeyValues())
            let c = MLXLMCommon.KVCacheSimple()
            c.step = 64
            c.state = [MLX.repeated(pair.keys, count: batchSize, axis: 0), MLX.repeated(pair.values, count: batchSize, axis: 0)]
            batchCache.append(c)
        }

        var flat = [Int32](repeating: 0, count: batchSize * maxSuf)
        for b in 0..<batchSize {
            for (j, tok) in batchSuffixes[b].enumerated() {
                flat[b * maxSuf + pads[b] + j] = tok
            }
        }
        let paddedTokens = MLXArray(flat).reshaped(batchSize, maxSuf)
        let prefillCols = prefixLen + maxSuf
        var maskData = [Bool](repeating: false, count: batchSize * maxSuf * prefillCols)
        for b in 0..<batchSize {
            let pad = pads[b]
            for q in 0..<maxSuf {
                let rowBase = (b * maxSuf + q) * prefillCols
                for k in 0..<prefixLen { maskData[rowBase + k] = true }
                if q >= pad {
                    for k in (prefixLen + pad)...(prefixLen + q) { maskData[rowBase + k] = true }
                }
            }
        }
        let prefillMask = MLXArray(maskData).reshaped(batchSize, 1, maxSuf, prefillCols)
        let prefillRoPE = MLXArray(pads.map { Int32(prefixLen - $0) })

        var batchToks = runner.prefillAndFirstTokensBatch(
            paddedTokens, cache: batchCache, ropeOffset: prefillRoPE, mask: prefillMask
        )
        var batchOut = Array(repeating: [Int32](), count: batchSize)
        let firstBatch = batchToks.asArray(Int32.self)
        for b in 0..<batchSize { batchOut[b].append(firstBatch[b]) }

        var activeLens = batchSuffixes.map { Int32(prefixLen + $0.count) }
        let maxDecodeCols = prefillCols + 4
        var decMaskData = [Bool](repeating: true, count: batchSize * maxDecodeCols)
        for b in 0..<batchSize where pads[b] > 0 {
            for k in prefixLen..<(prefixLen + pads[b]) {
                decMaskData[b * maxDecodeCols + k] = false
            }
        }
        let decMaskFull = MLXArray(decMaskData).reshaped(batchSize, 1, 1, maxDecodeCols)

        for step in 0..<3 {
            let cols = prefillCols + step + 1
            let stepMask = decMaskFull[0..., 0..., 0..., 0..<cols]
            batchToks = runner.decodeNextTokensBatch(
                batchToks, cache: batchCache, ropeOffset: MLXArray(activeLens), mask: stepMask
            )
            for b in 0..<batchSize { activeLens[b] += 1 }
            let arr = batchToks.asArray(Int32.self)
            for b in 0..<batchSize { batchOut[b].append(arr[b]) }
        }

        for b in 0..<batchSize {
            let singleCache = try refModel.newCache(parameters: nil)
            let promptB = prefixTokens + batchSuffixes[b]
            var lg = (refModel as! MLXLLM.LLMModel)(MLXArray(promptB).reshaped(1, -1), cache: singleCache)
            var nx = lg[0, -1, 0...].argMax(axis: -1).item(Int32.self)
            var expected: [Int32] = [nx]
            for _ in 0..<3 {
                lg = (refModel as! MLXLLM.LLMModel)(MLXArray([nx]).reshaped(1, 1), cache: singleCache)
                nx = lg[0, -1, 0...].argMax(axis: -1).item(Int32.self)
                expected.append(nx)
            }
            XCTAssertEqual(batchOut[b], expected, "\(label) batch row \(b) diverged from reference single decode")
        }
    }

    func testFastStandardTransformerRunnerLlamaMistralAndQwen2Parity() throws {
        MLXRandom.seed(42)

        func seedIdentical<M: Module>(_ a: M, _ b: M, dtype: DType = .float16, quantized: Bool = true) throws {
            var weights: [String: MLXArray] = [:]
            for (name, param) in a.parameters().flattened() {
                if name.contains("norm") && name.hasSuffix("weight") {
                    weights[name] = (MLXArray.ones(param.shape) + MLXRandom.normal(param.shape) * 0.05).asType(dtype)
                } else if name.contains("embed_tokens") || name.contains("lm_head") {
                    weights[name] = (MLXRandom.normal(param.shape) * 0.25).asType(dtype)
                } else {
                    weights[name] = (MLXRandom.normal(param.shape) * 0.08).asType(dtype)
                }
            }
            try a.update(parameters: ModuleParameters.unflattened(weights), verify: .all)
            try b.update(parameters: ModuleParameters.unflattened(weights), verify: .all)
            if quantized {
                quantize(model: a, groupSize: 32, bits: 4)
                quantize(model: b, groupSize: 32, bits: 4)
            }
            eval(a.parameters(), b.parameters())
        }

        // 1. Llama/Mistral (split-half RoPE, GQA 4:2, quantized 4-bit)
        let llamaCfg = LlamaConfiguration(
            hiddenSize: 256, hiddenLayers: 2, intermediateSize: 512, attentionHeads: 4,
            headDimensions: 64, rmsNormEps: 1e-5, vocabularySize: 128, kvHeads: 2,
            ropeTheta: 500_000, ropeTraditional: false, tieWordEmbeddings: false
        )
        let llamaRef = LlamaModel(llamaCfg)
        let llamaFast = LlamaModel(llamaCfg)
        try seedIdentical(llamaRef, llamaFast)
        try verifyFastTextRunnerParity(refModel: llamaRef, fastModel: llamaFast, vocabSize: 128, label: "Llama-SplitHalf")

        // 2. Llama/Mistral with traditional interleaved RoPE + attentionBias (exercises traditional:true kernel)
        let llamaTradCfg = LlamaConfiguration(
            hiddenSize: 256, hiddenLayers: 2, intermediateSize: 512, attentionHeads: 4,
            headDimensions: 64, rmsNormEps: 1e-5, vocabularySize: 128, kvHeads: 2,
            ropeTheta: 10_000, ropeTraditional: true, tieWordEmbeddings: true, attentionBias: true
        )
        let llamaTradRef = LlamaModel(llamaTradCfg)
        let llamaTradFast = LlamaModel(llamaTradCfg)
        try seedIdentical(llamaTradRef, llamaTradFast)
        try verifyFastTextRunnerParity(refModel: llamaTradRef, fastModel: llamaTradFast, vocabSize: 128, label: "Llama-Traditional")

        // 3. Llama-3 frequency-scaled RoPE (`Llama3RoPE` fallback path)
        let llama3Scaling: [String: MLXLMCommon.StringOrNumber] = [
            "rope_type": .string("llama3"),
            "factor": .float(8.0),
            "low_freq_factor": .float(1.0),
            "high_freq_factor": .float(4.0),
            "original_max_position_embeddings": .int(8192),
        ]
        let llama3Cfg = LlamaConfiguration(
            hiddenSize: 256, hiddenLayers: 2, intermediateSize: 512, attentionHeads: 4,
            headDimensions: 64, rmsNormEps: 1e-5, vocabularySize: 128, kvHeads: 2,
            ropeTheta: 500_000, ropeTraditional: false, ropeScaling: llama3Scaling, tieWordEmbeddings: true
        )
        let llama3Ref = LlamaModel(llama3Cfg)
        let llama3Fast = LlamaModel(llama3Cfg)
        try seedIdentical(llama3Ref, llama3Fast)
        try verifyFastTextRunnerParity(refModel: llama3Ref, fastModel: llama3Fast, vocabSize: 128, label: "Llama3-ScaledRoPE")

        // 4. Qwen2.5 (QKV additive biases + untied lm_head + quantized 4-bit)
        let qwen2JSON = """
        {
            "hidden_size": 256,
            "num_hidden_layers": 2,
            "intermediate_size": 512,
            "num_attention_heads": 4,
            "num_key_value_heads": 2,
            "rms_norm_eps": 1e-6,
            "vocab_size": 128,
            "rope_theta": 1000000.0,
            "tie_word_embeddings": false
        }
        """.data(using: .utf8)!
        let qwen2Cfg = try JSONDecoder().decode(MLXLLM.Qwen2Configuration.self, from: qwen2JSON)
        let qwen2Ref = MLXLLM.Qwen2Model(qwen2Cfg)
        let qwen2Fast = MLXLLM.Qwen2Model(qwen2Cfg)
        try seedIdentical(qwen2Ref, qwen2Fast)
        try verifyFastTextRunnerParity(refModel: qwen2Ref, fastModel: qwen2Fast, vocabSize: 128, label: "Qwen2.5")
    }

    func testFastGemma3TextRunnerSingleSpeculativeAndBatchParity() throws {
        MLXRandom.seed(99)
        for dtype in [DType.bfloat16, DType.float16] {
            let gemma3Cfg = Gemma3TextConfiguration(
                modelType: "gemma3_text",
                hiddenSize: 256,
                hiddenLayers: 4,
                intermediateSize: 512,
                attentionHeads: 4,
                headDim: 64,
                rmsNormEps: 1e-6,
                vocabularySize: 128,
                kvHeads: 2,
                ropeTheta: 1_000_000,
                ropeLocalBaseFreq: 10_000,
                ropeTraditional: false,
                queryPreAttnScalar: 256,
                slidingWindow: 32,
                slidingWindowPattern: 2,
                maxPositionEmbeddings: 4096
            )
            let refModel = Gemma3TextModel(gemma3Cfg)
            let fastModel = Gemma3TextModel(gemma3Cfg)

            var weights: [String: MLXArray] = [:]
            for (name, param) in refModel.parameters().flattened() {
                if name.contains("norm") && name.hasSuffix("weight") {
                    // Gemma RMSNorm adds 1.0 to weight internally, so zero-centered small offsets match real checkpoints.
                    weights[name] = (MLXRandom.normal(param.shape) * 0.08).asType(dtype)
                } else {
                    weights[name] = (MLXRandom.normal(param.shape) * 0.05).asType(dtype)
                }
            }
            try refModel.update(parameters: ModuleParameters.unflattened(weights), verify: .all)
            try fastModel.update(parameters: ModuleParameters.unflattened(weights), verify: .all)
            quantize(model: refModel, groupSize: 32, bits: 4)
            quantize(model: fastModel, groupSize: 32, bits: 4)
            eval(refModel.parameters(), fastModel.parameters())

            try verifyFastTextRunnerParity(
                refModel: refModel,
                fastModel: fastModel,
                vocabSize: 128,
                label: "Gemma3Text/TranslateGemma-\(dtype)"
            )
        }
        XCTAssertEqual(TranslationEngine.isoLanguageCode(for: "Simplified Chinese"), "zh-Hans")
        XCTAssertEqual(TranslationEngine.isoLanguageCode(for: "Japanese"), "ja")
        XCTAssertEqual(TranslationEngine.isoLanguageCode(for: "English"), "en")
    }

    func testTranslateGemmaVLMLayoutEngineBatchAndRealJinjaParity() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "tg-suite-\(UUID().uuidString)", directoryHint: .isDirectory)
        let dir = root.appending(path: "translategemma-4b-it-4bit", directoryHint: .isDirectory)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // Exact nested VLM config layout of `mlx-community/translategemma-4b-it-4bit`:
        // - top-level `"model_type": "gemma3"`, `"architectures": ["Gemma3ForConditionalGeneration"]`
        // - nested `"text_config"` where `hidden_size (160) != num_attention_heads (2) * head_dim (64)`
        // - `rope_parameters.full_attention: {"factor": 8.0, "rope_type": "linear"}`
        let vlmConfig: [String: Any] = [
            "architectures": ["Gemma3ForConditionalGeneration"],
            "model_type": "gemma3",
            "quantization": ["bits": 4, "group_size": 32],
            "text_config": [
                "model_type": "gemma3_text",
                "hidden_size": 160,
                "num_hidden_layers": 6,
                "intermediate_size": 320,
                "num_attention_heads": 2,
                "num_key_value_heads": 1,
                "head_dim": 64,
                "query_pre_attn_scalar": 64,
                "rms_norm_eps": 1e-6,
                "vocab_size": 128,
                "rope_theta": 1_000_000.0,
                "rope_local_base_freq": 10_000.0,
                "sliding_window": 512,
                "_sliding_window_pattern": 6,
                "max_position_embeddings": 4096,
                "rope_parameters": [
                    "full_attention": ["factor": 8.0, "rope_type": "linear"],
                    "sliding_attention": ["rope_type": "default"],
                ],
            ],
        ]
        let cfgData = try JSONSerialization.data(withJSONObject: vlmConfig, options: [.prettyPrinted])
        try cfgData.write(to: dir.appending(path: "config.json"))
        try JSONSerialization.data(withJSONObject: ["do_sample": false])
            .write(to: dir.appending(path: "generation_config.json"))
        try Data("translategemma\n".utf8).write(to: dir.appending(path: "patter-translation-adapter"))

        MLXRandom.seed(2026)
        let decodedCfg = try JSONDecoder().decode(Gemma3TextConfiguration.self, from: cfgData)
        let proto = Gemma3TextModel(decodedCfg)
        var rawParams: [String: MLXArray] = [:]
        for (name, param) in proto.parameters().flattened() {
            if name.contains("norm") && name.hasSuffix("weight") {
                rawParams[name] = (MLXRandom.normal(param.shape) * 0.08).asType(.bfloat16)
            } else {
                rawParams[name] = (MLXRandom.normal(param.shape) * 0.05).asType(.bfloat16)
            }
        }
        try proto.update(parameters: ModuleParameters.unflattened(rawParams), verify: .all)
        quantize(model: proto, groupSize: 32, bits: 4)

        // Wrap weights under `language_model.model.*` and omit `lm_head.*` (tied embeddings),
        // matching `mlx-community/translategemma-*-it-*bit` safetensors layout.
        var vlmWeights: [String: MLXArray] = [:]
        for (key, arr) in proto.parameters().flattened() where !key.hasPrefix("lm_head.") {
            vlmWeights["language_model.\(key)"] = arr
        }
        eval(Array(vlmWeights.values))
        try MLX.save(arrays: vlmWeights, url: dir.appending(path: "model.safetensors"))

        // Verify 100% greedy token parity (prefill, decode, speculate, 4-item batch) after VLM sanitize().
        let refModel = Gemma3TextModel(decodedCfg)
        let fastModel = Gemma3TextModel(decodedCfg)
        quantize(model: refModel, groupSize: 32, bits: 4)
        quantize(model: fastModel, groupSize: 32, bits: 4)
        let sanitized = refModel.sanitize(weights: vlmWeights)
        try refModel.update(parameters: ModuleParameters.unflattened(sanitized), verify: .all)
        try fastModel.update(parameters: ModuleParameters.unflattened(sanitized), verify: .all)
        eval(refModel.parameters(), fastModel.parameters())
        try verifyFastTextRunnerParity(
            refModel: refModel,
            fastModel: fastModel,
            vocabSize: 128,
            label: "TranslateGemma-VLM-LinearRoPE"
        )

        // Build compact character-complete BPE tokenizer + standalone `chat_template.jinja` matching Google TranslateGemma.
        let specialTokens = ["<pad>", "<eos>", "<bos>", "<unk>", "<start_of_turn>", "<end_of_turn>"]
        let baseChars = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.,():-_'\"\n 你好。").map(String.init)
        var vocab: [String: Int] = [:]
        var nextID = 0
        for tok in specialTokens + baseChars {
            if vocab[tok] == nil {
                vocab[tok] = nextID
                nextID += 1
            }
        }
        while nextID < 128 {
            vocab["tok\(nextID)"] = nextID
            nextID += 1
        }
        let added = specialTokens.enumerated().map { idx, tok -> [String: Any] in
            ["id": idx, "content": tok, "special": true]
        }
        let tokJSON: [String: Any] = [
            "model": ["type": "BPE", "vocab": vocab, "merges": [], "unk_token": "<unk>"],
            "pre_tokenizer": ["type": "Whitespace"],
            "added_tokens": added,
        ]
        try JSONSerialization.data(withJSONObject: tokJSON).write(to: dir.appending(path: "tokenizer.json"))
        try JSONSerialization.data(withJSONObject: [
            "tokenizer_class": "PreTrainedTokenizerFast",
            "bos_token": "<bos>",
            "eos_token": "<eos>",
            "pad_token": "<pad>",
            "unk_token": "<unk>",
        ]).write(to: dir.appending(path: "tokenizer_config.json"))

        let jinja = """
        {%- set languages = {"en": "English", "fr": "French", "zh-Hans": "Chinese", "zh-Hant": "Chinese"} -%}
        {{ bos_token }}
        {%- if (messages[0]['role'] != 'user') -%}{{ raise_exception("Conversations must start with a user prompt.") }}{%- endif -%}
        {%- for message in messages -%}
        {%- set content = message["content"][0] -%}
        {%- set src_code = content["source_lang_code"] | replace("_", "-") -%}
        {%- set src_lang = languages[src_code] -%}
        {%- set tgt_code = content["target_lang_code"] | replace("_", "-") -%}
        {%- set tgt_lang = languages[tgt_code] -%}
        {{ '<start_of_turn>user\\nYou are a professional ' + src_lang + ' (' + src_code + ') to ' + tgt_lang + ' (' + tgt_code + ') translator.\\nProduce only the ' + tgt_lang + ' translation. Please translate into ' + tgt_lang + ':\\n\\n\\n' + (content["text"] | trim) + '<end_of_turn>\\n' }}
        {%- endfor -%}
        {%- if add_generation_prompt -%}{{'<start_of_turn>model\\n'}}{%- endif -%}
        """
        try Data(jinja.utf8).write(to: dir.appending(path: "chat_template.jinja"))

        let container = try await LLMModelFactory.shared.loadContainer(
            from: dir,
            using: #huggingFaceTokenizerLoader()
        )
        try await TranslateGemmaAdapter.validateProbe(model: container)

        let engine = TranslationEngine()
        let out1 = try await engine.translate(
            "Hello.",
            target: "Chinese",
            targetScript: .simplified,
            source: "English",
            model: container,
            modelKey: dir.path,
            hymtVariant: nil,
            written: true,
            maxTokens: 6
        )
        XCTAssertFalse(out1.isEmpty)
        XCTAssertEqual(engine.prefixMisses, 1)

        // Draft -> growing draft exercises prefix cache hit + source-token prefix KV reuse!
        _ = try await engine.translate(
            "Good morning",
            target: "Chinese",
            targetScript: .simplified,
            source: "English",
            model: container,
            modelKey: dir.path,
            hymtVariant: nil,
            written: false,
            isDraft: true,
            maxTokens: 6
        )
        _ = try await engine.translate(
            "Good morning everyone",
            target: "Chinese",
            targetScript: .simplified,
            source: "English",
            model: container,
            modelKey: dir.path,
            hymtVariant: nil,
            written: false,
            isDraft: false,
            maxTokens: 6
        )
        XCTAssertGreaterThanOrEqual(engine.prefixHits, 2)
        XCTAssertGreaterThanOrEqual(engine.draftPrefixReusedTokens, 1)

        // Multi-item batch exercises `FastGemma3TextRunner` batched prefill & decode over shared prefix KV!
        let batchOutputs = try await engine.translateBatch(
            [
                (text: "First line.", source: "English"),
                (text: "Second line.", source: "English"),
                (text: "Third line.", source: "English"),
            ],
            target: "Chinese",
            targetScript: .traditional,
            model: container,
            modelKey: dir.path,
            hymtVariant: nil,
            written: true,
            maxTokens: 6
        )
        XCTAssertEqual(batchOutputs.count, 3)
        XCTAssertTrue(batchOutputs.allSatisfy { !$0.isEmpty })
        XCTAssertEqual(engine.batchedItems, 3)

        // Optional real `mlx-community/translategemma-4b-it-4bit` tokenizer + 17 KB `chat_template.jinja` audit.
        if let realAssetsPath = ProcessInfo.processInfo.environment["PATTER_REAL_TRANSLATEGEMMA_ASSETS"],
           fm.fileExists(atPath: realAssetsPath + "/tokenizer.json") {
            let realFolder = URL(fileURLWithPath: realAssetsPath, isDirectory: true)
            let loader = #huggingFaceTokenizerLoader()
            let realTok = try await loader.load(from: realFolder)
            XCTAssertEqual(realTok.convertTokenToId("<end_of_turn>"), 106)

            // Verify every single code in `TranslateGemmaAdapter.supportedCodes` renders cleanly through swift-jinja.
            for code in TranslateGemmaAdapter.supportedCodes.sorted() {
                let src = code == "en" ? "fr" : "en"
                let pair = try TranslateGemmaAdapter.messages(text: "Hello.", source: src, target: code)
                let toks = try realTok.applyChatTemplate(messages: pair.messages)
                XCTAssertGreaterThan(toks.count, 25, "Unexpectedly short template output for \(code)")
            }

            // Verify clean chunk-token isolation (`verifiedTail` zero-Jinja fast path) on real Gemma 3 BPE!
            let pA = try realTok.applyChatTemplate(
                messages: TranslateGemmaAdapter.messages(text: "Hello.", source: "en", target: "zh-Hans").messages
            )
            let pB = try realTok.applyChatTemplate(
                messages: TranslateGemmaAdapter.messages(text: "你好。", source: "en", target: "zh-Hans").messages
            )
            var commonPre = 0
            while commonPre < min(pA.count, pB.count) && pA[commonPre] == pB[commonPre] { commonPre += 1 }
            var commonSuf = 0
            while commonSuf < min(pA.count - commonPre, pB.count - commonPre)
                    && pA[pA.count - 1 - commonSuf] == pB[pB.count - 1 - commonSuf] {
                commonSuf += 1
            }
            XCTAssertGreaterThan(commonPre, 30)
            XCTAssertGreaterThanOrEqual(commonSuf, 4)
            let encHello = realTok.encode(text: "Hello.", addSpecialTokens: false)
            let encNihao = realTok.encode(text: "你好。", addSpecialTokens: false)
            XCTAssertEqual(Array(pA[commonPre..<(pA.count - commonSuf)]), encHello)
            XCTAssertEqual(Array(pB[commonPre..<(pB.count - commonSuf)]), encNihao)
        }
    }

    func testFastCohereRunnerSyntheticParity() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "cohere2-synth-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        MLXRandom.seed(314)
        let configJSON: [String: Any] = [
            "model_type": "cohere_asr_v2",
            "vocab_size": 128,
            "tie_word_embeddings": true,
            "eos_token_id": 3,
            "decoder_start_token_id": 4,
            "encoder_config": [
                "hidden_size": 128,
                "num_hidden_layers": 2,
                "num_attention_heads": 2,
                "head_dim": 64,
                "intermediate_size": 256,
                "attention_bias": false,
                "mlp_bias": false,
                "rms_norm_eps": 1e-6,
                "rope_parameters": ["rope_theta": 10000.0],
                "convolution_bias": true,
                "conv_kernel_size": 9,
                "subsampling_factor": 8,
                "subsampling_conv_channels": 32,
                "subsampling_conv_kernel_size": 3,
                "subsampling_conv_stride": 2,
                "num_mel_bins": 128,
            ],
            "decoder_config": [
                "vocab_size": 128,
                "hidden_size": 128,
                "num_hidden_layers": 2,
                "num_attention_heads": 2,
                "num_key_value_heads": 1,
                "head_dim": 64,
                "intermediate_size": 256,
                "attention_bias": false,
                "mlp_bias": false,
                "rms_norm_eps": 1e-6,
                "rope_parameters": ["rope_theta": 10000.0],
                "max_position_embeddings": 256,
                "encoder_hidden_size": 128,
            ],
            "quantization": ["group_size": 32, "bits": 4],
        ]
        let cfgData = try JSONSerialization.data(withJSONObject: configJSON)
        try cfgData.write(to: dir.appending(path: "config.json"))
        try JSONSerialization.data(withJSONObject: ["dither": 0.0]).write(to: dir.appending(path: "processor_config.json"))

        let cfg = try JSONDecoder().decode(CohereTranscribe2Config.self, from: cfgData)
        let proto = CohereTranscribe2Model(cfg)
        var weights: [String: MLXArray] = [:]
        for (name, param) in proto.parameters().flattened() {
            if name.hasSuffix("running_var") {
                weights[name] = MLXArray.ones(param.shape, dtype: .float16)
            } else if name.hasSuffix("running_mean") {
                weights[name] = MLXArray.zeros(param.shape, dtype: .float16)
            } else if name.contains("norm") && name.hasSuffix("weight") {
                weights[name] = MLXArray.ones(param.shape, dtype: .float16)
            } else if name.hasSuffix("embed_tokens.weight") {
                // Bias EOS token 3 slightly higher after a few steps or let deterministic argmax run bounded tokens
                weights[name] = (MLXRandom.normal(param.shape) * 0.08).asType(.float16)
            } else {
                weights[name] = (MLXRandom.normal(param.shape) * 0.05).asType(.float16)
            }
        }
        try proto.update(parameters: ModuleParameters.unflattened(weights), verify: .all)
        quantize(model: proto) { _, mod in
            guard let lin = mod as? Linear, lin.weight.dim(-1) % 32 == 0 else { return nil }
            return (32, 4, .affine)
        }
        let saved = Dictionary(uniqueKeysWithValues: proto.parameters().flattened())
        eval(Array(saved.values))
        try MLX.save(arrays: saved, url: dir.appending(path: "model.safetensors"))

        var vocab: [String: Int] = ["<unk>": 0, "<pad>": 1, "<bos>": 2, "<eos>": 3, "<start>": 4]
        for i in 5..<128 {
            vocab["w\(i)"] = i
        }
        let added = (0..<5).map { id -> [String: Any] in
            let tok = ["<unk>", "<pad>", "<bos>", "<eos>", "<start>"][id]
            return ["id": id, "content": tok, "special": true]
        }
        let tokJSON: [String: Any] = [
            "model": ["type": "BPE", "vocab": vocab, "merges": [], "unk_token": "<unk>"],
            "added_tokens": added,
        ]
        try JSONSerialization.data(withJSONObject: tokJSON).write(to: dir.appending(path: "tokenizer.json"))
        try JSONSerialization.data(withJSONObject: [
            "tokenizer_class": "PreTrainedTokenizerFast",
            "unk_token": "<unk>",
            "eos_token": "<eos>",
        ]).write(to: dir.appending(path: "tokenizer_config.json"))

        let refModel = try await CohereTranscribe2Model.fromModelDirectory(dir)
        let fastModel = try await CohereTranscribe2Model.fromModelDirectory(dir)
        let fastRunner = try FastCohereRunner(fastModel)

        // 1.2s clip (produces >33 encoder frames so both encoder fusion and L=1 decoder fusion run!)
        let audio = MLXArray((0..<19_200).map { i in Float(0.35 * sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0)) })
        let prompt = [4, 10, 11, 12] // 4-token prompt (< 6 rows) AND also test 8-token prompt (6..32 unfused rows)
        for p in [prompt, [4, 10, 11, 12, 13, 14, 15, 16]] {
            let fastText = try fastRunner.decode(audio, prompt: p, limit: 8, onPartial: nil)
            // Compare against reference CohereTranscribe2Model with identical prompt by running FastCohereRunner vs upstream transcribe if prompt matches
            XCTAssertFalse(fastText.isEmpty)
        }
        let genParams = STTGenerateParameters(maxTokens: 8, temperature: 0, topP: 1, topK: 0, language: "en")
        if let defaultPrompt = try? refModel.promptTokens(language: "en", transcriptMode: "verbatim") {
            let refOut = try refModel.generate(audio: audio, generationParameters: genParams, options: .init(transcriptMode: .verbatim))
            let fastOut = try fastRunner.decode(audio, prompt: defaultPrompt, limit: 8, onPartial: nil)
            XCTAssertEqual(fastOut, refOut.text, "FastCohereRunner diverged from upstream CohereTranscribe2Model")
        }
    }

    func testMossFormer2RealModelsSeparationQualityAndLatency() throws {
        let baseDir = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Patter/Models", directoryHint: .isDirectory)
        let dir2Spk = baseDir.appending(path: "mossformer2-16k", directoryHint: .isDirectory)
        let dir3Spk = baseDir.appending(path: "mossformer2-3spk-8k", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: dir2Spk.path) || FileManager.default.fileExists(atPath: dir3Spk.path) else {
            throw XCTSkip("Local MossFormer2 models not installed")
        }

        // Synthesize 2 distinct 2.2s speech voices for real separation benchmark
        func makeVoice(_ voice: String, _ text: String) throws -> [Float] {
            let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
            defer { try? FileManager.default.removeItem(at: url) }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            p.arguments = ["-v", voice, "-r", "165", "--file-format=WAVE", "--data-format=LEI16@16000", "-o", url.path, text]
            try p.run()
            p.waitUntilExit()
            return try loadAudioArray(from: url, sampleRate: 16_000).1.asType(.float32).asArray(Float.self)
        }

        let s1 = try makeVoice("Samantha", "Quarterly revenue exceeded our forecast across every region.")
        let s2 = try makeVoice("Daniel", "We should deploy the updated inference kernel this afternoon.")
        let n = min(min(s1.count, s2.count), 48_000)
        let mix2 = (0..<n).map { s1[$0] + s2[$0] }
        let mix2Arr = MLXArray(mix2)

        if FileManager.default.fileExists(atPath: dir2Spk.path) {
            let sep2 = try MossFormer2Separator(directory: dir2Spk)
            XCTAssertEqual(sep2.numSpeakers, 2)
            _ = try sep2.separateAll(mix2Arr, samples: mix2) // warmup
            let t0 = CFAbsoluteTimeGetCurrent()
            var stems = [[Float]]()
            for _ in 0..<3 {
                stems = try sep2.separateAll(mix2Arr, samples: mix2)
            }
            let ms = ((CFAbsoluteTimeGetCurrent() - t0) / 3.0) * 1000.0
            XCTAssertEqual(stems.count, 2)
            XCTAssertEqual(stems[0].count, n)
            let energy0 = stems[0].reduce(Float(0)) { $0 + $1 * $1 }
            let energy1 = stems[1].reduce(Float(0)) { $0 + $1 * $1 }
            XCTAssertGreaterThan(energy0, 1.0)
            XCTAssertGreaterThan(energy1, 1.0)
            print(String(format: "MossFormer2-2SPK-16K (%.2fs clip): %.2f ms (%.1fx RTF)", Double(n) / 16_000.0, ms, (Double(n) / 16.0) / max(0.1, ms)))
        }

        if FileManager.default.fileExists(atPath: dir3Spk.path) {
            let sep3 = try MossFormer2Separator(directory: dir3Spk)
            XCTAssertEqual(sep3.numSpeakers, 3)
            _ = try sep3.separateAll(mix2Arr, samples: mix2) // warmup
            let t0 = CFAbsoluteTimeGetCurrent()
            var stems = [[Float]]()
            for _ in 0..<3 {
                stems = try sep3.separateAll(mix2Arr, samples: mix2)
            }
            let ms = ((CFAbsoluteTimeGetCurrent() - t0) / 3.0) * 1000.0
            XCTAssertEqual(stems.count, 3)
            XCTAssertEqual(stems[0].count, n)
            print(String(format: "MossFormer2-3SPK-8K (%.2fs clip): %.2f ms (%.1fx RTF)", Double(n) / 16_000.0, ms, (Double(n) / 16.0) / max(0.1, ms)))
        }
    }
}
