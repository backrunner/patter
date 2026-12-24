import CoreGraphics
import PDFKit

/// The pages of an open PDF: their pictures, and the text stored in them. Works away from the main thread.
actor PDFPages {
    private let document: PDFDocument
    nonisolated let count: Int

    init(url: URL) throws {
        guard let document = PDFDocument(url: url), document.isLocked || document.pageCount > 0 else {
            throw PatterError(l("The PDF could not be opened.", "无法打开这份 PDF。"))
        }
        guard !document.isLocked else {
            throw PatterError(l("This PDF is locked with a password. Open a copy without one.", "此 PDF 已加密。请打开未设密码的副本。"))
        }
        self.document = document
        count = document.pageCount
    }

    /// The page as it is shown, turned and cropped.
    func image(_ index: Int) throws -> CGImage {
        let failure = PatterError(l("Page \(index + 1) could not be drawn.", "无法绘制第 \(index + 1) 页。"))
        guard let page = document.page(at: index) else { throw failure }
        let size = Self.size(page), long = max(size.width, size.height)
        guard long > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw failure }
        // 200 dots per inch, within reason for stamps and posters.
        let scale = min(max(200 / 72, 1_000 / long), 4_000 / long)
        guard let context = CGContext(data: nil, width: max(1, Int(size.width * scale)), height: max(1, Int(size.height * scale)),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw failure }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        context.interpolationQuality = .high
        context.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: context)
        guard let image = context.makeImage() else { throw failure }
        return image
    }

    /// Whether the page's own text can be used. Scans have none, or a hidden copy from the scanner's text recognition.
    func hasText(_ index: Int) -> Bool {
        guard let page = document.page(at: index), let text = page.string else { return false }
        let characters = text.unicodeScalars.filter { !$0.properties.isWhitespace }
        // Fonts without a character map give placeholders instead of text.
        let unreadable = characters.filter { $0.value == 0xFFFD || $0.value < 0x20 || $0.properties.generalCategory == .privateUse }.count
        guard !characters.isEmpty, unreadable * 10 <= characters.count else { return false }
        return page.pageRef.map(PDFTextVisibility.isMostlyVisible) ?? true
    }

    /// The text inside each region, in Vision's normalized coordinates of the page's image.
    func text(_ index: Int, in regions: [CGRect]) -> [String] {
        guard let page = document.page(at: index) else { return regions.map { _ in "" } }
        let size = Self.size(page), toPage = page.transform(for: .cropBox).inverted()
        return regions.map { region in
            let shown = CGRect(x: region.minX * size.width, y: region.minY * size.height,
                               width: region.width * size.width, height: region.height * size.height)
            return Self.plain(page.selection(for: shown.applying(toPage))?.string ?? "")
        }
    }

    func text(_ index: Int) -> String { Self.plain(document.page(at: index)?.string ?? "") }

    private static func size(_ page: PDFPage) -> CGSize {
        let size = page.bounds(for: .cropBox).size
        return page.rotation % 180 == 0 ? size : CGSize(width: size.height, height: size.width)
    }

    static func plain(_ text: String) -> String {
        var result = text.replacingOccurrences(of: "\u{AD}", with: "")
        for (ligature, letters) in [("ﬀ", "ff"), ("ﬁ", "fi"), ("ﬂ", "fl"), ("ﬃ", "ffi"), ("ﬄ", "ffl")] {
            result = result.replacingOccurrences(of: ligature, with: letters)
        }
        // The dots that lead to the page number in a table of contents.
        result = result.replacingOccurrences(of: #"(?m)(?:(?:(?:^|[^\S\n]+)\.(?=\s|$))+|[^\S\n]*\.{4,})(?=[^\S\n]*\d*[^\S\n]*$)"#,
                                             with: "", options: .regularExpression)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Counts how much of a page's text is drawn invisibly, as scanners do to make a picture searchable.
private final class PDFTextVisibility {
    private var mode = 0, saved = [Int](), depth = 0
    private var hidden = 0, visible = 0
    private let table: CGPDFOperatorTableRef

    static func isMostlyVisible(_ page: CGPDFPage) -> Bool {
        guard let table = CGPDFOperatorTableCreate() else { return true }
        defer { CGPDFOperatorTableRelease(table) }
        let count = PDFTextVisibility(table), content = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(content) }
        count.scan(content)
        return count.visible >= count.hidden
    }

    private init(_ table: CGPDFOperatorTableRef) {
        self.table = table
        CGPDFOperatorTableSetCallback(table, "q") { _, info in let count = PDFTextVisibility.from(info); count.saved.append(count.mode) }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in let count = PDFTextVisibility.from(info); count.mode = count.saved.popLast() ?? count.mode }
        CGPDFOperatorTableSetCallback(table, "Tr") { scanner, info in
            var mode: CGPDFInteger = 0
            if CGPDFScannerPopInteger(scanner, &mode) { PDFTextVisibility.from(info).mode = mode }
        }
        for name in ["Tj", "TJ", "'", "\""] {
            CGPDFOperatorTableSetCallback(table, name) { _, info in
                let count = PDFTextVisibility.from(info)
                // Modes 3 and 7 draw nothing.
                if count.mode % 4 == 3 { count.hidden += 1 } else { count.visible += 1 }
            }
        }
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in PDFTextVisibility.from(info).enter(scanner) }
    }

    private static func from(_ info: UnsafeMutableRawPointer?) -> PDFTextVisibility {
        Unmanaged<PDFTextVisibility>.fromOpaque(info!).takeUnretainedValue()
    }

    private func scan(_ content: CGPDFContentStreamRef) {
        let scanner = CGPDFScannerCreate(content, table, Unmanaged.passUnretained(self).toOpaque())
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
    }

    /// Text recognition tools often keep their hidden text in a form that the page only refers to.
    private func enter(_ scanner: CGPDFScannerRef) {
        let parent = CGPDFScannerGetContentStream(scanner)
        var name: UnsafePointer<CChar>?, stream: CGPDFStreamRef?, kind: UnsafePointer<CChar>?, resources: CGPDFDictionaryRef?
        guard depth < 8, CGPDFScannerPopName(scanner, &name), let name,
              let object = CGPDFContentStreamGetResource(parent, "XObject", name), CGPDFObjectGetValue(object, .stream, &stream),
              let stream, let form = CGPDFStreamGetDictionary(stream),
              CGPDFDictionaryGetName(form, "Subtype", &kind), let kind, String(cString: kind) == "Form" else { return }
        _ = CGPDFDictionaryGetDictionary(form, "Resources", &resources)
        let content = CGPDFContentStreamCreateWithStream(stream, resources ?? form, parent), outer = (mode, saved)
        defer { CGPDFContentStreamRelease(content); (mode, saved) = outer; depth -= 1 }
        depth += 1
        saved = []
        scan(content)
    }
}
