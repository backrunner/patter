import Foundation
import MLX
import MLXAudioSTT
import Tokenizers
import XCTest
@testable import PatterWorker

final class IncrementalAudioCacheTests: XCTestCase {
    private typealias Cache = FastQwen3ASRRunner.IncrementalAudioCache

    private func prepare(_ cache: Cache, _ audio: [Float], gain: Float = 1) {
        cache.prepare(audio, signature: Cache.signature(audio[...]), gain: gain)
    }

    func testLastCenteredFrameNeedsRealRightContext() {
        let cache = Cache()
        for (samples, frames) in [
            (0, 0), (199, 0), (200, 1), (8_000, 49), (16_000, 99), (16_039, 99),
            (16_040, 100), (32_000, 199), (32_040, 200), (128_039, 799), (128_040, 800),
        ] {
            prepare(cache, Array(repeating: 0, count: samples))
            XCTAssertEqual(cache.stableFrameCount, frames, "Real samples: \(samples)")
        }
    }

    func testCorrectingTheMiddleOrTruncatingInvalidatesAudioAndTokens() {
        let original = [Float](repeating: 0, count: 160_400)
        var corrected = original
        corrected[12_000] = 0.25
        let feature = MLXArray([Float(1)])
        for next in [corrected, corrected + [0], Array(original.dropLast())] {
            let cache = Cache()
            prepare(cache, original)
            XCTAssertFalse(cache.prepareForPeak(2))
            cache.completedWindows = [feature]
            cache.activeWindowIndex = 1
            cache.activeWindowConvChunks = [feature]
            cache.lastDecodedTokens = [1, 2, 3, 4, 5]

            prepare(cache, next)
            XCTAssertTrue(cache.completedWindows.isEmpty)
            XCTAssertEqual(cache.activeWindowIndex, 0)
            XCTAssertTrue(cache.activeWindowConvChunks.isEmpty)
            XCTAssertTrue(cache.lastDecodedTokens.isEmpty)
            XCTAssertFalse(cache.prepareForPeak(2))
        }
    }

    func testAppendPreservesFeaturesOnlyWhenNormalizationIsUnchanged() {
        let cache = Cache()
        var audio = [Float](repeating: 0, count: 20_200)
        prepare(cache, audio)
        XCTAssertFalse(cache.prepareForPeak(2))
        let feature = MLXArray([Float(1)])
        cache.activeWindowConvChunks = [feature]
        cache.lastDecodedTokens = [42]

        audio.append(0.25)
        prepare(cache, audio)
        XCTAssertTrue(cache.prepareForPeak(2))
        XCTAssertTrue(cache.activeWindowConvChunks.first === feature)
        XCTAssertEqual(cache.lastDecodedTokens, [42])

        XCTAssertFalse(cache.prepareForPeak(Float(2).nextUp))
        XCTAssertTrue(cache.activeWindowConvChunks.isEmpty)
        cache.activeWindowConvChunks = [feature]
        prepare(cache, audio, gain: Float(1).nextUp)
        XCTAssertTrue(cache.activeWindowConvChunks.isEmpty)
        XCTAssertEqual(cache.lastDecodedTokens, [42], "Tokens can still be verified against the new audio")
    }

    func testOnlyCompleteAudioFeaturesSurviveAGrowingDraft() async throws {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Patter/Models/qwen3-asr-17b", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: folder.appending(path: "config.json").path) else {
            throw XCTSkip("Local Qwen3-ASR 1.7B model not installed")
        }
        guard case .qwen3(let model) = try await ASRModel.load(from: folder) else {
            return XCTFail("Expected Qwen3-ASR")
        }
        let tokenizer = try XCTUnwrap(model.tokenizer)
        let prefix = "<|im_start|>system\n<|im_end|>\n<|im_start|>user\n<|audio_start|>"
        let suffix = "<|audio_end|><|im_end|>\n<|im_start|>assistant\n"
        let runner = try XCTUnwrap(FastQwen3ASRRunner(
            wrapping: model,
            prefixTokens: tokenizer.encode(text: prefix).map(Int32.init),
            suffixTokens: tokenizer.encode(text: suffix).map(Int32.init)
        ))
        let cache = Cache()
        // Keep the spectral peak fixed across both cache boundaries until the final transient.
        var samples = [Float](repeating: 0, count: 128_960)
        samples[400] = 0.9
        samples[13_000] = 0.2
        samples[16_020] = 0.1
        samples[128_020] = 0.1
        samples[128_640] = 1.0
        func prefill(_ count: Int) {
            var audio = Array(samples.prefix(count))
            prepare(cache, audio)
            if count < 16_000 { audio += Array(repeating: 0, count: 16_000 - count) }
            let first = runner.prefillAudioAndFirstToken(
                MLXArray(audio), cache: model.makeCache(), incrementalCache: cache
            )
            eval(first)
        }

        prefill(10_880)
        XCTAssertTrue(cache.activeWindowConvChunks.isEmpty, "The last 320 ms are zero padding")
        prefill(16_000)
        XCTAssertTrue(cache.activeWindowConvChunks.isEmpty, "The STFT still uses reflected samples")
        prefill(16_040)
        let first = try XCTUnwrap(cache.activeWindowConvChunks.first)
        prefill(32_000)
        XCTAssertEqual(cache.activeWindowConvChunks.count, 1)
        XCTAssertTrue(cache.activeWindowConvChunks.first === first)
        prefill(128_000)
        XCTAssertTrue(cache.completedWindows.isEmpty)
        XCTAssertEqual(cache.activeWindowConvChunks.count, 7)
        prefill(128_040)
        XCTAssertEqual(cache.completedWindows.count, 1)
        XCTAssertTrue(cache.activeWindowConvChunks.isEmpty)
        let firstWindow = try XCTUnwrap(cache.completedWindows.first)
        prefill(128_320)
        XCTAssertTrue(cache.completedWindows.first === firstWindow)

        // A louder transient changes the global Mel normalization, including the cached prefix.
        prefill(128_960)
        let refreshedWindow = try XCTUnwrap(cache.completedWindows.first)
        XCTAssertFalse(refreshedWindow === firstWindow)
    }
}
