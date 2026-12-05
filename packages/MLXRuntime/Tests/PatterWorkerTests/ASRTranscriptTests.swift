import XCTest
@testable import PatterWorker

final class ASRTranscriptTests: XCTestCase {
    private func decode(_ text: String, _ reported: String? = nil) -> ASRTranscript {
        ASRTranscript.decode(text, reported: reported, supported: ["English", "Chinese", "Spanish"])
    }

    func testRecoversLanguageFromFramedHeaderAndRemovesProtocolTokens() {
        let words = "请检查麦克风的输入电平。"
        let result = decode("<|im_start|>language Chinese<asr_text>\(words)<|im_end|>", "English")
        XCTAssertEqual(result.text, words)
        XCTAssertEqual(result.language, "Chinese")
        let nested = decode("First sentence.<|im_start|>assistant\nlanguage Chinese<asr_text>你好。", "English")
        XCTAssertEqual(nested.text, "First sentence. 你好。")
        XCTAssertEqual(nested.languages, ["English", "Chinese"])
        XCTAssertNil(nested.language)
        XCTAssertEqual(decode("The phrase language Chinese was printed on the box.", "English").text,
                       "The phrase language Chinese was printed on the box.")
    }

    func testEmptyAndUnknownSpansDoNotDeclareLanguages() {
        let chinese = decode("今天的列车将在下午三点钟到达车站。", "Chinese")
        let quiet = decode("<|im_end|>", "English")
        XCTAssertTrue(quiet.languages.isEmpty)
        XCTAssertEqual(ASRTranscript.joined([quiet, chinese, decode("", "None")]).language, "Chinese")
        XCTAssertNil(decode("…", "None").language)
        XCTAssertNil(decode("OK", "Unknown").language)
        XCTAssertEqual(decode("The town library is closed for scheduled repairs today.", "None").language, "English")
        XCTAssertNil(decode("We meet in the library. 我们明天早上会在这里开会。").language)
        XCTAssertNil(ASRTranscript.joined([chinese, decode("OK", "Unknown")]).language)
    }

    func testGenuineShortForeignSpanPreventsSameLanguageSkip() {
        let result = ASRTranscript.joined([
            decode("今天的列车将在下午三点钟到达车站。", "Chinese"),
            decode("Hello!", "English")
        ])
        XCTAssertNil(result.language)
        XCTAssertFalse(LanguageDetection.canSkip(understood: ["Chinese"], detected: result.language,
                                                 text: result.text, names: result.languages.sorted()))
    }

    func testEveryUnfamiliarAcousticLabelMustReachAnUntranslatedSpan() {
        let observed: Set<String> = ["Portuguese", "Spanish"]
        XCTAssertTrue(LanguageDetection.needsWholeTranslation(audioLanguages: observed, understood: ["es"], located: []))
        XCTAssertTrue(LanguageDetection.needsWholeTranslation(audioLanguages: observed, understood: ["Spanish"], located: ["Spanish"]))
        XCTAssertFalse(LanguageDetection.needsWholeTranslation(audioLanguages: observed, understood: ["Spanish"], located: ["pt"]))
        XCTAssertFalse(LanguageDetection.needsWholeTranslation(audioLanguages: observed, understood: ["Portuguese", "Spanish"], located: []))
    }
}
