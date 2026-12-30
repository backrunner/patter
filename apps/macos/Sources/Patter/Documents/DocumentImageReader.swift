import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Reads a page with the downloaded OCR model. Vision finds the paragraphs, which it can do on photos
/// whose words it misreads, and the model reads each paragraph from its own crop.
enum DocumentImageReader {
    struct Region {
        let bounds: CGRect   // Vision coordinates, normalized with a bottom-left origin.
        var lineCount = 1
        /// What Vision read there.
        var text = ""
        /// Top left, top right, bottom right and bottom left of the text itself, which may be tilted. Empty when unknown.
        var corners: [CGPoint] = []
        static let page = Region(bounds: CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    struct Crop {
        let region: Int
        let data: Data
        let pixels: Int
    }

    /// The model reads at most this many pixels per crop, and enlarges anything below the minimum.
    private static let pixelRange = 112_896...1_003_520
    /// Keeps one request short, so captions running on the same worker don't wait, and within the service's frame limit.
    private static let batchImages = 16, batchPixels = 3_000_000, batchBytes = 1_400_000

    /// Small snippets and UI screenshots don't always produce a Vision document.
    static func vision(_ image: CGImage) async throws -> [ScreenText] {
        if let regions = try? await regions(in: image, dividesShortPages: true) {
            let paragraphs = blocks(regions, regions.map(\.text))
            if !paragraphs.isEmpty { return paragraphs }
        }
        try Task.checkCancellation()
        return try await ScreenReader.recognize(image)
    }

    static func quickText(_ source: TranslationImage) async throws -> String {
        let image = try await source.decode()
        try Task.checkCancellation()
        let model = LocalModelSetup.selected
        var lines = [ScreenText]()
        if model.ocr != nil { lines = (try? await read(image, with: model)) ?? [] }
        try Task.checkCancellation()
        if lines.isEmpty { lines = try await vision(image) }
        guard !lines.isEmpty else { throw PatterError(l("No readable text found.", "没有识别到可读文字。")) }
        return lines.map(\.text).joined(separator: "\n")
    }

    static func read(_ image: CGImage, with model: LocalModelSetup) async throws -> [ScreenText] {
        try await read(image, recognize: { try await perform($0, with: model) })
    }

    static func texts(of regions: [Region], in image: CGImage, with model: LocalModelSetup) async throws -> [String] {
        try await texts(of: regions, in: opaque(image), recognize: { try await perform($0, with: model) })
    }

    private static func perform(_ images: [Data], with model: LocalModelSetup) async throws -> [String] {
        try await LocalInferencePool.shared.perform(LocalInferenceInput(images: images), owner: nil, setup: model).texts ?? []
    }

    /// `recognize` returns the text of each encoded crop, in the same order.
    static func read(_ image: CGImage, layout: (CGImage) async throws -> [Region] = { try await regions(in: $0) },
                     recognize: ([Data]) async throws -> [String]) async throws -> [ScreenText] {
        let page = opaque(image)
        var regions = try await layout(page)
        // Without paragraphs to go by, the model reads the whole page at once.
        if regions.isEmpty { regions = [.page] }
        return blocks(regions, try await texts(of: regions, in: page, recognize: recognize))
    }

    private static func texts(of regions: [Region], in page: CGImage, recognize: ([Data]) async throws -> [String]) async throws -> [String] {
        var texts = [String](repeating: "", count: regions.count)
        for batch in batches(try regions.indices.map { try crop(page, to: regions[$0], index: $0) }) {
            try Task.checkCancellation()
            let read = try await recognize(batch.map(\.data))
            guard read.count == batch.count else { throw PatterError(l("The image reader returned incomplete text.", "图片识别结果不完整。")) }
            for (crop, text) in zip(batch, read) {
                texts[crop.region] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? regions[crop.region].text : text
            }
        }
        return texts
    }

    static func blocks(_ regions: [Region], _ texts: [String]) -> [ScreenText] {
        var blocks = [ScreenText]()
        for (region, text) in zip(regions, texts) {
            for block in text.components(separatedBy: "\n\n").map(unwrapped) where !block.isEmpty {
                // The numbers of a table row belong together.
                if let last = blocks.last, !hasWords(last.text), !hasWords(block), last.text.count + block.count < 80 {
                    blocks[blocks.count - 1] = ScreenText(id: last.id, text: last.text + "   " + block, bounds: last.bounds.union(region.bounds))
                    continue
                }
                if let last = blocks.last, continues(last, block, in: region) {
                    blocks[blocks.count - 1] = ScreenText(id: last.id, text: joined(last.text, block), bounds: last.bounds.union(region.bounds),
                                                          lineCount: last.lineCount + region.lineCount)
                    continue
                }
                blocks.append(ScreenText(id: blocks.count, text: block, bounds: region.bounds, lineCount: region.lineCount))
            }
        }
        return blocks
    }

    /// Whether a block carries on the sentence right above it. Vision sometimes divides a paragraph, and half a
    /// sentence translates badly.
    private static func continues(_ last: ScreenText, _ block: String, in region: Region) -> Bool {
        let divided = last.text.last == "-" && last.text.dropLast().last?.isLetter == true && block.first?.isLetter == true
        guard divided || (block.first?.isLowercase == true && last.text.count >= 40 && hasWords(last.text)
                          && last.text.last.map({ !".!?:;…。！？：；".contains($0) }) == true) else { return false }
        let gap = last.bounds.minY - region.bounds.maxY, line = last.bounds.height / CGFloat(max(1, last.lineCount))
        let shared = min(last.bounds.maxX, region.bounds.maxX) - max(last.bounds.minX, region.bounds.minX)
        // The line above reaches the right edge, so the text could only go on below it.
        return abs(gap) <= line && shared >= 0.9 * min(last.bounds.width, region.bounds.width) && last.bounds.maxX >= region.bounds.maxX - line
    }

    /// Numbers and symbols alone have nothing to translate.
    static func hasWords(_ text: String) -> Bool { text.contains(where: \.isLetter) }

    // MARK: Layout

    /// The paragraphs on a page. None means the page is best read whole, unless `dividesShortPages` rules that out.
    static func regions(in image: CGImage, dividesShortPages: Bool = false) async throws -> [Region] {
        if #available(macOS 26, *) {
            guard let document = try await RecognizeDocumentsRequest().perform(on: image).first?.document else { return [] }
            let paragraphs = document.paragraphs.map {
                Region(bounds: $0.boundingRegion.boundingBox.cgRect, lineCount: max(1, $0.lines.count), text: $0.transcript,
                       corners: corners($0.boundingRegion))
            }
            let lines = document.text.lines.map {
                Region(bounds: $0.boundingRegion.boundingBox.cgRect, text: $0.transcript, corners: corners($0.boundingRegion))
            }
            return paragraphs + uncovered(lines, by: paragraphs)
        }
        return try await lineRegions(in: image, dividesShortPages: dividesShortPages)
    }

