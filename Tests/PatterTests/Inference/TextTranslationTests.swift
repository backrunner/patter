import Combine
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

    func testLongParagraphSplitsStrictlyOnSentenceBoundariesAndNormalizesCJKSeams() async throws {
        let sentences = [
            "Dr. Smith released v2.5 of the local translation engine in Jan. 2026, achieving 3.14x faster prefill on Apple Silicon.",
            "\"Never cut an English sentence in the middle!\" she emphasized during the Friday design review in the U.S. office.",
            "Splitting a paragraph at an arbitrary space near character 384 orphans subjects from verbs and degrades translation accuracy.",
            "By anchoring chunks strictly to complete sentence boundaries, every translated group retains full grammatical structure and pronoun context.",
            "Even when five or six long sentences appear in a single newline-free paragraph, each chunk stays within the 384-character budget.",
        ]
        let longParagraph = "  " + sentences.joined(separator: " ") + "\n"
        let split = TextTranslationService.splitTextSegments(longParagraph, maxChunkCharacters: 384)
        XCTAssertGreaterThan(split.segments.count, 1)
        for seg in split.segments {
            XCTAssertLessThanOrEqual(seg.source.count, 384)
            let last = try XCTUnwrap(seg.source.last)
            XCTAssertTrue(".!\"".contains(last), "Segment cut mid-sentence: \(seg.source)")
        }
        let reconstructed = split.segments.map { $0.leadingWhitespace + $0.source }.joined() + split.tail
        XCTAssertEqual(reconstructed, longParagraph)

        // English -> Chinese intra-paragraph join removes stray inter-sentence ASCII space after fullwidth Chinese punctuation,
        // even when the next sentence starts with an ASCII technical term or opening Chinese quotation mark.
        let zhOut = try await TextTranslationService.translateBlocks([sentences.joined(separator: " ")], target: "zh-Hans") { input in
            if let single = input.text {
                return .init(id: "s", translation: "译文块（\(single.count)）。")
            }
            let batch = try XCTUnwrap(input.texts)
            return .init(id: "b", translations: batch.enumerated().map { idx, item in
                idx == 0 ? "“首句引言！”" : "Apple Silicon 块（\(item.count)）。"
            })
        }
        XCTAssertFalse(zhOut[0].contains("。 "), "Chinese paragraph seam must not contain ASCII space: \(zhOut[0])")
        XCTAssertFalse(zhOut[0].contains("！” "), "Chinese quoted seam must not contain ASCII space: \(zhOut[0])")

        // English -> French/English intra-paragraph join with smart curly quotes preserves inter-sentence space.
        let enSmartQuoteOut = try await TextTranslationService.translateBlocks([sentences.joined(separator: " ")], target: "French") { input in
            if input.text != nil { return .init(id: "s", translation: "Il a dit “attendez.”") }
            let batch = try XCTUnwrap(input.texts)
            return .init(id: "b", translations: batch.enumerated().map { idx, _ in
                idx == 0 ? "Il a dit “attendez.”" : "Ensuite il a continué."
            })
        }
        XCTAssertTrue(enSmartQuoteOut[0].contains("“attendez.” Ensuite"), enSmartQuoteOut[0])

        // Chinese -> English intra-paragraph join inserts a clean ASCII space between adjacent English sentences.
        let zhSentences = (1...10).map { "第\($0)句是一段用于验证超长无换行中文段落在翻译成英文时不会缺少句间空格的完整测试文本。" }.joined()
        XCTAssertGreaterThan(zhSentences.count, 384)
        let enOut = try await TextTranslationService.translateBlocks([zhSentences], target: "English") { input in
            if let single = input.text {
                return .init(id: "s", translation: "Chunk of \(single.count) chars.")
            }
            let batch = try XCTUnwrap(input.texts)
            return .init(id: "b", translations: batch.map { "Chunk of \($0.count) chars." })
        }
        XCTAssertFalse(enOut[0].contains(".Chunk"), "English paragraph seam must include space after period: \(enOut[0])")
        XCTAssertTrue(enOut[0].contains(". Chunk"), enOut[0])
    }

    func testIncrementalMiddleParagraphEditOnlyTranslatesChangedParagraphAndStreamsInPlace() async throws {
        let cache = TextSegmentCache()
        let engine = TextSegmentCache.Engine.remote(
            id: UUID(),
            baseURL: URL(string: "https://fixture.invalid/v1")!,
            model: "local-mt",
            pin: nil,
            credentialFingerprint: Data([1])
        )
        var paragraphs = (0..<24).map { "Paragraph \($0) explains how local translation preserves full context and formatting." }
        let initialDoc = paragraphs.joined(separator: "\n\n")

        var initialCalls = [[String]]()
        let firstPass = try await TextTranslationService.translateBlocks(
            [initialDoc],
            target: "zh-Hans",
            onPartial: nil,
            cache: cache,
            engine: engine
        ) { input, _ in
            let items = try (input.texts ?? [XCTUnwrap(input.text)])
            initialCalls.append(items)
            return input.texts == nil
                ? .init(id: "s", translation: "【译】\(items[0])")
                : .init(id: "b", translations: items.map { "【译】\($0)" })
        }
        XCTAssertEqual(initialCalls.flatMap { $0 }.count, 24)
        XCTAssertEqual(firstPass[0], paragraphs.map { "【译】\($0)" }.joined(separator: "\n\n"))

        // Now modify ONLY Paragraph 12 right in the middle of the 24-paragraph document.
        paragraphs[12] = "Paragraph 12 was edited in the middle to verify zero redundant re-translation."
        let editedDoc = paragraphs.joined(separator: "\n\n")

        var incrementalCalls = [[String]]()
        var streamedPartials = [String]()
        let secondPass = try await TextTranslationService.translateBlocks(
            [editedDoc],
            target: "zh-Hans",
            onPartial: { streamedPartials.append($0) },
            cache: cache,
            engine: engine
        ) { input, partialHandler in
            let single = try XCTUnwrap(input.text, "Only the 1 edited paragraph should be requested")
            incrementalCalls.append([single])
            partialHandler?(.init(id: "p1", stage: "partial", translation: "【译·流式半句】"))
            partialHandler?(.init(id: "p2", stage: "partial", translation: "【译】\(single)"))
            return .init(id: "done", translation: "【译】\(single)")
        }

        // Only Paragraph 12 was sent to inference (1 segment out of 24 = 95.8% work skipped).
        XCTAssertEqual(incrementalCalls, [[paragraphs[12]]])
        // Every streamed partial keeps Paragraphs 0..11 AND Paragraphs 13..23 intact around Paragraph 12.
        XCTAssertEqual(streamedPartials.count, 2)
        XCTAssertTrue(streamedPartials[0].hasPrefix("【译】\(paragraphs[0])\n\n"))
        XCTAssertTrue(streamedPartials[0].contains("\n\n【译·流式半句】\n\n"))
        XCTAssertTrue(streamedPartials[0].hasSuffix("\n\n【译】\(paragraphs[23])"))

        // Exact equivalence with a full fresh uncached translation (zero accuracy loss).
        let freshUncached = try await TextTranslationService.translateBlocks([editedDoc], target: "zh-Hans") { input in
            if let single = input.text { return .init(id: "s", translation: "【译】\(single)") }
            return .init(id: "b", translations: (input.texts ?? []).map { "【译】\($0)" })
        }
        XCTAssertEqual(secondPass, freshUncached)

        // Deleting a middle paragraph or undoing hits 100% cache with 0 inference calls.
        paragraphs.remove(at: 12)
        let shortenedDoc = paragraphs.joined(separator: "\n\n")
        let thirdPass = try await TextTranslationService.translateBlocks(
            [shortenedDoc],
            target: "zh-Hans",
            onPartial: nil,
            cache: cache,
            engine: engine
        ) { _, _ in
            XCTFail("Deleting a paragraph must not trigger any model call when remaining paragraphs are cached")
            return .init(id: "unexpected")
        }
        XCTAssertEqual(thirdPass[0], paragraphs.map { "【译】\($0)" }.joined(separator: "\n\n"))
    }

    func testMiddleSentenceEditInsideOversizedParagraphReanchorsWithoutBoundaryCascade() async throws {
        let cache = TextSegmentCache()
        let engine = TextSegmentCache.Engine.remote(
            id: UUID(),
            baseURL: URL(string: "https://fixture.invalid/v1")!,
            model: "local-mt",
            pin: nil,
            credentialFingerprint: Data([2])
        )
        let sentences = (0..<16).map { idx in
            "Sentence number \(idx) provides detailed architectural context so this single paragraph exceeds fifteen hundred characters easily."
        }
        let initialParagraph = sentences.joined(separator: " ")
        XCTAssertGreaterThan(initialParagraph.count, 1_800)

        var firstPassChunks = [String]()
        _ = try await TextTranslationService.translateBlocks(
            [initialParagraph],
            target: "Chinese",
            onPartial: nil,
            cache: cache,
            engine: engine
        ) { input, _ in
            let items = try (input.texts ?? [XCTUnwrap(input.text)])
            firstPassChunks.append(contentsOf: items)
            return input.texts == nil
                ? .init(id: "s", translation: "<\(items[0])>")
                : .init(id: "b", translations: items.map { "<\($0)>" })
        }
        XCTAssertGreaterThanOrEqual(firstPassChunks.count, 5)

        // Case A: Significantly lengthen Sentence 6 in the middle (+130 chars) so its old group overflows 384 chars.
        var expanded = sentences
        expanded[6] = "Sentence number 6 was expanded substantially with extra clauses about neural machine translation accuracy, coreference preservation, and deterministic greedy decoding so it overflows the previous chunk boundary."
        var expandedCalls = [String]()
        let expandedOut = try await TextTranslationService.translateBlocks(
            [expanded.joined(separator: " ")],
            target: "Chinese",
            onPartial: nil,
            cache: cache,
            engine: engine
        ) { input, _ in
            let items = try (input.texts ?? [XCTUnwrap(input.text)])
            expandedCalls.append(contentsOf: items)
            return input.texts == nil
                ? .init(id: "s", translation: "<\(items[0])>")
                : .init(id: "b", translations: items.map { "<\($0)>" })
        }
        // Downstream chunks (covering sentences 9..15) must NOT be re-translated!
        XCTAssertLessThanOrEqual(expandedCalls.count, 2, "Expected only affected middle chunk(s), got: \(expandedCalls)")
        XCTAssertFalse(expandedCalls.contains { $0.contains("Sentence number 14") })
        XCTAssertFalse(expandedCalls.contains { $0.contains("Sentence number 0") })
        XCTAssertTrue(expandedOut[0].contains(expanded[6]))
        XCTAssertTrue(expandedOut[0].contains(sentences[15]))

        // Case B: Shrink Sentence 6 to a short sentence ("Sentence 6 is short now.") — DP must still re-anchor onto downstream cache!
        var shrunk = sentences
        shrunk[6] = "Sentence 6 is short now."
        var shrunkCalls = [String]()
        _ = try await TextTranslationService.translateBlocks(
            [shrunk.joined(separator: " ")],
            target: "Chinese",
            onPartial: nil,
            cache: cache,
            engine: engine
        ) { input, _ in
            let items = try (input.texts ?? [XCTUnwrap(input.text)])
            shrunkCalls.append(contentsOf: items)
            return input.texts == nil
                ? .init(id: "s", translation: "<\(items[0])>")
                : .init(id: "b", translations: items.map { "<\($0)>" })
        }
        XCTAssertLessThanOrEqual(shrunkCalls.count, 2, "Shrinking middle sentence must not cascade downstream: \(shrunkCalls)")
        XCTAssertFalse(shrunkCalls.contains { $0.contains("Sentence number 14") })
    }

    func testSegmentCacheIsolatesModelReplacementTargetScriptAndExplicitSourceLanguage() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let oldDir = dir.appendingPathExtension("old")
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: oldDir)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let v1 = TextSegmentCache.Engine.local(try XCTUnwrap(TextSegmentCache.LocalVersion(directory: dir)))

        let cache = TextSegmentCache(maxEntries: 3, maxBytes: 256)
        cache.store("简体译文", for: "The library is open.", target: "zh-Hans", sourceLanguage: nil, engine: v1)
        XCTAssertEqual(cache.lookup("The library is open.", target: "zh-Hans", sourceLanguage: nil, engine: v1), "简体译文")
        XCTAssertNil(cache.lookup("The library is open.", target: "zh-Hant", sourceLanguage: nil, engine: v1))
        XCTAssertNil(cache.lookup("The library is open.", target: "zh-Hans", sourceLanguage: "English", engine: v1))

        // Replacing the model directory (new inode) invalidates cached entries automatically.
        try FileManager.default.moveItem(at: dir, to: oldDir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let v2 = TextSegmentCache.Engine.local(try XCTUnwrap(TextSegmentCache.LocalVersion(directory: dir)))
        XCTAssertNotEqual(v1, v2)
        XCTAssertNil(cache.lookup("The library is open.", target: "zh-Hans", sourceLanguage: nil, engine: v2))
    }

    @MainActor
    func testQuickTranslatorUpdatesEditedMiddleParagraphInPlaceWithoutTruncatingDocumentTail() async throws {
        let cache = TextSegmentCache()
        let engine = TextSegmentCache.Engine.remote(
            id: UUID(),
            baseURL: URL(string: "https://fixture.invalid/v1")!,
            model: "local-mt",
            pin: nil,
            credentialFingerprint: Data([9])
        )
        var backendTranslatedSegments = [String]()
        var observedOutputs = [String]()

        let model = QuickTranslator(
            translate: { text, target, language, _, onPartial in
                try await TextTranslationService.translateBlocks(
                    [text],
                    target: target,
                    language: language,
                    onPartial: onPartial,
                    cache: cache,
                    engine: engine
                ) { input, partialBridge in
                    let items = input.texts ?? [input.text ?? ""]
                    backendTranslatedSegments.append(contentsOf: items)
                    if items.count == 1 {
                        partialBridge?(.init(id: "p", stage: "partial", translation: "[正在更新:\(items[0].prefix(12))]"))
                        return .init(id: "s", translation: "[译:\(items[0])]")
                    }
                    return .init(id: "b", translations: items.map { "[译:\($0)]" })
                }[0]
            }
        )
        defer { model.clear() }
        let cancellable = model.$output.sink { value in
            if !value.isEmpty { observedOutputs.append(value) }
        }
        defer { cancellable.cancel() }

        func waitUntil(_ condition: @MainActor () -> Bool) async throws {
            for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(condition())
        }

        var lines = (0..<16).map { "Section \($0) describes the translation architecture in detail." }
        model.target = "zh-Hans"
        model.show(lines.joined(separator: "\n"), origin: .typed)
        try await waitUntil { !model.busy && !model.pending && model.output.contains("[译:Section 15") }
        XCTAssertEqual(backendTranslatedSegments.count, 16)

        backendTranslatedSegments.removeAll()
        observedOutputs.removeAll()

        // Edit Section 8 in the middle of the 16-section text.
        lines[8] = "Section 8 was modified in the middle by the author."
        model.input = lines.joined(separator: "\n")
        model.refresh()
        try await waitUntil { !model.busy && !model.pending && model.output.contains("[译:Section 8 was modified") }

        // Only the 1 modified middle section was sent to the backend.
        XCTAssertEqual(backendTranslatedSegments, [lines[8]])
        // Every visible intermediate update preserved Section 0 at the top AND Section 15 at the bottom.
        XCTAssertFalse(observedOutputs.isEmpty)
        for snapshot in observedOutputs {
            XCTAssertTrue(snapshot.hasPrefix("[译:Section 0 "), "Top disappeared during middle edit: \(snapshot)")
            XCTAssertTrue(snapshot.hasSuffix("[译:Section 15 describes the translation architecture in detail.]"),
                          "Bottom tail was truncated during middle edit: \(snapshot)")
        }
    }
}
