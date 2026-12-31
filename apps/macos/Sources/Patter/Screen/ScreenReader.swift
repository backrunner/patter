import CryptoKit
import Foundation
import Vision

struct ScreenText: Identifiable {
    let id: Int
    let text: String
    let bounds: CGRect   // Vision coordinates, normalized with a bottom-left origin.
    var translation: String?
    var lineCount = 1
}

enum ScreenReader {
    struct Observation {
        let text: String
        let confidence: Float
        let bounds: CGRect
    }

    static func recognize(_ image: CGImage, preferredLanguage: String? = nil) async throws -> [ScreenText] {
        try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            if let language = preferredLanguage, (try? request.supportedRecognitionLanguages().contains(language)) == true {
                request.recognitionLanguages = language == "en-US" ? [language] : [language, "en-US"]
                request.automaticallyDetectsLanguage = false
                request.minimumTextHeight = 0.008
            } else {
                request.automaticallyDetectsLanguage = true
            }
            request.usesLanguageCorrection = true
            try VNImageRequestHandler(cgImage: image).perform([request])
            var observations = extractObservations(from: request)
            let suspicious = observations.indices.filter { needsJapaneseRetry(observations[$0].text) }
            if !suspicious.isEmpty,
               (try? request.supportedRecognitionLanguages().contains("ja-JP")) == true {
                try Task.checkCancellation()
                let roi = japaneseRetryROI(for: suspicious.map { observations[$0].bounds })
                let retry = VNRecognizeTextRequest()
                retry.recognitionLevel = .accurate
                retry.automaticallyDetectsLanguage = false
                retry.recognitionLanguages = ["ja-JP"]
                retry.usesLanguageCorrection = true
                retry.regionOfInterest = roi
                try VNImageRequestHandler(cgImage: image).perform([retry])
                let candidates = extractObservations(from: retry, in: roi).filter { $0.confidence >= 0.5 }
                observations = mergeJapaneseRecovery(observations, candidates: candidates)
            }
            let lines = observations.compactMap { $0.confidence >= 0.35 ? ($0.text, $0.bounds) : nil }
            return ScreenTextGeometry.refine(paragraphs(lines), in: image)
        }.value
    }

    private static func extractObservations(from request: VNRecognizeTextRequest,
                                            in roi: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> [Observation] {
        (request.results ?? []).compactMap { observation in
            guard let best = observation.topCandidates(1).first,
                  !best.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let local = observation.boundingBox
            let bounds = CGRect(x: roi.minX + local.minX * roi.width,
                                y: roi.minY + local.minY * roi.height,
                                width: local.width * roi.width,
                                height: local.height * roi.height)
            return Observation(text: best.string, confidence: best.confidence, bounds: bounds)
        }
    }

    private static func japaneseRetryROI(for boxes: [CGRect]) -> CGRect {
        let union = boxes.reduce(CGRect.null) { $0.union($1) }
        let padY = max(0.02, boxes.map(\.height).max() ?? 0)
        let minY = max(0, min(0.99, union.minY - padY))
        let maxY = min(1, max(minY + 0.01, union.maxY + padY))
        return CGRect(x: 0, y: minY, width: 1, height: maxY - minY)
    }

    /// Vision's automatic language detection on macOS 14–26 can misclassify Kanji-heavy
    /// Japanese lines as Chinese, turning stripped Hiragana into internal CJK whitespace gaps.
    static func needsJapaneseRetry(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        guard scalars.contains(where: isHan) else { return false }
        for i in scalars.indices where isHan(scalars[i]) || isKana(scalars[i]) {
            var j = i + 1
            while j < scalars.count && CharacterSet.whitespaces.contains(scalars[j]) { j += 1 }
            if j > i + 1 && j < scalars.count && (isHan(scalars[j]) || isKana(scalars[j]) || isCJKPunctuation(scalars[j])) {
                return true
            }
        }
        return false
    }

    static func mergeJapaneseRecovery(_ observations: [Observation], candidates: [Observation]) -> [Observation] {
        var merged = observations
        for idx in merged.indices where needsJapaneseRetry(merged[idx].text) {
            let original = merged[idx]
            var bestMatch: Observation?
            var bestOverlap: CGFloat = 0
            for candidate in candidates where candidate.confidence >= 0.5 {
                let vOverlap = min(original.bounds.maxY, candidate.bounds.maxY) - max(original.bounds.minY, candidate.bounds.minY)
                let minH = min(original.bounds.height, candidate.bounds.height)
                guard minH > 0, vOverlap >= 0.5 * minH else { continue }
                let hOverlap = min(original.bounds.maxX, candidate.bounds.maxX) - max(original.bounds.minX, candidate.bounds.minX)
                guard original.bounds.width > 0, hOverlap >= 0.5 * original.bounds.width else { continue }
                let swallowsSibling = merged.indices.contains { other in
                    guard other != idx, merged[other].confidence >= 0.35 else { return false }
                    let sibling = merged[other].bounds
                    let ov = min(sibling.maxY, candidate.bounds.maxY) - max(sibling.minY, candidate.bounds.minY)
                    let oh = min(sibling.maxX, candidate.bounds.maxX) - max(sibling.minX, candidate.bounds.minX)
                    return ov >= 0.5 * min(sibling.height, candidate.bounds.height) && oh >= 0.3 * sibling.width
                }
                guard !swallowsSibling else { continue }
                let area = hOverlap * vOverlap
                if area > bestOverlap {
                    bestOverlap = area
                    bestMatch = candidate
                }
            }
            guard let match = bestMatch,
                  kanaCount(match.text) > kanaCount(original.text),
                  nonSpaceCount(match.text) > nonSpaceCount(original.text),
                  spaceCount(match.text) < spaceCount(original.text),
                  hanOverlapRatio(original: original.text, candidate: match.text) >= 0.6 else { continue }
            merged[idx] = match
        }
        return merged
    }

    private static func isHan(_ scalar: UnicodeScalar) -> Bool {
        let value = scalar.value
        return (0x3400...0x4DBF).contains(value) || (0x4E00...0x9FFF).contains(value)
            || (0xF900...0xFAFF).contains(value) || (0x20000...0x323AF).contains(value)
    }

    private static func isKana(_ scalar: UnicodeScalar) -> Bool {
        let value = scalar.value
        return (0x3040...0x309F).contains(value) || (0x30A0...0x30FF).contains(value) || (0x31F0...0x31FF).contains(value)
    }

    private static func isCJKPunctuation(_ scalar: UnicodeScalar) -> Bool {
        let value = scalar.value
        return (0x3001...0x303F).contains(value) || (0xFF01...0xFF1F).contains(value) || value == 0x2026
    }

    private static func nonSpaceCount(_ text: String) -> Int {
        text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.count
    }

    private static func spaceCount(_ text: String) -> Int {
        text.unicodeScalars.filter { CharacterSet.whitespaces.contains($0) }.count
    }

    private static func kanaCount(_ text: String) -> Int {
        text.unicodeScalars.filter(isKana).count
    }

    private static func hanOverlapRatio(original: String, candidate: String) -> Double {
        let originalHan = original.unicodeScalars.filter(isHan)
        guard !originalHan.isEmpty else { return 0 }
        var pool = [UnicodeScalar: Int]()
        for scalar in candidate.unicodeScalars where isHan(scalar) { pool[scalar, default: 0] += 1 }
        var matched = 0
        for scalar in originalHan where (pool[scalar] ?? 0) > 0 {
            pool[scalar]! -= 1
            matched += 1
        }
        return Double(matched) / Double(originalHan.count)
    }

    /// Rejoin wrapped lines while keeping adjacent columns, complete sentences and short UI labels distinct.
    static func paragraphs(_ observations: [(String, CGRect)]) -> [ScreenText] {
        var blocks = [ScreenText]()
        var lastLines = [CGRect]()
        var nearby = [Int]()
        for (text, box) in readingOrder(observations) {
            var nearest: Int?, nearestGap = CGFloat.infinity
            nearby.removeAll { lastLines[$0].minY - box.maxY > 0.035 }
            for i in nearby.reversed() {
                let previous = lastLines[i]
                let height = max(box.height, previous.height)
                let gap = previous.minY - box.maxY
                let overlap = min(previous.maxX, box.maxX) - max(previous.minX, box.minX)
                guard height > 0, gap >= -0.15 * height, gap <= 0.8 * height, gap < nearestGap,
                      min(box.height, previous.height) >= height * 0.72,
                      abs(previous.minX - box.minX) <= 0.025 || abs(previous.maxX - box.maxX) <= 0.025,
                      overlap >= 0.8 * min(box.width, previous.width), blocks[i].lineCount < 6,
                      blocks[i].text.count >= 12, blocks[i].text.count + text.count <= 750,
                      blocks[i].text.last.map({ !".!?。！？:：".contains($0) }) == true else { continue }
                nearest = i
                nearestGap = gap
            }
            if let i = nearest {
                let prior = blocks[i]
                let tight = prior.text.hasSuffix("-") || (containsCJK(prior.text.last) && containsCJK(text.first))
                blocks[i] = ScreenText(id: prior.id, text: prior.text + (tight ? "" : " ") + text,
                                       bounds: prior.bounds.union(box), lineCount: prior.lineCount + 1)
                lastLines[i] = box
            } else {
                nearby.append(blocks.count)
                blocks.append(ScreenText(id: blocks.count, text: text, bounds: box))
                lastLines.append(box)
            }
        }
        return blocks
    }

    // ICU's first strong directional character also works for short labels
    // and for names preceded by digits or punctuation.
    private static let firstStrong = try! NSRegularExpression(pattern: #"\p{bc=L}|(\p{bc=R}|\p{bc=AL})"#)
    static func readsRightToLeft(_ text: String) -> Bool {
        guard let match = firstStrong.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return false }
        return match.range(at: 1).location != NSNotFound
    }

    private static func readingOrder(_ observations: [(String, CGRect)]) -> [(String, CGRect)] {
        var result = [(String, CGRect)](), row = [(String, CGRect)]()
        func finishRow() {
            guard !row.isEmpty else { return }
            if row.count > 1 {
                let rtl = row.filter { readsRightToLeft($0.0) }.count * 2 > row.count
                row.sort { rtl ? $0.1.maxX > $1.1.maxX : $0.1.minX < $1.1.minX }
            }
            result.append(contentsOf: row)
            row.removeAll(keepingCapacity: true)
        }
        for item in observations.sorted(by: { $0.1.maxY > $1.1.maxY }) {
            if let anchor = row.first?.1,
               abs(anchor.midY - item.1.midY) > 0.4 * min(anchor.height, item.1.height) { finishRow() }
            row.append(item)
        }
        finishRow()
        return result
    }

    static func containsCJK(_ character: Character?) -> Bool {
        guard let value = character?.unicodeScalars.first?.value else { return false }
        return (0x3040...0x30ff).contains(value) || (0x3400...0x9fff).contains(value) || (0x20000...0x323af).contains(value)
    }

    static func pixelSignature(_ image: CGImage) async -> Data? {
        await Task.detached(priority: .utility) {
            guard let bytes = image.dataProvider?.data else { return nil }
            var hash = SHA256()
            var geometry = [image.width, image.height, image.bytesPerRow, image.bitsPerPixel]
            geometry.withUnsafeMutableBytes { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
            hash.update(data: bytes as Data)
            return Data(hash.finalize())
        }.value
    }

    static func displayRect(local: CGRect, height: CGFloat) -> CGRect {
        CGRect(x: local.minX, y: height - local.maxY, width: local.width, height: local.height)
    }
}
