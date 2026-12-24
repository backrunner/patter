import CoreGraphics
import Foundation
import ImageIO
import MLX
import MLXHuggingFace
import MLXLMCommon
import MLXNN
import Tokenizers

/// Reads cropped paragraphs of a page with PaddleOCR-VL. One request's crops decode together as a batch,
/// so a full page takes little longer than its longest paragraph.
final class DocumentTextReader {
    enum ReaderError: LocalizedError {
        case image, prompt
        var errorDescription: String? {
            switch self {
            case .image: "The image could not be decoded."
            case .prompt: "The OCR tokenizer is missing the model's image tokens."
            }
        }
    }

    static let maxImages = 16
    /// The model's published pixel range for text recognition, and its patch size after merging.
    private static let pixelRange = 112_896...1_003_520
    private static let block = 28
    private static let maxNewTokens = 2_048

    /// A blank pixel, enough to run every layer when a downloaded model is checked.
    static let probe = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGP4DwABAQEAsTj2FAAAAABJRU5ErkJggg==")!

    private let model: PaddleOCRVLModel
    private let tokenizer: any MLXLMCommon.Tokenizer
    private let before: [Int]
    private let after: [Int]

    init(directory: URL) async throws {
        tokenizer = try await #huggingFaceTokenizerLoader().load(from: directory)
        model = try PaddleOCRVLModel.load(from: directory)
        before = tokenizer.encode(text: "<|begin_of_sentence|>User: <|IMAGE_START|>", addSpecialTokens: false)
        after = tokenizer.encode(text: "<|IMAGE_END|>OCR:\nAssistant:\n", addSpecialTokens: false)
        guard tokenizer.convertTokenToId("<|IMAGE_PLACEHOLDER|>") == model.config.imageToken,
              let start = tokenizer.convertTokenToId("<|IMAGE_START|>"), before.last == start,
              let end = tokenizer.convertTokenToId("<|IMAGE_END|>"), after.first == end else { throw ReaderError.prompt }
    }

    /// Text of each encoded image, in the same order. An image without readable text gives an empty string.
    func read(_ images: [Data]) throws -> [String] {
        let inputs = try images.map { try Self.pixels(of: $0) }
        let prompts = inputs.map { Prompt(features: model.features($0.pixels, grid: $0.grid), grid: $0.grid) }
        asyncEval(prompts.map(\.features))
        return generate(prompts).map { DocumentText.clean(tokenizer.decode(tokenIds: $0, skipSpecialTokens: true)) }
    }

    // MARK: Image

    /// Nearest size the model accepts: multiples of 28 pixels, within its pixel range, close to the original shape.
    static func fittedSize(width: Int, height: Int) -> (width: Int, height: Int) {
        func snap(_ value: Double, _ rule: FloatingPointRoundingRule) -> Int { max(block, Int((value / Double(block)).rounded(rule)) * block) }
        let w = Double(max(1, width)), h = Double(max(1, height))
        let size = (width: snap(w, .toNearestOrEven), height: snap(h, .toNearestOrEven))
        let area = size.width * size.height
        if area > pixelRange.upperBound {
            let scale = (Double(pixelRange.upperBound) / (w * h)).squareRoot()
            return (snap(w * scale, .down), snap(h * scale, .down))
        }
        if area < pixelRange.lowerBound {
            let scale = (Double(pixelRange.lowerBound) / (w * h)).squareRoot()
            return (snap(w * scale, .up), snap(h * scale, .up))
        }
        return size
    }

