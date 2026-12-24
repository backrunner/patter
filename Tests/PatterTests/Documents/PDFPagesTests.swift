import AppKit
import PDFKit
import XCTest
@testable import Patter

final class PDFPagesTests: XCTestCase {
    private let left = "The north elevator will be out of service from Monday until Friday while the contractor replaces the drive motor and both safety brakes."
    private let right = "Residents who need help moving heavy items can book a time slot at the front desk one day in advance."
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func write(_ text: String, in rect: CGRect, size: CGFloat = 12, to context: CGContext) {
        let string = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.black])
        CTFrameDraw(CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(string), CFRange(), CGPath(rect: rect, transform: nil), nil), context)
    }
    private func columns(_ context: CGContext) {
        write(left, in: CGRect(x: 60, y: 500, width: 225, height: 200), to: context)
        write(right, in: CGRect(x: 320, y: 500, width: 225, height: 200), to: context)
    }
    private func picture(_ size: CGSize, _ draw: (CGContext) -> Void) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width * 3), height: Int(size.height * 3), bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(origin: .zero, size: CGSize(width: size.width * 3, height: size.height * 3)))
        context.scaleBy(x: 3, y: 3)
        draw(context)
        return try XCTUnwrap(context.makeImage())
    }
    private func pdf(_ draw: (CGContext) throws -> Void) throws -> URL {
        let url = folder.appending(path: UUID().uuidString + ".pdf")
        var box = CGRect(x: 0, y: 0, width: 600, height: 800)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        try draw(context)
        context.endPDFPage()
        context.closePDF()
        return url
    }
    private func texts(_ url: URL) async throws -> [String] {
        let pages = try PDFPages(url: url), image = try await pages.image(0)
        let regions = try await DocumentImageReader.regions(in: image, dividesShortPages: true)
        let texts = await pages.text(0, in: regions.map(\.bounds))
        return DocumentImageReader.blocks(regions, texts).map(\.text)
    }

    func testColumnsKeepTheirExactTextWhenThePageIsTurnedOrCropped() async throws {
        let url = try pdf(columns)
        let plain = try await texts(url)
        XCTAssertEqual(plain.joined(separator: " "), left + " " + right)
        let document = try XCTUnwrap(PDFDocument(url: url)), page = try XCTUnwrap(document.page(at: 0))
        page.rotation = 90
        page.setBounds(CGRect(x: 40, y: 450, width: 540, height: 280), for: .cropBox)
        let turned = folder.appending(path: "turned.pdf")
        XCTAssertTrue(document.write(to: turned))
        let pages = try PDFPages(url: turned), image = try await pages.image(0)
        XCTAssertEqual(Double(image.width) / Double(image.height), 280.0 / 540, accuracy: 0.01)
        // Text on its side is still found by the place it has on the page.
        let halves = await pages.text(0, in: [CGRect(x: 0, y: 0.5, width: 1, height: 0.5), CGRect(x: 0, y: 0, width: 1, height: 0.5)])
        XCTAssertEqual(halves.map(DocumentImageReader.unwrapped), [left, right])
    }

    func testScansAndHiddenTextNeedReadingWhilePicturesLeaveAGap() async throws {
        let size = CGSize(width: 600, height: 800), full = CGRect(origin: .zero, size: size)
        let digital = try PDFPages(url: pdf(columns))
        let scan = try PDFPages(url: pdf { $0.draw(try self.picture(size, self.columns), in: full) })
        let searchable = try PDFPages(url: pdf { context in
            context.draw(try self.picture(size, self.columns), in: full)
            context.setTextDrawingMode(.invisible)
            self.columns(context)
        })
        let usable = await [digital.hasText(0), scan.hasText(0), searchable.hasText(0)]
        XCTAssertEqual(usable, [true, false, false])
        let sign = CGSize(width: 400, height: 60)
        let mixed = try PDFPages(url: pdf { context in
            self.columns(context)
            context.draw(try self.picture(sign) { self.write("Opening hours: nine to five", in: CGRect(x: 10, y: 0, width: 380, height: 45), size: 24, to: $0) },
                         in: CGRect(x: 100, y: 200, width: 400, height: 60))
        })
        let image = try await mixed.image(0), regions = try await DocumentImageReader.regions(in: image, dividesShortPages: true)
        let texts = await mixed.text(0, in: regions.map(\.bounds)), hasText = await mixed.hasText(0)
        XCTAssertTrue(hasText)
        XCTAssertEqual(zip(regions, texts).filter { $1.isEmpty }.map { $0.0.text }, ["Opening hours: nine to five"])
    }

    func testHiddenTextInsideAFormIsFound() async throws {
        // Written by hand, because Core Graphics always writes text straight into the page.
        let form = "BT /F1 12 Tf 3 Tr 50 700 Td (Recognized by a scanner) Tj ET", page = "q /Fm0 Do Q"
        var data = Data("%PDF-1.4\n".utf8), offsets = [Int]()
        for (index, body) in ["<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
                              "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /Contents 4 0 R /Resources << /XObject << /Fm0 5 0 R >> >> >>",
                              "<< /Length \(page.count) >>\nstream\n\(page)\nendstream",
                              "<< /Type /XObject /Subtype /Form /BBox [0 0 600 800] /Resources << /Font << /F1 6 0 R >> >> /Length \(form.count) >>\nstream\n\(form)\nendstream",
                              "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"].enumerated() {
            offsets.append(data.count)
            data.append(Data("\(index + 1) 0 obj\n\(body)\nendobj\n".utf8))
        }
        let table = data.count
        data.append(Data(("xref\n0 7\n0000000000 65535 f \n" + offsets.map { String(format: "%010d 00000 n \n", $0) }.joined()
            + "trailer\n<< /Size 7 /Root 1 0 R >>\nstartxref\n\(table)\n%%EOF\n").utf8))
        let url = folder.appending(path: "form.pdf")
        try data.write(to: url)
        let pages = try PDFPages(url: url), text = await pages.text(0), usable = await pages.hasText(0)
        XCTAssertEqual(text, "Recognized by a scanner")
        XCTAssertFalse(usable)
    }

    func testLockedAndBrokenFilesAreRefused() throws {
        let document = try XCTUnwrap(PDFDocument(url: pdf(columns))), locked = folder.appending(path: "locked.pdf"), broken = folder.appending(path: "broken.pdf")
        XCTAssertTrue(document.write(to: locked, withOptions: [.userPasswordOption: "secret", .ownerPasswordOption: "owner"]))
        try Data("not a PDF".utf8).write(to: broken)
        XCTAssertThrowsError(try PDFPages(url: locked))
        XCTAssertThrowsError(try PDFPages(url: broken))
        XCTAssertEqual(PDFPages.plain("  e\u{AD}ﬃcient ﬁnish\n"), "efficient finish")
        XCTAssertEqual(PDFPages.plain("1 Setup . . . . . 12\n2 Results .\n3 End........ 40\nWait... version 1.5"),
                       "1 Setup 12\n2 Results\n3 End 40\nWait... version 1.5")
    }
}
