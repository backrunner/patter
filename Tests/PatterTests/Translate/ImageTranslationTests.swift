import AppKit
import XCTest
@testable import Patter

@MainActor
final class ImageTranslationTests: XCTestCase {
    private func screenshot() throws -> NSBitmapImageRep {
        let image = NSImage(size: NSSize(width: 950, height: 150), flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            ("The library opens on Friday." as NSString).draw(at: NSPoint(x: 30, y: 50), withAttributes: [
                .font: NSFont.systemFont(ofSize: 44), .foregroundColor: NSColor.black
            ])
            return true
        }
        return try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
    }

    func testImagePasteAndServiceReadLocalBytesAndTranslateRealVisionText() async throws {
        let board = NSPasteboard(name: .init("patter-image-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let bitmap = try screenshot()
        let formats: [(NSBitmapImageRep.FileType, NSPasteboard.PasteboardType)] = [(.png, .png), (.tiff, .tiff), (.jpeg, .init("public.jpeg"))]
        var received: TranslationImage?
        let services = TranslationServices(image: { received = $0 }, show: { _ in XCTFail("Image sent as text") })
        var error: NSString = ""
        for (format, type) in formats {
            board.clearContents()
            let data = try XCTUnwrap(bitmap.representation(using: format, properties: [:]))
            board.setData(data, forType: type)
            received = nil
            services.translateImage(board, userData: nil, error: &error)
            XCTAssertEqual(error, "")
            let image = try await XCTUnwrap(received).decode()
            XCTAssertEqual(image.width, bitmap.pixelsWide)
            XCTAssertEqual(image.height, bitmap.pixelsHigh)
        }
        let model = QuickTranslator { text, _, _, _, _ in "translation: " + text }
        model.showImage(try XCTUnwrap(received)) { source in
            try await DocumentImageReader.vision(source.decode()).map(\.text).joined(separator: "\n")
        }
        board.clearContents()
        for _ in 0..<500 where !model.resultReady && model.issue == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.origin, .image)
        XCTAssertTrue(model.output.lowercased().contains("translation: the library opens on friday"), model.issue ?? model.output)
        XCTAssertTrue(model.resultReady)
    }

    func testFileReferencesRichTextAndConcealedImages() async throws {
        let board = NSPasteboard(name: .init("patter-file-\(UUID().uuidString)"))
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).png")
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: url) }
        let data = try XCTUnwrap(screenshot().representation(using: .png, properties: [:]))
        try data.write(to: url)
        board.clearContents()
        board.writeObjects([url as NSURL])
        guard case .file(let imageURL) = try TranslationImage.pasted(board) else { return XCTFail("Missing image file") }
        XCTAssertEqual(imageURL.path, url.path)
        let image = try await TranslationImage.file(url).decode()
        XCTAssertGreaterThan(image.width, 0)
        board.clearContents()
        board.setData(data, forType: .png)
        board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        XCTAssertThrowsError(try TranslationImage.pasted(board))
        board.clearContents()
        board.setString("https://example.com/image.png", forType: .string)
        XCTAssertNil(try TranslationImage.pasted(board))
        board.clearContents()
        let rich = NSAttributedString(string: "A rich selection")
        board.setData(try rich.data(from: NSRange(location: 0, length: rich.length),
                                    documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]), forType: .rtf)
        var text: String?, error: NSString = ""
        TranslationServices { text = $0 }.translateSelection(board, userData: nil, error: &error)
        XCTAssertEqual(text, rich.string)
        XCTAssertEqual(error, "")
    }

    func testCancelledOCRCannotOverwriteTypingAndFailureNeverTranslates() async throws {
        var requests = [String]()
        let model = QuickTranslator(translate: { text, _, _, _, _ in
            requests.append(text)
            return text.uppercased()
        }, prewarm: { _, _ in })
        model.target = "French"
        model.showImage(.data(Data())) { _ in
            try? await Task.sleep(for: .milliseconds(100))
            return "stale"
        }
        XCTAssertTrue(model.readingImage)
        XCTAssertEqual(model.target, "French")
        model.input = "new text"
        model.edited()
        for _ in 0..<200 where !model.resultReady { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.output, "NEW TEXT")
        XCTAssertEqual(requests, ["new text"])
        model.showImage(.data(Data([0, 1, 2])))
        for _ in 0..<100 where model.readingImage { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(model.issue)
        XCTAssertFalse(model.resultReady)
        XCTAssertEqual(requests, ["new text"])
    }
}
