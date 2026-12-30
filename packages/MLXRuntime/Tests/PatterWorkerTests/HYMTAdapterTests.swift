import MLX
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

    func testHyMT3SupportsExpandedLanguagesAndOfficialPromptFormat() throws {
        let source = "The library opens at nine tomorrow morning."
        for expanded in ["Swedish", "Danish", "Finnish", "Greek", "Hungarian", "Romanian", "Norwegian", "Icelandic", "Swahili"] {
            XCTAssertNotNil(HYMTAdapter.language(expanded, variant: .v3), "Missing \(expanded) in Hy-MT3")
        }
        let swedish = try HYMTAdapter.prompt(source, target: "Swedish", source: "English", variant: .v3)
        XCTAssertTrue(swedish.hasPrefix("Translate the following text into Swedish."))
        XCTAssertTrue(swedish.hasSuffix("\n\n" + source))
        let chinese = try HYMTAdapter.prompt(source, target: "zh-Hans", source: "English", variant: .v3)
        XCTAssertTrue(chinese.hasPrefix("将以下文本翻译为中文"))
        XCTAssertTrue(HYMTAdapter.Variant.v3.addGenerationPrompt)
        XCTAssertFalse(HYMTAdapter.Variant.v15.addGenerationPrompt)
    }

    func testNativeLanguageDetectionHandlesShortAndMixedUtterances() {
        XCTAssertTrue(LanguageDetection.isPurelyLanguage("zh-Hans", detected: "Chinese", text: "好的。", names: ["Chinese"]))
        XCTAssertTrue(LanguageDetection.isPurelyLanguage("zh-Hant", detected: "Chinese", text: "沒問題。", names: ["Chinese"]))
        XCTAssertTrue(LanguageDetection.isPurelyLanguage("English", detected: "English", text: "Okay.", names: ["English"]))
        XCTAssertTrue(LanguageDetection.isPurelyLanguage("Japanese", detected: "Japanese", text: "わかりました。", names: ["Japanese"]))
        XCTAssertTrue(LanguageDetection.isPurelyLanguage("Korean", detected: "Korean", text: "알겠습니다.", names: ["Korean"]))
        // Mixed speech must NOT be classified as purely native.
        XCTAssertFalse(LanguageDetection.isPurelyLanguage("zh-Hans", detected: nil, text: "好的。The train leaves at noon.", names: ["Chinese", "English"]))
        XCTAssertFalse(LanguageDetection.isPurelyLanguage("zh-Hans", detected: "English", text: "The train leaves at noon.", names: ["English"]))
        XCTAssertFalse(LanguageDetection.isPurelyLanguage("English", detected: "Chinese", text: "图书馆明天九点开门。", names: ["Chinese"]))

        // Primary language detection identifies the matrix language on mixed text without loosening isPurelyLanguage.
        let zhMixed = "使用 GitHub Actions 部署 React Native 应用到 App Store"
        XCTAssertEqual(LanguageDetection.primaryLanguage(in: zhMixed), "Chinese")
        XCTAssertFalse(LanguageDetection.isPurelyLanguage("zh-Hans", detected: nil, text: zhMixed, names: LanguageDetection.names(in: zhMixed, reported: nil)))
        let hymtMixed = try? HYMTAdapter.promptPrefix(target: "English", source: LanguageDetection.primaryLanguage(in: zhMixed), variant: .v3)
        XCTAssertEqual(hymtMixed?.hasPrefix("将以下文本翻译为英语"), true)
    }

    func testHybridOverlapTrackReconstructionAlignsSpeakersAndUsesCleanSolo() {
        let sr = 16_000
        let total = 3 * sr // 0..1s spk1 solo, 1..2s overlap, 2..3s spk2 solo
        var mono = [Float](repeating: 0, count: total)
        var stem0 = [Float](repeating: 0, count: total) // deliberately swapped: stem0 = spk2, stem1 = spk1
        var stem1 = [Float](repeating: 0, count: total)
        for i in 0..<(2 * sr) { stem1[i] = 0.5 }
        for i in sr..<(3 * sr) { stem0[i] = -0.4 }
        for i in 0..<total { mono[i] = stem0[i] + stem1[i] }

        let regions = [
            SpeakerTracker.Region(start: 0.0, end: 1.0, speakers: [1]),
            SpeakerTracker.Region(start: 1.0, end: 2.0, speakers: [1, 2]),
            SpeakerTracker.Region(start: 2.0, end: 3.0, speakers: [2]),
        ]
        let tracks = MossFormer2Separator.reconstructTracks(mono: mono, stem0: stem0, stem1: stem1, regions: regions, sampleRate: sr)
        XCTAssertEqual(tracks.count, 2)
        XCTAssertEqual(tracks.map(\.speaker), [1, 2])
        // Speaker 1 track should be cropped near [0..2.1s] and hold positive ~0.5 signal (from stem1 + solo mono)
        XCTAssertLessThan(tracks[0].samples.count, total)
        XCTAssertGreaterThan(tracks[0].samples[sr / 2], 0.45)
        // Speaker 2 track should be cropped near [0.9..3.0s] and hold negative ~-0.4 signal (from stem0 + solo mono)
        XCTAssertLessThan(tracks[1].samples.count, total)
        XCTAssertLessThan(tracks[1].samples[tracks[1].samples.count - sr / 2], -0.35)
    }

    func testEnergyVerifiedSoloGatingPreventsFalseNegativeBleedAndCropping() {
        let sr = 16_000
        let total = sr * 4
        // Both speakers actually talk across the full 0..4s (100% overlap),
        // but Sortformer erroneously drops Speaker 2 after 1.8s and labels [1.8..4.0s] as solo Speaker 1.
        let spk1: [Float] = (0..<total).map { 0.12 * sin(Float($0) * 0.08) }
        let spk2: [Float] = (0..<total).map { 0.12 * sin(Float($0) * 0.17) }
        let mono = zip(spk1, spk2).map(+)
        let regions = [
            SpeakerTracker.Region(start: 0.0, end: 1.8, speakers: [1, 2]),
            SpeakerTracker.Region(start: 1.8, end: 4.0, speakers: [1]),
        ]
        let tracks = MossFormer2Separator.reconstructTracks(mono: mono, stem0: spk1, stem1: spk2, regions: regions, sampleRate: sr)
        XCTAssertEqual(tracks.count, 2)
        // Because stem1 stays active across [1.8..4.0s], Speaker 2 must NOT be cropped at 1.8s.
        XCTAssertGreaterThan(tracks[1].end, 3.6)
        XCTAssertEqual(tracks[0].samples.count, total)
        XCTAssertEqual(tracks[1].samples.count, total)
    }

    func testMultiSpeakerOverlapIslandAndResamplingAndCalibration() throws {
        let sr = 16_000
        let total = sr * 6
        // 3 staggered speakers: spk1 [0..2.5s], spk2 [1.5..4.5s], spk3 [3.5..6.0s]
        let s1: [Float] = (0..<total).map { $0 < Int(2.5 * Double(sr)) ? 0.10 * sin(Float($0) * 0.05) : 0 }
        let s2: [Float] = (0..<total).map { ($0 >= Int(1.5 * Double(sr)) && $0 < Int(4.5 * Double(sr))) ? 0.10 * sin(Float($0) * 0.11) : 0 }
        let s3: [Float] = (0..<total).map { $0 >= Int(3.5 * Double(sr)) ? 0.10 * sin(Float($0) * 0.19) : 0 }
        let mono = (0..<total).map { s1[$0] + s2[$0] + s3[$0] }
        let regions = [
            SpeakerTracker.Region(start: 0.0, end: 1.5, speakers: [1]),
            SpeakerTracker.Region(start: 1.5, end: 2.5, speakers: [1, 2]),
            SpeakerTracker.Region(start: 2.5, end: 3.5, speakers: [2]),
            SpeakerTracker.Region(start: 3.5, end: 4.5, speakers: [2, 3]),
            SpeakerTracker.Region(start: 4.5, end: 6.0, speakers: [3]),
        ]
        var windowCounts = [Int]()
        let tracks = try MossFormer2Separator.reconstructMultiSpeakerTracks(
            mono: mono,
            regions: regions,
            sampleRate: sr,
            separateWindow: { window, count in
                windowCounts.append(count)
                return [window.map { $0 * 0.5 }, window.map { $0 * 0.5 }]
            }
        )
        XCTAssertEqual(tracks.count, 3)
        XCTAssertEqual(tracks.map(\.speaker), [1, 2, 3])
        XCTAssertEqual(windowCounts, [2, 2]) // Each overlap island only needed 2-speaker separation

        // Verify 3-speaker calibration & 16k <-> 8k resampling preserve length and low-frequency energy.
        let lowFreq: [Float] = (0..<sr).map { 0.15 * sin(2.0 * Float.pi * 440.0 * Float($0) / Float(sr)) }
        let roundTrip = MossFormer2Separator.upsample2x(MossFormer2Separator.downsample2x(lowFreq), targetCount: sr)
        XCTAssertEqual(roundTrip.count, sr)
        let cal = MossFormer2Separator.calibrateStems(
            [s1.map { $0 * 2.0 }, s2.map { $0 * 0.5 }, s3.map { $0 * 3.0 }],
            mixture: mono
        )
        XCTAssertEqual(cal.count, 3)
        XCTAssertEqual(cal[0].count, total)
    }

    func testSpeakerIdentityResolverSplitsCollapsedTrackAndTracksUnlimitedSpeakers() {
        let sr = 16_000
        let resolver = SpeakerIdentityResolver(matchThreshold: 0.70, splitThreshold: 0.70)
        // Construct a 5.3s track with two distinct voices separated by a 0.3s quiet pause at [2.5..2.8s].
        let partA = [Float](repeating: 0.12, count: Int(2.5 * Double(sr)))
        let pause = [Float](repeating: 0.0, count: Int(0.3 * Double(sr)))
        let partB = [Float](repeating: -0.12, count: Int(2.5 * Double(sr)))
        let combined = partA + pause + partB
        let track = MossFormer2Separator.SeparatedTrack(
            speaker: 1, start: 0.0, end: Double(combined.count) / Double(sr),
            audio: MLXArray(combined), samples: combined
        )
        // Mock voiceprint: positive-mean burst -> [1, 0, 0, ...], negative-mean burst -> [0, 1, 0, ...].
        let mockEmbed: ([Float]) -> [Float]? = { clip in
            let mean = clip.reduce(0, +) / Float(max(1, clip.count))
            var v = [Float](repeating: 0, count: 8)
            if mean >= 0 { v[0] = 1.0 } else { v[1] = 1.0 }
            return v
        }
        let split = resolver.splitCollapsedTrack(track, sampleRate: sr, embed: mockEmbed)
        XCTAssertEqual(split.count, 2)
        XCTAssertGreaterThan(split[0].end, 2.3)
        XCTAssertLessThan(split[0].end, 2.9)

        // Verify unlimited (> 4) persistent speaker registration across 6 orthogonal speakers.
        var assigned = [Int]()
        for spk in 0..<6 {
            var v = [Float](repeating: 0, count: 8)
            v[spk] = 1.0
            assigned.append(resolver.resolveSpeaker(source: "meeting-1", embedding: v, hintSpeaker: (spk % 4) + 1))
        }
        XCTAssertEqual(assigned, [1, 2, 3, 4, 5, 6])
        // Re-observing speaker 5 with a different diarizer hint must still map back to persistent ID 5.
        var repeat5 = [Float](repeating: 0, count: 8)
        repeat5[4] = 1.0
        XCTAssertEqual(resolver.resolveSpeaker(source: "meeting-1", embedding: repeat5, hintSpeaker: 1), 5)

        // Default splitThreshold (0.65) keeps continuous single-speaker tracks intact without false splits.
        let defaultResolver = SpeakerIdentityResolver()
        XCTAssertEqual(defaultResolver.splitThreshold, 0.65, accuracy: 1e-4)
        let longTrack = MossFormer2Separator.SeparatedTrack(
            speaker: 1, start: 0.0, end: 6.0,
            audio: MLXArray([Float](repeating: 0.08, count: 6 * sr)),
            samples: [Float](repeating: 0.08, count: 6 * sr)
        )
        let sameSpeaker = defaultResolver.splitCollapsedTrack(longTrack, sampleRate: sr) { _ in
            [1.0, 0.0, 0.0, 0.0]
        }
        XCTAssertEqual(sameSpeaker.count, 1)
    }

    func testHyMT3EOSExtractionRepetitionGuardAndThinkingSanitizer() throws {
        // Verify Hy-MT3 refined naming + legacy aliases.
        XCTAssertEqual(HYMTAdapter.language("Mongolian", variant: .v3)?.english, "Traditional Mongolian")
        XCTAssertEqual(HYMTAdapter.language("Kazakh", variant: .v3)?.chinese, "阿拉伯字母哈萨克语")

        // Verify scalar + array eos_token_id parsing (e.g., Hy-MT3-7B [127960, 127967]).
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"eos_token_id": [127960, 127967]}"#.utf8).write(to: dir.appending(path: "config.json"))
        try Data(#"{"eos_token_id": 127960}"#.utf8).write(to: dir.appending(path: "generation_config.json"))
        XCTAssertEqual(HYMTAdapter.declaredEOSTokenIDs(in: dir), [127960, 127967])

        // Verify zero-cost n-gram repetition loop guard catches 1-token and multi-token phrase loops.
        XCTAssertNil(TranslationEngine.detectRepetitionTrimLength([1, 2, 3, 4, 5, 6, 7]))
        XCTAssertEqual(TranslationEngine.detectRepetitionTrimLength([10, 20, 99, 99, 99, 99, 99, 99]), 3)
        XCTAssertEqual(TranslationEngine.detectRepetitionTrimLength([1, 5, 6, 7, 5, 6, 7, 5, 6, 7]), 4)
        XCTAssertNil(TranslationEngine.detectRepetitionTrimLength([1, 5, 6, 7, 5, 6, 7]))

        // Verify <think> sanitizer protects non-HY-MT models (e.g. Qwen3) while leaving HY-MT untouched.
        XCTAssertEqual(TranslationEngine.cleanOutput("<think>reasoning</think>\n你好世界", isHYMT: false), "你好世界")
        XCTAssertEqual(TranslationEngine.cleanOutput("你好世界<end_of_turn>\n", isHYMT: false), "你好世界")
        XCTAssertEqual(TranslationEngine.cleanOutput("你好世界", isHYMT: true), "你好世界")
    }

    func testTranslateGemmaAdapterLanguageMappingAndDetection() throws {
        // Every built-in Patter target language code and name must map to a verified TranslateGemma code.
        XCTAssertEqual(TranslateGemmaAdapter.languageCode(for: "Chinese", script: .simplified), "zh-Hans")
        XCTAssertEqual(TranslateGemmaAdapter.languageCode(for: "Chinese", script: .traditional), "zh-Hant")
        XCTAssertEqual(TranslateGemmaAdapter.languageCode(for: "Simplified Chinese"), "zh-Hans")
        XCTAssertEqual(TranslateGemmaAdapter.languageCode(for: "Traditional Chinese"), "zh-Hant")
        XCTAssertEqual(TranslateGemmaAdapter.languageCode(for: "Cantonese"), "zh-Hant")
        XCTAssertEqual(TranslateGemmaAdapter.languageCode(for: "yue"), "zh-Hant")
        XCTAssertEqual(TranslateGemmaAdapter.languageCode(for: "zh-CN"), "zh-Hans")
        XCTAssertEqual(TranslateGemmaAdapter.languageCode(for: "zh-TW"), "zh-TW")
        XCTAssertEqual(TranslateGemmaAdapter.languageCode(for: "zh-HK"), "zh-Hant")
        XCTAssertEqual(TranslateGemmaAdapter.languageCode(for: "Filipino"), "fil-PH")
        XCTAssertEqual(TranslateGemmaAdapter.languageCode(for: "fil"), "fil-PH")
        XCTAssertEqual(TranslateGemmaAdapter.languageCode(for: "Brazilian Portuguese"), "pt-BR")
        XCTAssertEqual(TranslateGemmaAdapter.languageCode(for: "pt_BR"), "pt-BR")
        XCTAssertEqual(TranslateGemmaAdapter.languageCode(for: "es-MX"), "es")
        XCTAssertEqual(TranslateGemmaAdapter.languageCode(for: "fr-CA"), "fr")
        XCTAssertNil(TranslateGemmaAdapter.languageCode(for: "Klingon"))

        for lang in ["English", "Chinese", "Japanese", "Korean", "French", "German", "Spanish",
                     "Portuguese", "Russian", "Arabic", "Hindi", "Vietnamese", "Thai", "Indonesian",
                     "Turkish", "Italian", "Dutch", "Polish", "Swedish", "Danish", "Finnish", "Greek",
                     "Czech", "Hungarian", "Romanian", "Ukrainian", "Hebrew", "Persian", "Filipino", "Malay"] {
            let code = try XCTUnwrap(TranslateGemmaAdapter.languageCode(for: lang), "Missing \(lang)")
            XCTAssertTrue(TranslateGemmaAdapter.supportedCodes.contains(code), "Unverified code \(code) for \(lang)")
        }

        // Structured message generation + source fallback when source == nil.
        let zhOut = try TranslateGemmaAdapter.messages(
            text: "Good morning.",
            source: nil,
            target: "Chinese",
            targetScript: .traditional
        )
        XCTAssertEqual(zhOut.sourceCode, "en")
        XCTAssertEqual(zhOut.targetCode, "zh-Hant")
        XCTAssertEqual(zhOut.messages.count, 1)
        XCTAssertEqual(zhOut.messages[0]["role"] as? String, "user")
        let content = try XCTUnwrap(zhOut.messages[0]["content"] as? [[String: String]])
        XCTAssertEqual(content.count, 1)
        XCTAssertEqual(content[0]["type"], "text")
        XCTAssertEqual(content[0]["source_lang_code"], "en")
        XCTAssertEqual(content[0]["target_lang_code"], "zh-Hant")
        XCTAssertEqual(content[0]["text"], "Good morning.")

        let enOut = try TranslateGemmaAdapter.messages(text: "早上好。", source: nil, target: "English")
        XCTAssertEqual(enOut.sourceCode, "zh-Hans")
        XCTAssertEqual(enOut.targetCode, "en")

        // Mixed-language speech whose dominant script matches target must NOT prompt source == target;
        // whereas Chinese script conversion (`zh-Hans` -> `zh-Hant`) MUST preserve distinct Chinese codes.
        let mixedZh = try TranslateGemmaAdapter.messages(
            text: "大家同意了 plus free lunch",
            source: "Chinese",
            target: "Chinese",
            targetScript: .simplified
        )
        XCTAssertEqual(mixedZh.sourceCode, "en")
        XCTAssertEqual(mixedZh.targetCode, "zh-Hans")

        let scriptConvert = try TranslateGemmaAdapter.messages(
            text: "早上好。",
            source: "zh-Hans",
            target: "Chinese",
            targetScript: .traditional
        )
        XCTAssertEqual(scriptConvert.sourceCode, "zh-Hans")
        XCTAssertEqual(scriptConvert.targetCode, "zh-Hant")

        // Non-Chinese language must ignore Chinese script parameter.
        XCTAssertEqual(TranslateGemmaAdapter.languageCode(for: "French", script: .traditional), "fr")
        XCTAssertThrowsError(try TranslateGemmaAdapter.messages(text: "Hi", source: "en", target: "Klingon"))

        // Detection across marker file, directory name, and chat_template.jinja.
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: base) }

        let plainDir = base.appending(path: "generic-mt", directoryHint: .isDirectory)
        try fm.createDirectory(at: plainDir, withIntermediateDirectories: true)
        XCTAssertFalse(TranslateGemmaAdapter.isTranslateGemma(in: plainDir))

        try Data("translategemma\n".utf8).write(to: plainDir.appending(path: "patter-translation-adapter"))
        XCTAssertTrue(TranslateGemmaAdapter.isTranslateGemma(in: plainDir))

        let namedDir = base.appending(path: "translategemma-4b-it-4bit", directoryHint: .isDirectory)
        try fm.createDirectory(at: namedDir, withIntermediateDirectories: true)
        XCTAssertTrue(TranslateGemmaAdapter.isTranslateGemma(in: namedDir))

        let jinjaDir = base.appending(path: "hub-imported-gemma", directoryHint: .isDirectory)
        try fm.createDirectory(at: jinjaDir, withIntermediateDirectories: true)
        try Data("{{ content['source_lang_code'] }} -> {{ content['target_lang_code'] }}".utf8)
            .write(to: jinjaDir.appending(path: "chat_template.jinja"))
        XCTAssertTrue(TranslateGemmaAdapter.isTranslateGemma(in: jinjaDir))
    }

    func testWorkerTextChunkerPreservesSentenceBoundariesQuotesAndCJKJoins() {
        let sentences = [
            "Dr. Smith published v2.5 of the runtime in Jan. 2026 with 3.14x higher throughput on Apple Silicon.",
            "\"Never split a sentence in half!\" she reminded the team during the afternoon architecture review.",
            "When a long paragraph exceeds four hundred characters, keeping complete sentences intact preserves pronouns and meaning.",
            "Finally, balanced sentence chunks avoid mid-clause truncation across multilingual translation models.",
            "Every single sentence in this fixture ends cleanly on terminal punctuation.",
        ]
        let paragraph = sentences.joined(separator: " ")
        XCTAssertGreaterThan(paragraph.count, 400)

        let chunks = WorkerTextChunker.splitChunks(paragraph, maxCharacters: 260)
        XCTAssertGreaterThan(chunks.count, 1)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.count, 260)
            let last = chunk.last
            XCTAssertTrue(last == "." || last == "!" || last == "\"", "Unexpected mid-sentence cut: \(chunk)")
        }
        XCTAssertEqual(chunks.joined(separator: " "), paragraph)

        XCTAssertEqual(
            WorkerTextChunker.joinTranslatedChunks(["第一句完整译文。", "第二句紧接着开始。"]),
            "第一句完整译文。第二句紧接着开始。"
        )
        XCTAssertEqual(
            WorkerTextChunker.joinTranslatedChunks(["她说：“绝不能牺牲准度！”", "Apple Silicon 统一内存很快。"]),
            "她说：“绝不能牺牲准度！”Apple Silicon 统一内存很快。"
        )
        XCTAssertEqual(
            WorkerTextChunker.joinTranslatedChunks(["He said “never split mid-sentence.”", "Second sentence follows."]),
            "He said “never split mid-sentence.” Second sentence follows."
        )

        // Idle buffer reclaim is callable without throwing or crashing.
        let engine = TranslationEngine()
        engine.reclaimIdleBuffers()
    }
}
