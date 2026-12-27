import XCTest
@testable import Patter

final class TextTranslationTests: XCTestCase {
    func testRemoteTranslationRejectsExplicitTruncationEvenWithText() throws {
        var choice: [String: Any] = ["message": ["content": "译文"]]
        XCTAssertEqual(try RemoteEndpoint.translationContent(["choices": [choice]]), "译文")
        choice["finish_reason"] = "stop"
        XCTAssertEqual(try RemoteEndpoint.translationContent(["choices": [choice]]), "译文")
        for reason in ["length", "content_filter"] {
            choice["finish_reason"] = reason
            XCTAssertThrowsError(try RemoteEndpoint.translationContent(["choices": [choice]]))
        }
    }

    func testLocalBlocksPreserveWhitespaceAndYieldBetweenChunks() async throws {
        let long = String(repeating: "a", count: 384 * 6 + 1)
        let blocks = [" \tfirst \r\n\n second  ", "\t ", "", long, "图书馆准备开门，读者可以借书。"]
        var calls = [[String]]()
        let results = try await TextTranslationService.translateBlocks(blocks, target: "zh-Hant") { input in
            XCTAssertEqual(input.targetLanguage, "zh-Hant")
            if let text = input.text {
                calls.append([text])
                return .init(id: "single", text: text, translation: text.uppercased())
            }
            let texts = try XCTUnwrap(input.texts)
            calls.append(texts)
            return .init(id: "batch", translations: texts.map { $0.uppercased() })
        }
        XCTAssertEqual(calls.map(\.count), [8, 1])
        XCTAssertEqual(Array(calls[0].prefix(2)), ["first", "second"])
        XCTAssertEqual(results, [" \tFIRST \r\n\n SECOND  ", "\t ", "", long.uppercased(), "圖書館準備開門，讀者可以借書。"])
    }

    func testIncompleteOrEmptyBatchIsRejected() async throws {
        for batch in [["one"], ["one", " "], ["one", "two", "three"]] {
            do {
                _ = try await TextTranslationService.translateBlocks(["一", "二"], target: "English") { _ in
                    .init(id: "incomplete", translations: batch)
                }
                XCTFail("Incomplete output accepted")
            } catch is PatterError {}
        }
    }

    func testCancellationAfterOneBatchDoesNotStartTheNext() async throws {
        let task = Task {
            try await TextTranslationService.translateBlocks(Array(repeating: "one", count: 9), target: "Chinese") { input in
                XCTAssertEqual(input.texts?.count, 8)
                withUnsafeCurrentTask { $0?.cancel() }
                return .init(id: "cancelled", translations: input.texts)
            }
        }
        do { _ = try await task.value; XCTFail("Returned cancelled work") }
        catch is CancellationError {}
    }

    func testInteractiveStreamingEmitsTokenOnePartialsAndProgressiveParagraphs() async throws {
        var streamed = [String]()
        var callSizes = [Int]()
        let results = try await TextTranslationService.translateBlocks(
            ["  First paragraph.\nSecond paragraph.\nThird paragraph.  "],
            target: "Chinese",
            onPartial: { streamed.append($0) }
        ) { input, partialHandler in
            if let single = input.text {
                callSizes.append(1)
                partialHandler?(.init(id: "p0", stage: "original", text: single))
                partialHandler?(.init(id: "p1", stage: "partial", translation: "第一"))
                partialHandler?(.init(id: "p2", stage: "partial", translation: "第一段。"))
                return .init(id: "done-0", translation: "第一段。")
            }
            let batch = try XCTUnwrap(input.texts)
            callSizes.append(batch.count)
            return .init(id: "done-batch", translations: ["第二段。", "第三段。"])
        }
        // Segment 0 runs immediately as a 1-item streaming call, followed by a 2-item batch for remaining paragraphs.
        XCTAssertEqual(callSizes, [1, 2])
        XCTAssertEqual(streamed, ["  第一", "  第一段。", "  第一段。"])
        XCTAssertEqual(results, ["  第一段。\n第二段。\n第三段。  "])
    }
}
