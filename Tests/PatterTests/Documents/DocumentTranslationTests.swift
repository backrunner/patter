import XCTest
@testable import Patter

@MainActor
final class DocumentTranslationTests: XCTestCase {
    private var reads = [Int](), requests = [[String]]()
    private var failing: Int?

    private func block(_ id: Int, _ text: String) -> ScreenText { ScreenText(id: id, text: text, bounds: .zero) }

    /// Every page has a header, a sentence of its own and a number.
    private func work(_ count: Int, onRead: @escaping (Int) async throws -> Void = { _ in }) -> DocumentTranslation.Work {
        .init(count: count, read: { page in
            self.reads.append(page)
            try await onRead(page)
            if self.failing == page { self.failing = nil; throw PatterError("page \(page) failed") }
            return [self.block(0, "Header"), self.block(1, "Sentence \(page)"), self.block(2, "12.50")]
        }, translate: { texts, language in
            self.requests.append(texts)
            return texts.map { language + ":" + $0 }
        })
    }
    private func settle(_ document: DocumentTranslation) async throws {
        for _ in 0..<2_000 where document.busy { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertFalse(document.busy)
    }

    func testPagesComeInOrderAndRepeatedTextIsTranslatedOnce() async throws {
        let document = DocumentTranslation()
        document.start("a.pdf", work(3), target: "fr")
        try await settle(document)
        XCTAssertTrue(document.isFinished)
        XCTAssertEqual(reads, [0, 1, 2])
        XCTAssertEqual(requests, [["Header", "Sentence 0"], ["Sentence 1"], ["Sentence 2"]])
        XCTAssertEqual(document.text(page: 1), "fr:Header\nfr:Sentence 1\n12.50")
        XCTAssertEqual(document.text().components(separatedBy: "\n\n").count, 3)
    }

    func testThePageOnScreenComesNextAndEarlierOnesFollow() async throws {
        let document = DocumentTranslation()
        document.start("a.pdf", work(5) { page in if page == 0 { await MainActor.run { document.viewed = 3 } } }, target: "fr")
        try await settle(document)
        XCTAssertEqual(reads, [0, 3, 4, 1, 2])
        XCTAssertTrue(document.isFinished)
    }

    func testStoppingKeepsPagesAndContinuingReadsOnlyTheRest() async throws {
        let document = DocumentTranslation()
        document.start("a.pdf", work(3) { page in if page == 1, self.reads.count == 2 { try await Task.sleep(for: .seconds(30)) } }, target: "fr")
        for _ in 0..<2_000 where reads.count < 2 { try await Task.sleep(for: .milliseconds(1)) }
        document.pause()
        XCTAssertFalse(document.busy)
        XCTAssertEqual(document.pages.map(\.isFinished), [true, false, false])
        document.resume()
        try await settle(document)
        XCTAssertEqual(reads, [0, 1, 1, 2])
        XCTAssertTrue(document.isFinished)
        XCTAssertEqual(document.status, "")
    }

    func testAFailedPageStopsWithItsReasonAndCanBeRetried() async throws {
        let document = DocumentTranslation()
        failing = 1
        document.start("a.pdf", work(3), target: "fr")
        try await settle(document)
        XCTAssertEqual(document.status, "page 1 failed")
        XCTAssertEqual(document.pages.map(\.isFinished), [true, false, false])
        document.resume()
        try await settle(document)
        XCTAssertTrue(document.isFinished)
        XCTAssertEqual(document.status, "")
    }

    func testAnotherLanguageTranslatesAgainWithoutReadingAgain() async throws {
        let document = DocumentTranslation()
        document.start("a.pdf", work(2), target: "fr")
        try await settle(document)
        document.retarget("fr")
        XCTAssertFalse(document.busy)
        document.retarget("ja")
        try await settle(document)
        XCTAssertEqual(reads, [0, 1])
        XCTAssertEqual(document.text(page: 0), "ja:Header\nja:Sentence 0\n12.50")
        document.close()
        XCTAssertFalse(document.isOpen)
    }
}
