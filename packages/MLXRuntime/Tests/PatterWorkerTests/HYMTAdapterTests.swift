import XCTest
@testable import PatterWorker

final class HYMTAdapterTests: XCTestCase {
    func testTranslationPromptUsesOneLanguagePairAndRetainsTheWholeOriginal() throws {
        let source = "Take the 9:10 train,\nincluding the return ticket."
        let chinese = try HYMTAdapter.prompt(source, target: "Chinese", source: "English")
        XCTAssertTrue(chinese.hasPrefix("将以下文本翻译为中文"))
        XCTAssertTrue(chinese.hasSuffix("\n\n" + source))
        let toJapanese = try HYMTAdapter.prompt("请于周五开会。", target: "Japanese", source: "zh")
        XCTAssertTrue(toJapanese.hasPrefix("将以下文本翻译为日语"))
        let fromJapanese = try HYMTAdapter.prompt("金曜日に会いましょう。", target: "French", source: "Japanese")
        XCTAssertTrue(fromJapanese.hasPrefix("Translate the following segment into French"))
        XCTAssertEqual(HYMTAdapter.language("fil")?.english, "Filipino")
        XCTAssertEqual(HYMTAdapter.language("zh-Hant")?.chinese, "繁体中文")
        XCTAssertThrowsError(try HYMTAdapter.prompt(source, target: "Swedish", source: nil))
    }
}
