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
}
