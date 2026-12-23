import AppKit
import CoreText
import Vision
import XCTest
@testable import Patter

final class ScreenTranslationTests: XCTestCase {
    func testWrappedParagraphsStayInsideTheirColumns() {
        let columns = ScreenReader.paragraphs([
            ("Reading a book at the", CGRect(x: 0.1, y: 0.8, width: 0.33, height: 0.03)),
            ("Departure times", CGRect(x: 0.59, y: 0.8, width: 0.28, height: 0.03)),
            ("city library.", CGRect(x: 0.1, y: 0.764, width: 0.16, height: 0.03)),
            ("have changed.", CGRect(x: 0.59, y: 0.764, width: 0.23, height: 0.03)),
            ("Next section", CGRect(x: 0.1, y: 0.62, width: 0.14, height: 0.03))
        ])
        XCTAssertEqual(columns.map(\.text), ["Reading a book at the city library.", "Departure times have changed.", "Next section"])
        XCTAssertEqual(columns.map(\.lineCount), [2, 2, 1])
        XCTAssertEqual(columns[0].bounds.minX, 0.1, accuracy: 0.0001)
        let chinese = ScreenReader.paragraphs([
            ("星期五的下午我们会一起去看", CGRect(x: 0, y: 0.6, width: 0.4, height: 0.04)),
            ("海。", CGRect(x: 0, y: 0.55, width: 0.07, height: 0.04))
        ])
        XCTAssertEqual(chinese.first?.text, "星期五的下午我们会一起去看海。")
    }
    func testDisplayOriginAndExcludedHelperBoundaries() {
        let local = CGRect(x: 120, y: 20, width: 240, height: 80)
        XCTAssertEqual(ScreenReader.displayRect(local: local, height: 900), CGRect(x: 120, y: 800, width: 240, height: 80))
        let rules: Set<String> = ["com.example.Secret", "pid:44@123"]
        XCTAssertTrue(ScreenReader.excludes(bundle: "com.example.secret.helper", pid: 5, rules: rules))
        XCTAssertFalse(ScreenReader.excludes(bundle: "com.example.Secretary", pid: 5, rules: rules))
        XCTAssertTrue(ScreenReader.excludes(bundle: "", pid: 44, rules: rules))
        XCTAssertFalse(ScreenReader.excludes(bundle: "", pid: 4, rules: rules))
    }

    func testDirectionalReadingOrderForColumnsOnTheSameRow() {
        let right = CGRect(x: 0.65, y: 0.75, width: 0.24, height: 0.06)
        let left = CGRect(x: 0.12, y: 0.754, width: 0.20, height: 0.06)
        XCTAssertTrue(ScreenReader.readsRightToLeft("123 — العربية"))
        XCTAssertFalse(ScreenReader.readsRightToLeft("123 — Library"))
        XCTAssertEqual(ScreenReader.paragraphs([("الوجهة", left), ("الانطلاق", right)]).map(\.text), ["الانطلاق", "الوجهة"])
        XCTAssertEqual(ScreenReader.paragraphs([("Arrival", right), ("Departure", left)]).map(\.text), ["Departure", "Arrival"])
    }

