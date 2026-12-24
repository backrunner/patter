import AppKit
import XCTest
@testable import Patter

final class DocumentImageReaderTests: XCTestCase {
    private typealias Region = DocumentImageReader.Region

    /// Two columns of text, drawn on a white or a transparent page.
    private func page(alpha: CGImageAlphaInfo = .noneSkipLast) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1400, height: 500, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: alpha.rawValue))
        if alpha == .noneSkipLast { context.setFillColor(gray: 1, alpha: 1); context.fill(CGRect(x: 0, y: 0, width: 1400, height: 500)) }
        for (text, x) in [("The library opens on Friday.", 60), ("The train leaves at noon.", 800)] {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 38), .foregroundColor: NSColor.black]))
            context.textPosition = CGPoint(x: x, y: 300)
            CTLineDraw(line, context)
        }
        return try XCTUnwrap(context.makeImage())
    }

    func testEachParagraphIsReadFromItsOwnCropAndTransparencyBecomesWhite() async throws {
        for alpha in [CGImageAlphaInfo.noneSkipLast, .premultipliedLast] {
            var sizes = [CGSize]()
            let lines = try await DocumentImageReader.read(page(alpha: alpha)) { images in
                try images.map { data in
                    let crop = try XCTUnwrap(NSBitmapImageRep(data: data))
                    sizes.append(CGSize(width: crop.pixelsWide, height: crop.pixelsHigh))
                    XCTAssertGreaterThan(try XCTUnwrap(crop.colorAt(x: 1, y: 1)?.usingColorSpace(.deviceRGB)).brightnessComponent, 0.95)
                    return "crop \(sizes.count)"
                }
            }
            XCTAssertEqual(lines.count, 2)
            XCTAssertEqual(Set(lines.map(\.text)), ["crop 1", "crop 2"])
            XCTAssertTrue(sizes.allSatisfy { $0.width < 700 && $0.height < 120 }, "\(sizes)")
        }
    }

    func testAPageWithoutParagraphsIsReadWhole() async throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 2400, height: 1200, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 2400, height: 1200))
        let image = try XCTUnwrap(context.makeImage())
        let lines = try await DocumentImageReader.read(image) { images in
            XCTAssertEqual(images.count, 1)
            let crop = try XCTUnwrap(NSBitmapImageRep(data: images[0]))
            XCTAssertLessThanOrEqual(crop.pixelsWide * crop.pixelsHigh, 1_003_520)
            XCTAssertEqual(Double(crop.pixelsWide) / Double(crop.pixelsHigh), 2, accuracy: 0.01)
            return ["First block.\n\nSecond block."]
        }
        XCTAssertEqual(lines.map(\.text), ["First block.", "Second block."])
        XCTAssertEqual(lines.map(\.id), [0, 1])
        let empty = try await DocumentImageReader.read(image) { _ in [""] }
        XCTAssertTrue(empty.isEmpty)
        do {
            _ = try await DocumentImageReader.read(image) { _ in [] }
            XCTFail("A missing text was accepted")
        } catch is PatterError {}
    }

    func testCropsKeepAMarginInsideThePageAndLooseLinesAreAdded() {
        let corner = DocumentImageReader.pixelRect(Region(bounds: CGRect(x: 0, y: 0.9, width: 0.5, height: 0.1)), width: 1000, height: 1000)
        XCTAssertEqual(corner, CGRect(x: 0, y: 0, width: 515, height: 115))
        let paragraph = Region(bounds: CGRect(x: 0.1, y: 0.5, width: 0.4, height: 0.2), lineCount: 4)
        let inside = CGRect(x: 0.1, y: 0.55, width: 0.4, height: 0.04), beside = CGRect(x: 0.6, y: 0.55, width: 0.3, height: 0.04)
        XCTAssertEqual(DocumentImageReader.uncovered([inside, beside].map { Region(bounds: $0) }, by: [paragraph]).map(\.bounds), [beside])
    }

    func testBatchesStayWithinTheirLimitsAndKeepEveryCrop() {
        func crop(_ index: Int, bytes: Int, pixels: Int) -> DocumentImageReader.Crop { .init(region: index, data: Data(count: bytes), pixels: pixels) }
        let small = DocumentImageReader.batches((0..<40).map { crop($0, bytes: 9_000, pixels: 112_896) })
        XCTAssertEqual(small.map(\.count), [16, 16, 8])
        let mixed = (0..<9).map { crop($0, bytes: 500_000, pixels: $0.isMultiple(of: 2) ? 1_003_520 : 200_000) }
        let batches = DocumentImageReader.batches(mixed)
        XCTAssertEqual(batches.flatMap { $0.map(\.region) }.sorted(), Array(0..<9))
        for batch in batches {
            XCTAssertLessThanOrEqual(batch.reduce(0) { $0 + $1.data.count }, 1_400_000)
            XCTAssertLessThanOrEqual(batch.reduce(0) { $0 + $1.pixels }, 3_010_560)
        }
        XCTAssertTrue(DocumentImageReader.batches([]).isEmpty)
    }

    func testAFullBatchFitsTheServiceFrame() throws {
        let images = (0..<4).map { _ in Data((0..<350_000).map { _ in UInt8.random(in: 0...255) }) }
        let data = try JSONEncoder().encode(LocalInferenceInput(images: images))
        XCTAssertLessThan(data.count, (2 << 20) - 4096)
        XCTAssertEqual(try JSONDecoder().decode(LocalInferenceInput.self, from: data).images, images)
        let reply = try JSONDecoder().decode(InferenceResult.self, from: Data(#"{"id":"1","texts":["a",""]}"#.utf8))
        XCTAssertEqual(reply.texts, ["a", ""])
    }

    func testWrappedLinesJoinAndRealBreaksStay() {
        XCTAssertEqual(DocumentImageReader.unwrapped("The elevator is out of service while the\ncontractor replaces the motor."),
                       "The elevator is out of service while the contractor replaces the motor.")
        XCTAssertEqual(DocumentImageReader.unwrapped("图书馆将于星期五上午九点重新开放并延长\n开放时间至晚上十点。"), "图书馆将于星期五上午九点重新开放并延长开放时间至晚上十点。")
        XCTAssertEqual(DocumentImageReader.unwrapped("Opening hours:\nMonday to Friday, nine to five"), "Opening hours:\nMonday to Friday, nine to five")
        XCTAssertEqual(DocumentImageReader.unwrapped("Room 4\nPlease return the keys to the front desk"), "Room 4\nPlease return the keys to the front desk")
        XCTAssertEqual(DocumentImageReader.unwrapped(" \n "), "")
        XCTAssertEqual(DocumentImageReader.unwrapped("a single mis-\nplaced block"), "a single misplaced block")
        XCTAssertEqual(DocumentImageReader.unwrapped("the state-of-the-\nart model"), "the state-of-the-art model")
        XCTAssertEqual(DocumentImageReader.unwrapped("between Paris-\nLyon and 2020-\n2026"), "between Paris-Lyon and 2020-2026")
    }

    func testTiltedTextIsTurnedLevelWithoutItsNeighbors() throws {
        // Three bars, 12 degrees off level. Only the middle one belongs to the region.
        let context = try XCTUnwrap(CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        let turn = CGAffineTransform(translationX: 300, y: 200).rotated(by: 12 * .pi / 180)
        context.concatenate(turn)
        for (y, color) in [(CGFloat(40), CGColor(red: 1, green: 0, blue: 0, alpha: 1)), (-20, CGColor(red: 0, green: 0, blue: 0, alpha: 1)),
                           (-80, CGColor(red: 1, green: 0, blue: 0, alpha: 1))] {
            context.setFillColor(color)
            context.fill(CGRect(x: -200, y: y, width: 400, height: 40))
        }
        let image = try XCTUnwrap(context.makeImage())
        let corners = [CGPoint(x: -200, y: 20), CGPoint(x: 200, y: 20), CGPoint(x: 200, y: -20), CGPoint(x: -200, y: -20)]
            .map { $0.applying(turn) }.map { CGPoint(x: $0.x / 600, y: $0.y / 400) }
        let level = try XCTUnwrap(DocumentImageReader.leveled(image, Region(bounds: CGRect(x: 0.1, y: 0.3, width: 0.7, height: 0.4), corners: corners)))
        XCTAssertEqual(Double(level.width), 416, accuracy: 1)
        XCTAssertEqual(Double(level.height), 56, accuracy: 1)
        let pixels = NSBitmapImageRep(cgImage: level)
        for x in stride(from: 12, to: 404, by: 28) {
            XCTAssertLessThan(try XCTUnwrap(pixels.colorAt(x: x, y: 28)).redComponent, 0.1)
            for y in [2, 53] {
                let edge = try XCTUnwrap(pixels.colorAt(x: x, y: y))
                XCTAssertGreaterThan(edge.greenComponent, 0.9, "part of a neighbor at \(x), \(y)")
            }
        }
        XCTAssertNil(DocumentImageReader.leveled(image, .page))
    }

    func testADividedSentenceIsJoinedButListsAndColumnsAreNot() {
        let above = Region(bounds: CGRect(x: 0.1, y: 0.60, width: 0.4, height: 0.06), lineCount: 3)
        let below = Region(bounds: CGRect(x: 0.1, y: 0.56, width: 0.35, height: 0.04), lineCount: 2)
        let beside = Region(bounds: CGRect(x: 0.55, y: 0.56, width: 0.35, height: 0.04), lineCount: 2)
        let apart = Region(bounds: CGRect(x: 0.1, y: 0.40, width: 0.35, height: 0.04), lineCount: 2)
        let start = "Positions on which the two models still disagree are sent", end = "to human annotators."
        func texts(_ second: Region, _ first: String = start, _ next: String = end) -> [String] {
            DocumentImageReader.blocks([above, second], [first, next]).map(\.text)
        }
        XCTAssertEqual(texts(below), [start + " " + end])
        XCTAssertEqual(texts(below, "Positions on which the two models still dis-", "agree are sent."), ["Positions on which the two models still disagree are sent."])
        XCTAssertEqual(texts(below, "Compared with PP-", "DocLayout, it is faster."), ["Compared with PP-DocLayout, it is faster."])
        let ending = Region(bounds: CGRect(x: 0.35, y: 0.60, width: 0.15, height: 0.02)), full = Region(bounds: CGRect(x: 0.1, y: 0.56, width: 0.4, height: 0.04), lineCount: 2)
        XCTAssertEqual(DocumentImageReader.blocks([ending, full], ["This is what the faithful-", "transcription set is for."]).map(\.text), ["This is what the faithfultranscription set is for."])
        XCTAssertEqual(texts(beside), [start, end])
        XCTAssertEqual(texts(apart), [start, end])
        XCTAssertEqual(texts(below, start + "."), [start + ".", end])
        XCTAssertEqual(texts(below, "apples", "pears"), ["apples", "pears"])
        XCTAssertEqual(texts(below, start, "Human annotators"), [start, "Human annotators"])
    }

    func testNumbersOfATableRowStayTogether() {
        let cells = ["Screws", "200", "0.12", "24.00", "Boards", "14"], regions = cells.map { _ in Region.page }
        XCTAssertEqual(DocumentImageReader.blocks(regions, cells).map(\.text), ["Screws", "200   0.12   24.00", "Boards", "14"])
        XCTAssertEqual(DocumentImageReader.blocks(regions, cells).map(\.id), [0, 1, 2, 3])
    }

    /// Set PATTER_TEST_WORKER and PATTER_TEST_OCR_DIR to read a page with the real model.
    func testRealModelReadsBothColumns() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let worker = environment["PATTER_TEST_WORKER"], let ocr = environment["PATTER_TEST_OCR_DIR"] else {
            throw XCTSkip("Set PATTER_TEST_WORKER and PATTER_TEST_OCR_DIR to read with the real OCR model.")
        }
        let missing = FileManager.default.temporaryDirectory.appending(path: "no-asr")
        let setup = LocalModelSetup(asr: missing, mt: nil, diarizer: nil, executable: URL(fileURLWithPath: worker), ocr: URL(fileURLWithPath: ocr))
        let pool = LocalInferencePool()
        defer { pool.shutdown() }
        let lines = try await DocumentImageReader.read(page()) { images in
            try await pool.perform(LocalInferenceInput(images: images), owner: nil, setup: setup).texts ?? []
        }
        XCTAssertEqual(lines.map(\.text), ["The library opens on Friday.", "The train leaves at noon."])
    }
}
