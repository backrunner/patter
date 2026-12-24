import AppKit
import XCTest
@testable import PatterWorker

final class DocumentReaderTests: XCTestCase {
    func testSimpleFormulasBecomeCharactersAndRealOnesStay() {
        XCTAssertEqual(DocumentText.clean("Turn left \\(\\rightarrow\\) Hall 4 "), "Turn left → Hall 4")
        XCTAssertEqual(DocumentText.clean("An area of 40 \\(\\mathrm{m}^{2}\\) at 21\\(^\\circ\\)C"), "An area of 40 m² at 21°C")
        XCTAssertEqual(DocumentText.clean("CO\\(_{2}\\) and note\\(^{12}\\)"), "CO₂ and note¹²")
        XCTAssertEqual(DocumentText.clean("\\(\\frac{a}{b}\\)"), "\\frac{a}{b}")
        // A path or a price is not a formula.
        XCTAssertEqual(DocumentText.clean("C:\\temp costs $5 ~ $6"), "C:\\temp costs $5 ~ $6")
    }

    func testOnlyLongRepetitionEndsTheText() throws {
        let sentence = Array(100..<148)
        XCTAssertNil(DocumentText.repeatedTail(sentence + sentence))
        XCTAssertNil(DocumentText.repeatedTail(Array(0..<512)))
        let phrase = Array(1...32), looping = Array(200..<232) + Array(repeating: phrase, count: 4).flatMap { $0 }
        let excess = try XCTUnwrap(DocumentText.repeatedTail(looping))
        XCTAssertEqual(Array(looping.dropLast(excess)), Array(200..<232) + phrase)
        XCTAssertEqual(DocumentText.repeatedTail(Array(repeating: 7, count: 64)), 63)
    }

    func testImagesFitTheModelsGridAndPixelRange() {
        for (width, height) in [(1, 1), (30, 900), (640, 80), (1000, 1000), (5120, 60), (4000, 3000), (2400, 1200)] {
            let size = DocumentTextReader.fittedSize(width: width, height: height)
            XCTAssertTrue(size.width.isMultiple(of: 28) && size.height.isMultiple(of: 28), "\(width)×\(height)")
            XCTAssertLessThanOrEqual(size.width * size.height, 1_003_520, "\(width)×\(height)")
            XCTAssertGreaterThanOrEqual(size.width * size.height, 100_000, "\(width)×\(height)")
        }
        let page = DocumentTextReader.fittedSize(width: 4000, height: 2000)
        XCTAssertEqual(Double(page.width) / Double(page.height), 2, accuracy: 0.1)
    }

    func testImageTokensSpreadOverRowsAndColumns() {
        let (axes, next) = DocumentTextReader.positions(before: 3, grid: PatchGrid(height: 4, width: 6), after: 2)
        XCTAssertEqual(axes[0], [0, 1, 2, 3, 3, 3, 3, 3, 3, 6, 7])
        XCTAssertEqual(axes[1], [0, 1, 2, 3, 3, 3, 4, 4, 4, 6, 7])
        XCTAssertEqual(axes[2], [0, 1, 2, 3, 4, 5, 3, 4, 5, 6, 7])
        XCTAssertEqual(next, 8)
    }

    /// Set PATTER_TEST_OCR_DIR to read with the real weights.
    func testRealWeightsReadABatchLikeSingleImages() async throws {
        guard let path = ProcessInfo.processInfo.environment["PATTER_TEST_OCR_DIR"] else {
            throw XCTSkip("Set PATTER_TEST_OCR_DIR to run the real OCR model")
        }
        let sentences = ["The library opens on Friday.", "図書館は金曜日に開館します。",
                         "The north elevator will be out of service while the contractor replaces the motor."]
        let images = try sentences.map { sentence -> Data in
            let context = try XCTUnwrap(CGContext(data: nil, width: 1500, height: 110, bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 1500, height: 110))
            context.textPosition = CGPoint(x: 20, y: 40)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: sentence, attributes: [
                .font: NSFont.systemFont(ofSize: 34), .foregroundColor: NSColor.black])), context)
            return try XCTUnwrap(NSBitmapImageRep(cgImage: XCTUnwrap(context.makeImage())).representation(using: .png, properties: [:]))
        }
        let reader = try await DocumentTextReader(directory: URL(fileURLWithPath: path, isDirectory: true))
        XCTAssertEqual(try reader.read(images), sentences)
        XCTAssertEqual(try images.flatMap { try reader.read([$0]) }, sentences)
        XCTAssertEqual(try reader.read([DocumentTextReader.probe]).count, 1)
        XCTAssertThrowsError(try reader.read([Data("not an image".utf8)]))
    }
}