    @MainActor func testMultilingualVisionMatchesGlyphBoxesOnLightAndDarkSurfaces() async throws {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        let available = Set(try request.supportedRecognitionLanguages())
        let sentences = [("en-US", "The library opens on Friday."), ("zh-Hans", "图书馆星期五开放。"),
                         ("ja-JP", "図書館は金曜日に開館します。"), ("ar-SA", "تفتح المكتبة أبوابها يوم الجمعة.")]
            .filter { available.contains($0.0) }
        let width = 1200, height = 130 * sentences.count
        var overlaps = [CGFloat]()
        for (dark, fontSize) in [(false, CGFloat(42)), (true, CGFloat(25))] {
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(gray: dark ? 0.08 : 0.98, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            var reference = [CGRect]()
            for (i, entry) in sentences.enumerated() {
                let position = CGPoint(x: dark ? 225 : 50, y: height - 80 - 130 * i)
                let string = NSAttributedString(string: entry.1, attributes: [
                    .font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: dark ? NSColor.white : NSColor.black])
                let line = CTLineCreateWithAttributedString(string)
                context.textPosition = position
                CTLineDraw(line, context)
                reference.append(CTLineGetBoundsWithOptions(line, .useGlyphPathBounds).offsetBy(dx: position.x, dy: position.y))
            }
            let predictions = try await ScreenReader.recognize(try XCTUnwrap(context.makeImage()))
            XCTAssertEqual(predictions.count, sentences.count)
            for (i, line) in predictions.prefix(sentences.count).enumerated() {
                func normalized(_ s: String) -> String { String(s.filter { $0.isLetter || $0.isNumber }) }
                XCTAssertEqual(normalized(line.text), normalized(sentences[i].1), "\(sentences[i].0) \(fontSize)pt dark=\(dark): \(line.text)")
                let predicted = line.bounds.applying(CGAffineTransform(scaleX: CGFloat(width), y: CGFloat(height)))
                let expected = reference[i], intersection = predicted.intersection(expected)
                let area = intersection.width * intersection.height
                let iou = area / (predicted.width * predicted.height + expected.width * expected.height - area)
                overlaps.append(iou)
                print("OCR geometry", sentences[i].0, Int(fontSize), String(format: "%.3f", Double(iou)))
            }
        }
        XCTAssertFalse(overlaps.isEmpty)
        if !overlaps.isEmpty { XCTAssertGreaterThanOrEqual(overlaps.sorted()[overlaps.count / 2], 0.8) }
    }

    func testJapaneseRecoveryGuardsPreserveSpacedChineseAndSiblingColumns() {
        XCTAssertTrue(ScreenReader.needsJapaneseRetry("書館 金曜日 開館 。"))
        XCTAssertTrue(ScreenReader.needsJapaneseRetry("東京駅 到着 。"))
        XCTAssertTrue(ScreenReader.needsJapaneseRetry("明日の会議 午前十時 。"))
        XCTAssertTrue(ScreenReader.needsJapaneseRetry("図書館 開館"))
        XCTAssertFalse(ScreenReader.needsJapaneseRetry("図書館は金曜日に開館します。"))
        XCTAssertFalse(ScreenReader.needsJapaneseRetry("图书馆星期五开放。"))
        XCTAssertFalse(ScreenReader.needsJapaneseRetry("The library opens on Friday."))
        XCTAssertFalse(ScreenReader.needsJapaneseRetry("تفتح المكتبة أبوابها يوم الجمعة."))

        let shiftedBox = CGRect(x: 0.208, y: 0.327, width: 0.248, height: 0.062)
        let fullBox = CGRect(x: 0.188, y: 0.327, width: 0.268, height: 0.062)
        let chineseBox = CGRect(x: 0.187, y: 0.577, width: 0.172, height: 0.062)
        let merged = ScreenReader.mergeJapaneseRecovery(
            [
                .init(text: "图书馆 星期五 开放", confidence: 0.5, bounds: chineseBox),
                .init(text: "書館 金曜日 開館 。", confidence: 0.3, bounds: shiftedBox)
            ],
            candidates: [
                .init(text: "圏ギ倌 星期五 开放", confidence: 0.3, bounds: chineseBox),
                .init(text: "図書館は金曜日に開館します。", confidence: 1.0, bounds: fullBox)
            ]
        )
        XCTAssertEqual(merged[0].text, "图书馆 星期五 开放")
        XCTAssertEqual(merged[1].text, "図書館は金曜日に開館します。")
        XCTAssertEqual(merged[1].bounds, fullBox)

        // Preserves genuine spaced Chinese even if a higher-confidence ja-JP candidate strips spaces without recovering Kana.
        let preservedChinese = ScreenReader.mergeJapaneseRecovery(
            [.init(text: "繁體中文 測試 項目", confidence: 0.5, bounds: chineseBox)],
            candidates: [.init(text: "繁體中文測試項目", confidence: 1.0, bounds: chineseBox)]
        )
        XCTAssertEqual(preservedChinese[0].text, "繁體中文 測試 項目")

        // Rejects a candidate box that would swallow an adjacent column on the same row.
        let leftCol = CGRect(x: 0.05, y: 0.5, width: 0.25, height: 0.06)
        let rightCol = CGRect(x: 0.50, y: 0.5, width: 0.25, height: 0.06)
        let mergedCols = ScreenReader.mergeJapaneseRecovery(
            [
                .init(text: "图书馆星期五开放。", confidence: 1.0, bounds: leftCol),
                .init(text: "書館 金曜日 開館 。", confidence: 0.5, bounds: rightCol)
            ],
            candidates: [
                .init(text: "図書館は金曜日に開館します。", confidence: 1.0, bounds: leftCol.union(rightCol))
            ]
        )
        XCTAssertEqual(mergedCols[1].text, "書館 金曜日 開館 。")
    }

    @MainActor func testDarkSurfaceKanjiHeavyJapaneseAndTraditionalChineseOCR() async throws {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        let available = Set(try request.supportedRecognitionLanguages())
        guard available.contains("ja-JP"), available.contains("zh-Hant") else {
            throw XCTSkip("Vision ja-JP and zh-Hant models are required.")
        }
        let samples = [
            "東京駅に到着しました。",
            "明日の会議は午前十時からです。",
            "図書館は金曜日に開館します。",
            "音声認識と翻訳を開始します。"
        ]
        let width = 1200, height = 130 * samples.count
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 0.08, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for (i, text) in samples.enumerated() {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 25), .foregroundColor: NSColor.white
            ]))
            context.textPosition = CGPoint(x: 225, y: height - 80 - 130 * i)
            CTLineDraw(line, context)
        }
        let recognized = try await ScreenReader.recognize(try XCTUnwrap(context.makeImage()))
        func normalized(_ s: String) -> String { String(s.filter { $0.isLetter || $0.isNumber }) }
        XCTAssertEqual(recognized.map { normalized($0.text) }, samples.map(normalized))

        // Ensure Traditional Chinese lines are not degraded or dropped.
        let zhSamples = ["圖書館準備開門，讀者可以借書。", "我們今天去台北看電影。"]
        let zhHeight = 130 * zhSamples.count
        let zhContext = try XCTUnwrap(CGContext(data: nil, width: width, height: zhHeight, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        zhContext.setFillColor(gray: 0.08, alpha: 1)
        zhContext.fill(CGRect(x: 0, y: 0, width: width, height: zhHeight))
        for (i, text) in zhSamples.enumerated() {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 25), .foregroundColor: NSColor.white
            ]))
            zhContext.textPosition = CGPoint(x: 225, y: zhHeight - 80 - 130 * i)
            CTLineDraw(line, zhContext)
        }
        let zhRecognized = try await ScreenReader.recognize(try XCTUnwrap(zhContext.makeImage()))
        XCTAssertEqual(zhRecognized.map { normalized($0.text) }, zhSamples.map(normalized))
    }

    @MainActor private func sampleImage(x: CGFloat = 40) throws -> CGImage {
        let size = CGSize(width: 820, height: 140)
        let scene = NSImage(size: size, flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            ("Friday at the library." as NSString).draw(at: .init(x: x, y: 60), withAttributes: [
                .font: NSFont.systemFont(ofSize: 35), .foregroundColor: NSColor.black
            ])
            return true
        }
        var rect = CGRect(origin: .zero, size: size)
        return try XCTUnwrap(scene.cgImage(forProposedRect: &rect, context: nil, hints: nil))
    }

    @MainActor func testRealOCRReusesSameTranslationAfterMovingTextAndClearsOnFailure() async throws {
        let reader = ScreenTranslation()
        let still = try sampleImage(), moved = try sampleImage(x: 175)
        let failed = expectation(description: "Capture stopped when the selected area became private")
        var captures = 0, translations = 0
        var published = [String?]()
        let changes = reader.$lines.sink { lines in
            if let line = lines.first { published.append(line.translation) }
        }
        defer { changes.cancel() }
        var positions = [CGFloat]()
        reader.run(repeatCapture: true, frame: nil, onProblem: { failed.fulfill() }, translate: { text in
            XCTAssertEqual(text, "Friday at the library.")
            translations += 1
            return "星期五在图书馆。"
        }) {
            if let line = reader.lines.first { positions.append(line.bounds.minX) }
            captures += 1
            switch captures {
            case 1, 2: return still
            case 3: return moved
            default: throw PatterError("Excluded window")
            }
        }
        await fulfillment(of: [failed], timeout: 60)
        XCTAssertEqual(captures, 4)
        XCTAssertEqual(translations, 1)
        XCTAssertEqual(published, [nil, "星期五在图书馆。", "星期五在图书馆。"])
        XCTAssertEqual(positions.count, 3)
        if positions.count == 3 { XCTAssertGreaterThan(positions[2], positions[0] + 0.1) }
        XCTAssertTrue(reader.lines.isEmpty)
        XCTAssertFalse(reader.watching)
        XCTAssertFalse(reader.busy)
    }

    @MainActor func testStopDiscardsOutstandingTranslation() async throws {
        let reader = ScreenTranslation()
        let still = try sampleImage()
        let entered = expectation(description: "Translation started")
        let cancelled = expectation(description: "Translation task cancelled")
        reader.run(repeatCapture: false, frame: nil, translate: { _ in
            entered.fulfill()
            do { try await Task.sleep(for: .seconds(20)) }
            catch { cancelled.fulfill() }
            return "stale text"
        }) { still }
        await fulfillment(of: [entered], timeout: 45)
        reader.stop()
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertTrue(reader.lines.isEmpty)
        XCTAssertFalse(reader.busy)
    }
}
