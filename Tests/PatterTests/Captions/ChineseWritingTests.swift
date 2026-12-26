import Foundation
import AppKit
import PatterLanguageKit
import XCTest
@testable import Patter

final class ChineseWritingTests: XCTestCase {
    let simplified = "图书馆准备开门，读者可以借书。"
    let traditional = "圖書館準備開門，讀者可以借書。"

    func testSpokenLanguagesAndWrittenTargets() {
        XCTAssertTrue(PatterLanguages.choices.contains { $0.key == "Chinese" })
        XCTAssertFalse(PatterLanguages.choices.contains { $0.key == "zh-Hant" })
        XCTAssertTrue(PatterLanguages.targets.contains { $0.key == "zh-Hans" })
        XCTAssertTrue(PatterLanguages.targets.contains { $0.key == "zh-Hant" })
        XCTAssertEqual(TranslationTarget("Chinese").display(traditional), traditional)
        XCTAssertEqual(TranslationTarget("zh-Hans").display(traditional), simplified)
        XCTAssertEqual(TranslationTarget("zh-Hant").display(simplified), traditional)
        XCTAssertEqual(TranslationTarget("zh-TW").modelLanguage, "Chinese")
        XCTAssertEqual(TranslationTarget("zh-TW").script, .traditional)
        XCTAssertEqual(TranslationTarget("Spanish").modelLanguage, "Spanish")
    }

    func testMixedAndUnderstoodSpeechPreservesJapaneseAndEnglish() {
        let target = TranslationTarget("zh-Hant")
        XCTAssertNil(target.chineseOriginal("图书馆で本を借ります。", language: "Japanese"))
        XCTAssertEqual(target.displayUnderstood("図書館で本を借ります。", language: "Japanese", observed: ["Japanese"]), "図書館で本を借ります。")
        XCTAssertEqual(target.displayUnderstood("日本の図書館です。", language: "Chinese", observed: ["Chinese"]), "日本の図書館です。")
        let mixed = "图书馆开门了。 The library is open."
        XCTAssertNil(target.chineseOriginal(mixed, language: nil, observed: ["English", "Chinese"]))
        XCTAssertEqual(target.displayUnderstood(mixed, language: nil, observed: ["English", "Chinese"]), "圖書館開門了。 The library is open.")
        let combined = InferenceResult(id: "demo", text: mixed, languages: ["Chinese", "English"])
        XCTAssertFalse(RoutedInferenceWorker.shouldSkip(combined, target: "zh-Hant", understood: []))
        XCTAssertTrue(RoutedInferenceWorker.shouldSkip(combined, target: "zh-Hant", understood: ["English"]))
        let unresolved = InferenceResult(id: "es", text: "Este es un texto claramente escrito en español.",
                                         languages: ["Portuguese", "Spanish"])
        XCTAssertTrue(RoutedInferenceWorker.hasUnfamiliarSpeech(unresolved, target: "Spanish", understood: []))
        XCTAssertFalse(RoutedInferenceWorker.shouldSkip(unresolved, target: "Spanish", understood: []))
        XCTAssertFalse(RoutedInferenceWorker.hasUnfamiliarSpeech(unresolved, target: "Spanish", understood: ["Portuguese"]))
    }

    func testScreenBrowserAndOfflineEndpointCanConvertWithoutAWorker() async throws {
        let screen = try await TextTranslationService.shared.translate(simplified, to: "zh-Hant")
        let page = try await TextTranslationService.shared.translate(traditional, to: "zh-Hans", source: "com.google.Chrome")
        XCTAssertEqual(screen, traditional)
        XCTAssertEqual(page, simplified)
        let unavailable = try RemoteEndpoint(RemoteProfile(name: "Offline", baseURL: RemoteProfile.address("http://127.0.0.1:1")), token: "")
        let explicit = try await TextTranslationService.shared.translate(traditional, to: "zh-Hans", from: "Chinese",
            snapshot: TextTranslationRoute(endpoint: unavailable, model: .selected))
        XCTAssertEqual(explicit, simplified)
        let converted = try await unavailable.translate(simplified, to: "zh-Hant")
        XCTAssertEqual(converted, traditional)
    }

    @MainActor
    func testVisionImageTextIsDisplayedInChosenScript() async throws {
        let size = CGSize(width: 740, height: 140)
        let scene = NSImage(size: size, flipped: false) { bounds in
            NSColor.white.setFill()
            bounds.fill()
            ("图书馆星期五开放。" as NSString).draw(at: CGPoint(x: 30, y: 45),
                withAttributes: [.font: NSFont.systemFont(ofSize: 44), .foregroundColor: NSColor.black])
            return true
        }
        var rect = CGRect(origin: .zero, size: size)
        let image = try XCTUnwrap(scene.cgImage(forProposedRect: &rect, context: nil, hints: nil))
        let recognized = try await ScreenReader.recognize(image)
        let original = try XCTUnwrap(recognized.first?.text)
        XCTAssertTrue(original.contains("图书馆"))
        let translated = try await TextTranslationService.shared.translate(original, to: "zh-Hant")
        XCTAssertTrue(translated.contains("圖書館星期五開放"))
    }
}
