import Foundation
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers
import XCTest
@testable import PatterWorker

final class GreedyLookaheadTests: XCTestCase {
    func testOnlyKnownSingleTokenPunctuationTriggersAnEarlyRead() {
        let policy = GreedyLookahead(unknownTokenID: 99) { mark in
            switch mark {
            case ".": [0]
            case "。": [12]
            case "؟": [14]
            case "…": [15, 16]
            case "？": []
            default: [99]
            }
        }
        var reads = 0
        func read() -> Int {
            reads += 1
            return 42
        }

        for token: Int? in [nil, 1, 15, 16, 99] {
            XCTAssertNil(policy.readAfterBoundary(token, read: read))
        }
        XCTAssertEqual(reads, 0)
        for token in [0, 12, 14] {
            XCTAssertEqual(policy.readAfterBoundary(token, read: read), 42)
        }
        XCTAssertEqual(reads, 3)
    }

    func testStreamedTranslationContinuesAfterPunctuationAndReusesThePrompt() async throws {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Patter/Models/hy-mt3-18b-4bit", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: folder.appending(path: "config.json").path) else {
            throw XCTSkip("Local Hy-MT3 1.8B model not installed")
        }
        let model = try await LLMModelFactory.shared.loadContainer(
            from: folder, using: #huggingFaceTokenizerLoader()
        )
        let engine = TranslationEngine()
        let variant = HYMTAdapter.variant(in: folder)
        try await engine.prewarm(target: "Chinese", model: model, modelKey: folder.path, hymtVariant: variant)
        let text = "Is this the library? Please bring 42 notebooks."
        let partial = expectation(description: "The worker emits a complete piece of translated text")
        partial.assertForOverFulfill = false
        let streamed = try await engine.translate(
            text, target: "Chinese", source: "English", model: model, modelKey: folder.path,
            hymtVariant: variant, written: true,
            onPartial: { piece in
                XCTAssertFalse(piece.isEmpty)
                XCTAssertFalse(piece.contains("\u{FFFD}"))
                partial.fulfill()
            }
        )
        await fulfillment(of: [partial], timeout: 1)
        XCTAssertTrue(streamed.contains("42") || streamed.contains("四十二"), streamed)
        engine.clearResultCache()
        let hits = engine.prefixHits
        let nonStreaming = try await engine.translate(
            text, target: "Chinese", source: "English", model: model, modelKey: folder.path,
            hymtVariant: variant, written: true
        )
        XCTAssertEqual(streamed, nonStreaming)
        XCTAssertEqual(engine.prefixHits, hits + 1)
        XCTAssertEqual(engine.decodeCalls, 2)
    }
}
