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

    func testMultilingualCodeSwitchingAndShortUnderstoodDetection() {
        // Chinese + short Japanese kana must NOT be skipped as pure Chinese.
        let zhJaShort = "我们明天下午三点在会议室见，はい。"
        let zhJaNames = LanguageDetection.names(in: zhJaShort, reported: "Chinese")
        XCTAssertTrue(zhJaNames.contains("Chinese"))
        XCTAssertTrue(zhJaNames.contains("Japanese"))
        XCTAssertFalse(LanguageDetection.canSkip(understood: ["Chinese"], detected: "Chinese", text: zhJaShort, names: zhJaNames))
        XCTAssertFalse(LanguageDetection.canSkip(understood: ["Chinese"], detected: "Chinese", text: zhJaShort, names: ["Chinese"]))

        // Chinese + Japanese without period must NOT be misclassified as pure Japanese.
        let zhJaMixed = "今天天气很好ですね"
        XCTAssertFalse(LanguageDetection.isPurelyLanguage("Japanese", detected: "Japanese", text: zhJaMixed, names: ["Japanese"]))
        let zhJaMixedNames = LanguageDetection.names(in: zhJaMixed, reported: "Japanese")
        XCTAssertTrue(zhJaMixedNames.contains("Chinese"))
        XCTAssertTrue(zhJaMixedNames.contains("Japanese"))

        // Pure Japanese with multi-kanji compounds must remain purely Japanese.
        let pureJa = "明日の国際会議室で会議があります。"
        XCTAssertTrue(LanguageDetection.isPurelyLanguage("Japanese", detected: "Japanese", text: pureJa, names: LanguageDetection.names(in: pureJa, reported: "Japanese")))
        let pureJaLongKanji = "東京大学医学部附属病院に行きました。"
        XCTAssertTrue(LanguageDetection.isPurelyLanguage("Japanese", detected: "Japanese", text: pureJaLongKanji, names: LanguageDetection.names(in: pureJaLongKanji, reported: "Japanese")))

        // Unpunctuated same-script Latin code-switching must NOT be misclassified as purely English.
        let enEs = "I think maybe podemos hacerlo mañana"
        let enEsNames = LanguageDetection.names(in: enEs, reported: "English")
        XCTAssertTrue(enEsNames.contains("English"))
        XCTAssertTrue(enEsNames.contains("Spanish"))
        XCTAssertFalse(LanguageDetection.isPurelyLanguage("English", detected: "English", text: enEs, names: enEsNames))
        XCTAssertFalse(LanguageDetection.isPurelyLanguage("English", detected: "English", text: enEs, names: ["English"]))

        // Comma-separated same-script Latin switch must be detected.
        let enFr = "Wait a second, c'est vraiment trop cher"
        let enFrNames = LanguageDetection.names(in: enFr, reported: "English")
        XCTAssertTrue(enFrNames.contains("French"))
        XCTAssertFalse(LanguageDetection.isPurelyLanguage("English", detected: "English", text: enFr, names: enFrNames))

        // Monolingual English with loanwords stays purely English.
        let monoEn = "The cafe serves croissants and espresso."
        XCTAssertTrue(LanguageDetection.isPurelyLanguage("English", detected: "English", text: monoEn, names: LanguageDetection.names(in: monoEn, reported: "English")))

        // Short utterances in skipLanguages ("Languages I understand") skip MT cleanly.
        XCTAssertTrue(LanguageDetection.canSkip(understood: ["English"], detected: "English", text: "Okay!", names: ["English"]))
        XCTAssertTrue(LanguageDetection.canSkip(understood: ["Japanese"], detected: "Japanese", text: "はい。", names: ["Japanese"]))
        XCTAssertFalse(LanguageDetection.canSkip(understood: ["Chinese"], detected: "English", text: "Yes.", names: ["English"]))
    }

    func testAdaptiveNoiseFloorAndVADPauseSplitting() {
        let sr = 16_000
        func tone(_ seconds: Double, amp: Float, freq: Float = 220) -> [Float] {
            let n = Int(seconds * Double(sr))
            return (0..<n).map { amp * sin(2 * Float.pi * freq * Float($0) / Float(sr)) }
        }
        func noise(_ seconds: Double, amp: Float) -> [Float] {
            let n = Int(seconds * Double(sr))
            return (0..<n).map { amp * sin(Float($0) * 1.2345) * cos(Float($0) * 0.317) }
        }

        // 1. Clean audio with 350 ms silence splits accurately via Pass 1.
        let clean = tone(1.0, amp: 0.14) + [Float](repeating: 0, count: Int(0.35 * Double(sr))) + tone(1.0, amp: 0.14)
        let cleanCuts = SpeechTranscription.findPauseCuts(pcm: clean)
        XCTAssertEqual(cleanCuts.count, 2)
        XCTAssertGreaterThan(cleanCuts[1], sr)
        XCTAssertLessThan(cleanCuts[1], Int(1.35 * Double(sr)))

        // 2. Noisy audio (rms ~0.005 > 0.002) with 350 ms pause splits accurately via Pass 3 (adaptive noise floor).
        let noisyFloor = noise(2.35, amp: 0.01)
        let noisySpeech = zip(clean, noisyFloor).map(+)
        let adaptiveCuts = SpeechTranscription.findPauseCuts(pcm: noisySpeech)
        XCTAssertEqual(adaptiveCuts.count, 2)
        XCTAssertGreaterThan(adaptiveCuts[1], Int(0.98 * Double(sr)))
        XCTAssertLessThan(adaptiveCuts[1], Int(1.37 * Double(sr)))

        // 3. Growing draft stability: appending more speech after the pause preserves the exact cut point.
        let grown = noisySpeech + tone(0.8, amp: 0.14, freq: 310)
        let grownCuts = SpeechTranscription.findPauseCuts(pcm: grown)
        XCTAssertEqual(grownCuts.count, 2)
        XCTAssertEqual(grownCuts[1], adaptiveCuts[1])

        // 4. Heavy background noise (rms ~0.04) where RMS contrast is too small still splits cleanly via Pass 2 (Silero VAD).
        let heavyNoise = noise(2.35, amp: 0.08)
        let heavyMix = zip(clean, heavyNoise).map(+)
        let vadSpans = [(start: 0, end: sr + 480), (start: Int(1.35 * Double(sr)) - 480, end: heavyMix.count)]
        let vadCuts = SpeechTranscription.findPauseCuts(pcm: heavyMix, vadSpans: vadSpans)
        XCTAssertEqual(vadCuts.count, 2)
        XCTAssertGreaterThan(vadCuts[1], Int(0.95 * Double(sr)))
        XCTAssertLessThan(vadCuts[1], Int(1.40 * Double(sr)))

        // 5. Continuous speech without pauses must NOT be split.
        let continuous = tone(2.5, amp: 0.12)
        XCTAssertEqual(SpeechTranscription.findPauseCuts(pcm: continuous), [0])
    }
}