    @available(macOS 26, *)
    private static func corners(_ region: NormalizedRegion) -> [CGPoint] {
        region.normalizedPoints.map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) }
    }

    /// Longer pages than this may not fit in one reading.
    private static let wholePageCharacters = 1_000

    /// Paragraphs built from single lines, for macOS versions without document recognition. Vision finds only some
    /// of the lines in a photo, so this splits just the pages that hold too much text to read whole.
    static func lineRegions(in image: CGImage, dividesShortPages: Bool = false) async throws -> [Region] {
        try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.automaticallyDetectsLanguage = true
            try VNImageRequestHandler(cgImage: image).perform([request])
            // Only the boxes matter here, so lines Vision isn't sure about stay.
            let lines = (request.results ?? []).compactMap { line in line.topCandidates(1).first.map { ($0.string, line.boundingBox) } }
            guard dividesShortPages || lines.reduce(0, { $0 + $1.0.count }) > wholePageCharacters else { return [] }
            return ScreenReader.paragraphs(lines).map { Region(bounds: $0.bounds, lineCount: $0.lineCount, text: $0.text) }
        }.value
    }

    /// Lines that belong to none of the paragraphs, so nothing on the page is left out.
    static func uncovered(_ lines: [Region], by paragraphs: [Region]) -> [Region] {
        lines.filter { line in
            !paragraphs.contains { paragraph in
                let shared = paragraph.bounds.intersection(line.bounds)
                return !shared.isNull && shared.width * shared.height >= 0.5 * line.bounds.width * line.bounds.height
            }
        }
    }

    // MARK: Crops

    /// Transparent images get the white page they are usually shown on; JPEG would turn it black.
    private static func opaque(_ image: CGImage) -> CGImage {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: image
        default: draw(image, width: image.width, height: image.height) ?? image
        }
    }

    private static func draw(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let page = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(page)
        context.interpolationQuality = .high
        context.draw(image, in: page)
        return context.makeImage()
    }

    /// The region in pixels from the top left, with a little room so no stroke is cut off.
    static func pixelRect(_ region: Region, width: Int, height: Int) -> CGRect {
        let w = CGFloat(width), h = CGFloat(height), bounds = region.bounds
        let margin = max(8, bounds.height * h / CGFloat(region.lineCount) * 0.15)
        return CGRect(x: bounds.minX * w, y: (1 - bounds.maxY) * h, width: bounds.width * w, height: bounds.height * h)
            .insetBy(dx: -margin, dy: -margin).integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))
    }

    /// Turns tilted text level. An upright box around it would also show parts of the lines above and below.
    static func leveled(_ image: CGImage, _ region: Region) -> CGImage? {
        guard region.corners.count == 4, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let points = region.corners.map { CGPoint(x: $0.x * CGFloat(image.width), y: $0.y * CGFloat(image.height)) }
        let across = CGVector(dx: points[1].x - points[0].x, dy: points[1].y - points[0].y), start = points[3]
        let width = hypot(across.dx, across.dy), height = hypot(points[0].x - start.x, points[0].y - start.y)
        // Turning softens the picture a little, so text that is level to within a few pixels stays as it is.
        guard width >= 1, height >= 1, abs(across.dy) > 3 || across.dx < 0 else { return nil }
        let margin = max(8, height / CGFloat(region.lineCount) * 0.15)
        guard let context = CGContext(data: nil, width: Int((width + 2 * margin).rounded(.up)), height: Int((height + 2 * margin).rounded(.up)),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        context.interpolationQuality = .high
        context.translateBy(x: margin, y: margin)
        context.rotate(by: -atan2(across.dy, across.dx))
        context.translateBy(x: -start.x, y: -start.y)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    private static func crop(_ image: CGImage, to region: Region, index: Int) throws -> Crop {
        let rect = pixelRect(region, width: image.width, height: image.height)
        let failure = PatterError(l("Part of the image could not be prepared for reading.", "无法处理图片中的部分区域。"))
        guard !rect.isEmpty, var part = leveled(image, region) ?? image.cropping(to: rect) else { throw failure }
        let pixels = part.width * part.height
        if pixels > pixelRange.upperBound {
            let scale = (Double(pixelRange.upperBound) / Double(pixels)).squareRoot()
            part = draw(part, width: max(1, Int(Double(part.width) * scale)), height: max(1, Int(Double(part.height) * scale))) ?? part
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { throw failure }
        CGImageDestinationAddImage(destination, part, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw failure }
        return Crop(region: index, data: data as Data, pixels: max(pixelRange.lowerBound, part.width * part.height))
    }

    /// Crops of similar size go together, because a batch takes as long as its longest text.
    static func batches(_ crops: [Crop]) -> [[Crop]] {
        var batches = [[Crop]](), pixels = 0, bytes = 0
        for crop in crops.sorted(by: { $0.pixels > $1.pixels }) {
            if let last = batches.last, last.count < batchImages, pixels + crop.pixels <= batchPixels, bytes + crop.data.count <= batchBytes {
                batches[batches.count - 1].append(crop)
                pixels += crop.pixels
                bytes += crop.data.count
            } else {
                batches.append([crop])
                pixels = crop.pixels
                bytes = crop.data.count
            }
        }
        return batches
    }

    // MARK: Text

    /// PDFs, and sometimes the model, keep the line breaks of wrapped text. Joins those, and keeps a break after a
    /// sentence or a short line.
    static func unwrapped(_ text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard var result = lines.first else { return "" }
        let longest = lines.map(\.count).max() ?? 0
        for (previous, line) in zip(lines, lines.dropFirst()) {
            if previous.count * 10 < longest * 6 || previous.last.map({ ".!?。！？:：".contains($0) }) == true {
                result += "\n" + line
            } else {
                result = joined(result, line)
            }
        }
        return result
    }

    private static func joined(_ text: String, _ line: String) -> String {
        if text.hasSuffix("-") {
            // A hyphen that only divides a word goes. One in a compound like “state-of-the-” stays.
            let word = text.split(whereSeparator: \.isWhitespace).last?.dropLast() ?? ""
            let divides = word.last?.isLetter == true && !word.contains("-") && line.first?.isLowercase == true
            return (divides ? String(text.dropLast()) : text) + line
        }
        let tight = ScreenReader.containsCJK(text.last) && ScreenReader.containsCJK(line.first)
        return text + (tight ? "" : " ") + line
    }
}