    private static func pixels(of data: Data) throws -> (pixels: MLXArray, grid: PatchGrid) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width > 0, image.height > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw ReaderError.image }
        let (width, height) = fittedSize(width: image.width, height: image.height)
        let rowBytes = width * 4
        var bytes = [UInt8](repeating: 255, count: rowBytes * height)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: rowBytes, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { throw ReaderError.image }
        let patch = block / 2, grid = PatchGrid(height: height / patch, width: width / patch)
        let scaled = MLXArray(bytes, [height, width, 4])[0..., 0..., ..<3].asType(.float32) / 127.5 - 1
        let patches = scaled.reshaped(grid.height, patch, grid.width, patch, 3).transposed(0, 2, 1, 3, 4)
        return (patches.reshaped(grid.patches, patch, patch, 3), grid)
    }

    // MARK: Decoding

    private struct Prompt { let features: MLXArray, grid: PatchGrid }

    /// Text positions count up. Image tokens keep the same time and spread over rows and columns.
    static func positions(before: Int, grid: PatchGrid, after: Int) -> (axes: [[Int32]], next: Int32) {
        let rows = grid.height / 2, columns = grid.width / 2
        var axes = Array(repeating: (0..<Int32(before)).map { $0 }, count: 3)
        for row in 0..<rows {
            for column in 0..<columns {
                axes[0].append(Int32(before))
                axes[1].append(Int32(before + row))
                axes[2].append(Int32(before + column))
            }
        }
        let resume = Int32(before + max(rows, columns)), next = resume + Int32(after)
        for axis in 0..<3 { axes[axis].append(contentsOf: resume..<next) }
        return (axes, next)
    }

    private func generate(_ prompts: [Prompt]) -> [[Int]] {
        guard !prompts.isEmpty else { return [] }
        let head = model.embed(MLXArray(before.map(Int32.init))), tail = model.embed(MLXArray(after.map(Int32.init)))
        let lengths = prompts.map { before.count + $0.grid.tokens + after.count }, longest = lengths.max()!
        var rows = [MLXArray](), axes = [[Int32]](repeating: [], count: 3), next = [Int32](), padding = [Int32]()
        for (prompt, length) in zip(prompts, lengths) {
            // Prompts are aligned on the right, so every row continues at the same cache offset.
            let blank = longest - length
            let content = [head, prompt.features.asType(head.dtype), tail]
            rows.append(concatenated(blank == 0 ? content : [MLXArray.zeros([blank, head.dim(1)], dtype: head.dtype)] + content, axis: 0))
            let position = Self.positions(before: before.count, grid: prompt.grid, after: after.count)
            for axis in 0..<3 { axes[axis] += Array(repeating: 0, count: blank) + position.axes[axis] }
            next.append(position.next)
            padding.append(Int32(blank))
        }
        let count = prompts.count, padded = padding.contains { $0 > 0 }
        let columns = MLXArray(0..<Int32(longest))
        var blanks = MLXArray(padding).reshaped(-1, 1)
        // A blank position may look at other blanks. With nothing to look at it would turn into NaN.
        let causal = columns.reshaped(-1, 1) .>= columns.reshaped(1, -1)
        let visible = (columns.reshaped(1, 1, -1) .>= blanks.expandedDimensions(axis: 1))
            .|| (columns.reshaped(1, -1, 1) .< blanks.expandedDimensions(axis: 1))
        let cache = model.makeCache()
        var token = argMax(model.prefill(stacked(rows), positions: MLXArray(axes.flatMap { $0 }, [3, count, longest]),
                                         mask: (causal .&& visible).expandedDimensions(axis: 1), cache: cache), axis: -1)
        asyncEval(token)

        var output = [[Int]](repeating: [], count: count)
        // The prompt that each row of the batch belongs to, and the prompts still being read.
        var slots = Array(0..<count), open = Set(0..<count)
        // Far more than any crop holds, so an image that sends the model in circles still ends.
        let limits = prompts.map { min(Self.maxNewTokens, 64 + $0.grid.tokens * 4) }
        while true {
            // The next step already runs on the GPU while this one's tokens are read.
            let positions = MLXArray(slots.map { next[$0] })
            for row in slots { next[row] += 1 }
            let length = cache[0].offset + 1
            let mask = padded ? (MLXArray(0..<Int32(length)).reshaped(1, -1) .>= blanks).reshaped(slots.count, 1, 1, length) : nil
            var following = argMax(model.step(token, positions: positions, mask: mask, cache: cache), axis: -1)
            asyncEval(following)

            for (row, value) in zip(slots, token.asArray(Int32.self)) where open.contains(row) {
                let id = Int(value)
                if id == model.config.endToken { open.remove(row); continue }
                output[row].append(id)
                if let excess = DocumentText.repeatedTail(output[row]) {
                    output[row].removeLast(excess)
                    open.remove(row)
                } else if output[row].count >= limits[row] { open.remove(row) }
            }
            if open.isEmpty { return output }
            // Copying the cache costs about a step, so finished rows leave once they are half the batch.
            if open.count * 2 <= slots.count {
                let kept = slots.indices.filter { open.contains(slots[$0]) }
                let index = MLXArray(kept.map(Int32.init))
                following = following[index]
                blanks = blanks[index]
                for layer in cache { layer.state = layer.state.map { $0[index] } }
                slots = kept.map { slots[$0] }
            }
            token = following
        }
    }
}
