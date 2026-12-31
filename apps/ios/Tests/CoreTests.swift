import XCTest
import SwiftUI
import UIKit
import AVFoundation
import UniformTypeIdentifiers
@testable import Patter

final class CoreTests: XCTestCase {
    @MainActor func testJadeLabelsAndButtonFillsInBothAppearances() throws {
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            func luminance(_ color: UIColor) -> Double {
                var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
                let resolved = color.resolvedColor(with: traits)
                XCTAssertTrue(resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha))
                XCTAssertEqual(alpha, 1)
                func linear(_ value: Double) -> Double {
                    value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
                }
                return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
            }
            func contrast(_ a: UIColor, _ b: UIColor) -> Double {
                let a = luminance(a), b = luminance(b)
                return (max(a, b) + 0.05) / (min(a, b) + 0.05)
            }
            XCTAssertGreaterThanOrEqual(contrast(UIColor(.jade), .white), 4.5)
            for surface in [Color.paper, .canvas] {
                XCTAssertGreaterThanOrEqual(contrast(UIColor(.jadeText), UIColor(surface)), 4.5)
            }
        }
    }

    func testProfilesAndLanguages() throws {
        var pair = LanguagePair()
        XCTAssertEqual(pair, LanguagePair(from: .chinese, to: .japanese))
        pair.select(.japanese, source: true)
        XCTAssertEqual(pair, LanguagePair().reversed)
        pair.select(.english, source: false)
        XCTAssertEqual(pair.from, .japanese)
        XCTAssertEqual(pair.to, .english)
        XCTAssertEqual(Language("tl"), Language("fil"))
        XCTAssertEqual(Set(Language.all).count, Language.all.count)
        for code in ["ja","en","ko","bo","gu","kk","km","mn","mr","my","te","ug","yue","zh-Hant"] {
            XCTAssertTrue(Language.all.contains(Language(code)))
        }
        XCTAssertEqual(Language.japanese.speechID, "ja-JP")
        XCTAssertTrue(Language.japanese.matches("Japanese"))
        XCTAssertTrue(Language.japanese.matches("日本"))
    }

    func testLookupAndReviewAreLanguageScoped() async throws {
        try await MainActor.run {
            let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appending(path: "Words.json")
            let book = VocabularyStore(file: file)
            let pair = LanguagePair(from: .english, to: .chinese)
            var row = Word(pair: pair, term: "  Station ", meaning: "车站", context: "Which station?", note: "main")
            try book.save(row)
            XCTAssertEqual(book.existing("station", pair: pair)?.id, row.id)
            XCTAssertNil(book.existing("station", pair: pair.reversed))
            XCTAssertThrowsError(try book.save(Word(pair: pair, term: "STATION", meaning: "车站")))
            let now = Date(timeIntervalSince1970: 123456789)
            row.review(remembered: true, now: now)
            XCTAssertGreaterThan(row.due, now)
            XCTAssertEqual(row.repetitions, 1)
            row.review(remembered: false, now: now)
            XCTAssertEqual(row.due, now.addingTimeInterval(600))
            XCTAssertEqual(row.repetitions, 0)
            try book.save(row)
            let loaded = VocabularyStore(file: file)
            XCTAssertEqual(loaded.words.count, 1)
            XCTAssertEqual(loaded.words.first?.term, "Station")
            XCTAssertTrue(loaded.words[0].matches("main"))
            let draft = loaded.draft(row, for: "platform", pair: pair)
            XCTAssertNotEqual(draft.id, row.id)
            XCTAssertEqual(draft.note, "")
            XCTAssertEqual(draft.due, .distantPast)
            XCTAssertEqual(loaded.draft(row, for: "station", pair: pair).id, row.id)
            XCTAssertNotEqual(loaded.draft(row, for: "station", pair: pair.reversed).id, row.id)
            let csv = VocabularyStore.csv([Word(pair: pair, term: "=SUM(A1)", meaning: "a,b\"c")])
            XCTAssertTrue(csv.contains("'=SUM(A1)"))
            XCTAssertTrue(csv.contains("a,b\"\"c"))
            loaded.remove(row.id)
            XCTAssertTrue(VocabularyStore(file: file).words.isEmpty)
        }
    }

    func testHistoryKeepsFavoritesWhenRequested() async {
        await MainActor.run {
            let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appending(path: "History.json")
            let store = HistoryStore(file: url)
            let item = Entry(source: "你好", result: "こんにちは", pair: LanguagePair())
            store.record(item)
            store.record(item)
            XCTAssertEqual(store.entries.count, 1)
            store.toggle(item, keep: true)
            store.record(Entry(source: "你好", result: "另一个", pair: item.pair))
            store.clear(keepStars: true)
            XCTAssertEqual(HistoryStore(file: url).entries.count, 1)
            XCTAssertTrue(store.starred(item))
            store.toggle(item, keep: false)
            XCTAssertEqual(HistoryStore(file: url).entries.count, 0)
        }
    }

    func testTokensRetainFirstOccurrenceAndCompareRepeatedWords() {
        XCTAssertEqual(Word.tokens("Go, go now!", language: .english), ["Go", "now"])
        let result = SpeechComparison(reference: "Let me try, try again.", heard: "Let me try again", language: .english)
        XCTAssertEqual(result.skipped.map(Word.key), ["try"])
        XCTAssertEqual(SpeechComparison(reference: "Let's GO!", heard: "Let's go", language: .english).skipped, [])
    }

    func testYouTubeVideoIDsAreValidatedBeforeUseInPlayer() throws {
        for url in ["youtu.be/Abc_1d-23XY?t=1m7s", "https://www.youtube.com/watch?x=12&v=Abc_1d-23XY&t=67",
                    "https://m.youtube.com/shorts/Abc_1d-23XY?start=67",
                    "https://www.youtube-nocookie.com/embed/Abc_1d-23XY?t=67s"] {
            let video = try YouTubeVideo(url)
            XCTAssertEqual(video.id, "Abc_1d-23XY")
            XCTAssertEqual(video.start, 67)
            XCTAssertEqual(video.playbackURL(at: 12.75).absoluteString, "https://www.youtube.com/watch?v=Abc_1d-23XY&t=12s")
            XCTAssertEqual(video.playbackURL(at: 0), video.url)
            XCTAssertEqual(try YouTubeVideo(video.playbackURL(at: .nan).absoluteString).start, 67)
        }
        for url in ["https://youtube.com.invalid/watch?v=Abc_1d-23XY","https://www.youtube.com@evil.example/watch?v=Abc_1d-23XY",
                    "https://youtu.be/hello","https://youtu.be/It%27snotcode", "file:///path", "javascript:alert(1)"] {
            XCTAssertThrowsError(try YouTubeVideo(url))
        }
    }

    func testCaptionParserAndClock() throws {
        let input = "\u{feff}WEBVTT\r\n\r\n00:00.125 --> 00:02.475 align:start\r\n<b>Hello</b> &amp; goodbye!\r\n\r\n00:02.500 --> 00:05.000\r\nNext.\r\n"
        let lines = try CaptionFile.parse(input)
        XCTAssertEqual(lines, [.init(start: 0.125, end: 2.475, text: "Hello & goodbye!"), .init(start: 2.5, end: 5, text: "Next.")])
        let rows = lines.map { $0.entry(.init()) }
        XCTAssertEqual(CaptionFile.index(at: 0, in: rows), 0)
        XCTAssertEqual(CaptionFile.index(at: 2.5, in: rows), 1)
        XCTAssertEqual(CaptionFile.index(at: 90, in: rows), 1)
        XCTAssertNil(CaptionFile.index(at: 0, in: []))
        for type in [TranscriptFormat.vtt, .srt] { XCTAssertEqual(try CaptionFile.parse(type.subtitle(rows)), lines) }
        XCTAssertThrowsError(try CaptionFile.parse("Just text"))
        XCTAssertThrowsError(try CaptionFile.parse("00:08 --> 00:07\nOut of order"))
        XCTAssertThrowsError(try CaptionFile.parse("00:93 Bad timing\n"))
    }

    func testSubtitleTypesOpenAndExport() throws {
        let documents = try XCTUnwrap(Bundle.main.infoDictionary?["CFBundleDocumentTypes"] as? [[String: Any]])
        let supported = documents.flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }
        for type in [TranscriptFormat.srt, .vtt] {
            let content = type.contentType
            XCTAssertTrue(content.isDeclared)
            XCTAssertTrue(content.conforms(to: .text))
            XCTAssertTrue(supported.contains(content.identifier), content.identifier)
            XCTAssertEqual(content.preferredFilenameExtension, type.rawValue)
        }
    }

    func testCopiedTranscriptAndOverlappingCaptions() throws {
        let values = try CaptionFile.parse("0:01\nHello!\n0:02 And welcome.\n[00:03] It's great to see you.\n1:02:15\nThanks.")
        XCTAssertEqual(values.map(\.start), [1, 2, 3, 3735])
        XCTAssertEqual(values[0].end, 2)
        XCTAssertEqual(values[2].text, "It's great to see you.")
        let repeats = try CaptionFile.parse("1\n00:00:00,500 --> 00:00:03,000\nSame.\n\n2\n00:00:02,500 --> 00:00:06,000\nSame.")
        XCTAssertEqual(repeats, [Cue(start: 0.5, end: 6, text: "Same.")])
    }

    func testRollingWordTimedSubtitlesKeepEachSpokenLineOnce() throws {
        let captions = """
        WEBVTT

        00:00:01.000 --> 00:00:02.000 align:start position:0%
        This<00:00:01.400><c> morning.</c>

        00:00:02.000 --> 00:00:02.010 align:start position:0%
        This morning.

        00:00:02.010 --> 00:00:04.000 align:start position:0%
        This morning.
        Is<00:00:02.520><c> it</c><00:00:02.900><c> open?</c>

        00:00:04.000 --> 00:00:05.000
        Is it open?

        00:00:05.000 --> 00:00:06.000
        Is it open?
        Yes.
        """
        let cues = try CaptionFile.parse(captions)
        XCTAssertEqual(cues.map(\.text), ["This morning.", "Is it open?", "Is it open?", "Is it open?\nYes."])
        XCTAssertEqual(cues.map(\.start), [1, 2.01, 4, 5])
        XCTAssertEqual(cues.map(\.end), [2.01, 4, 5, 6])
        XCTAssertEqual(try CaptionFile.parse("0:00 Ready?\n0:02 Ready?").map(\.start), [0, 2])
    }

    func testWindowsCueNumbersAndNotesAreNotTranslated() throws {
        let srt = "1\r\n00:00:01,200 --> 00:00:02,400\r\nFirst\r\nline.\r\n\r\n2\r\n00:00:02,400 --> 00:00:03,000\r\nSecond."
        XCTAssertEqual(try CaptionFile.parse(srt).map(\.text), ["First\nline.", "Second."])
        let vtt = "WEBVTT\r\n\r\nNOTE for the editor\r\n0:11 ignore this\r\n\r\ncue-a\r\n00:00.000 --> 00:02.000\r\n<v A>First.\r\n\r\ncue-b\r\n00:02.000 --> 00:03.000\r\nEnd."
        XCTAssertEqual(try CaptionFile.parse(vtt).map(\.text), ["First.", "End."])
    }

    @MainActor func testCameraRotationsMirrorsAndTransparentClipboard() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let source = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 30), format: format).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 15, height: 15))
        }
        let pixels = try XCTUnwrap(source.cgImage)
        let cases: [(UIImage.Orientation, Int, Int)] = [
            (.up, 60, 0), (.upMirrored, 60, 1), (.down, 60, 3), (.downMirrored, 60, 2),
            (.right, 30, 1), (.left, 30, 2), (.leftMirrored, 30, 0), (.rightMirrored, 30, 3)
        ]
        for (orientation, width, darkCorner) in cases {
            let result = try await PhotoInput.upright(UIImage(cgImage: pixels, scale: 2, orientation: orientation))
            XCTAssertEqual(result.width, width)
            XCTAssertEqual(result.height, 90 - width)
            for corner in 0..<4 {
                let x = corner % 2 == 0 ? 3 : result.width - 4
                let y = corner < 2 ? 3 : result.height - 4
                let point = try XCTUnwrap(result.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
                let sample = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                                     bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(),
                                                     bitmapInfo: CGImageAlphaInfo.none.rawValue))
                sample.draw(point, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                let level = try XCTUnwrap(sample.data).load(as: UInt8.self)
                XCTAssertEqual(level, corner == darkCorner ? 0 : 255, "Orientation \(orientation.rawValue), corner \(corner)")
            }
        }
    }

    func testPhotoGeometryAndAmounts() throws {
        let vision = PhotoLine.vision(ScreenText(id: 1, text: "850", bounds: CGRect(x: 0.1, y: 0.6, width: 0.3, height: 0.1)))
        XCTAssertEqual(try XCTUnwrap(vision.bounds).minY, 0.3, accuracy: 0.00001)
        XCTAssertFalse(vision.needsTranslation)
        let size = CGSize(width: 1000, height: 500)
        let box = try XCTUnwrap(PhotoLine.provider(["text":"Menu","location":[100,100,300,100,300,250,100,250]], size: size))
        XCTAssertEqual(try XCTUnwrap(box.bounds).width, 0.2, accuracy: 0.00001)
        XCTAssertEqual(try XCTUnwrap(box.bounds).minY, 0.2, accuracy: 0.00001)
        let tilted = try XCTUnwrap(PhotoLine.provider(["text":"Exit","rotate_rect":[100,100,50,20,15]], size: size))
        XCTAssertEqual(tilted.degrees, 15)
        XCTAssertNil(PhotoLine.provider(["text":"Exit","location":[0,1]], size: size)?.bounds)
        XCTAssertNil(PhotoLine.provider(["text":"  "], size: size))
        XCTAssertTrue(box.needsTranslation)
    }

    func testReadingGroupsOnlyAdjacentPricesOnTheSameLine() {
        let name = PhotoLine(source: "醤油ラーメン", bounds: CGRect(x: 0.05, y: 0.2, width: 0.36, height: 0.08), result: "酱油拉面")
        let price = PhotoLine(source: "850 円", bounds: CGRect(x: 0.70, y: 0.207, width: 0.13, height: 0.08), result: "850 日元")
        let next = PhotoLine(source: "450 円", bounds: CGRect(x: 0.70, y: 0.4, width: 0.13, height: 0.08))
        let rows = PhotoLine.readingOrder([name, price, next])
        XCTAssertEqual(rows.map(\.id), [name.id, next.id])
        XCTAssertEqual(rows.first?.result, "酱油拉面    850 日元")
        XCTAssertEqual(PhotoLine.readingOrder([name, next]), [name, next])
        let other = PhotoLine(source: "Station", bounds: price.bounds)
        XCTAssertEqual(PhotoLine.readingOrder([name, other]), [name, other])
    }

    @MainActor func testCorrectMenuItemKeepsPriceAndPosition() throws {
        let image = UIGraphicsImageRenderer(size: .init(width: 40, height: 40)).image { _ in }
        let work = PhotoWorkspace(input: PhotoInput(image: try XCTUnwrap(image.cgImage)), pair: LanguagePair().reversed)
        let name = PhotoLine(source: "焼き餃子", bounds: CGRect(x: 0, y: 0.3, width: 0.4, height: 0.1), result: "烤饺子")
        let price = PhotoLine(source: "450円", bounds: CGRect(x: 0.6, y: 0.3, width: 0.2, height: 0.1), result: "450日元")
        work.lines = [name, price]
        let edit = try XCTUnwrap(work.correction(for: XCTUnwrap(work.readingLines.first)))
        XCTAssertTrue(edit.separatePrice)
        XCTAssertFalse(edit.apply("", "煎饺"))
        XCTAssertFalse(edit.apply(name.source, " "))
        XCTAssertTrue(edit.apply(name.source, " 煎饺 "))
        XCTAssertEqual(work.lines[0].bounds, name.bounds)
        XCTAssertEqual(work.lines[1], price)
        XCTAssertEqual(work.translated, "煎饺    450日元")
        XCTAssertFalse(edit.apply(name.source, "Stale update"))
        let priceEdit = try XCTUnwrap(work.correction(for: price))
        work.lines = []
        XCTAssertFalse(priceEdit.apply("460円", "460日元"))
    }

    func testRustDraftFinalAndTwoUtterances() throws {
        let core = try SpeechSegments(drafts: true)
        let voiced = [Float](repeating: 0.09, count: 16000)
        let silent = [Float](repeating: 0, count: 8000)
        let prefixes = try core.accept(voiced)
        XCTAssertGreaterThanOrEqual(prefixes.count, 2)
        let first = try XCTUnwrap(prefixes.first)
        XCTAssertTrue(first.draft)
        XCTAssertEqual(first.end, 0.4, accuracy: 0.02)
        let final = try XCTUnwrap(core.accept(silent).first { !$0.draft })
        XCTAssertEqual(first.id, final.id)
        XCTAssertGreaterThan(final.end, first.end)
        _ = try core.accept(voiced)
        let next = try XCTUnwrap(core.finish().first)
        XCTAssertFalse(next.draft)
        XCTAssertGreaterThan(next.id, final.id)
        var queue = SpeechBacklog()
        for part in prefixes { try queue.offer(part) }
        try queue.offer(final)
        try queue.offer(first)
        try queue.offer(next)
        XCTAssertFalse(queue.isCurrent(first))
        XCTAssertEqual(queue.next()?.id, final.id)
        XCTAssertEqual(queue.next()?.id, next.id)
        XCTAssertNil(queue.next())
    }

    func testSilenceAndSampleClockOffset() throws {
        let core = try SpeechSegments(drafts: false)
        XCTAssertTrue(try core.accept([Float](repeating: 0, count: 120000)).isEmpty)
        _ = try core.accept([Float](repeating: 0.15, count: 3200), at: 160000)
        let item = try XCTUnwrap(core.finish().first)
        XCTAssertEqual(item.start, 10, accuracy: 0.001)
        XCTAssertEqual(item.end, 10.2, accuracy: 0.001)
    }

    func testSharedResamplerForMicInput() throws {
        let converter = InputResampler()
        var frames = [Float]()
        for i in 0..<10 {
            let sample = [Float](repeating: 0.12, count: 4800)
            let (position, output) = try converter.resample(sample, start: UInt64(i * 4800), rate: 48000)
            XCTAssertEqual(Int(position), frames.count)
            frames.append(contentsOf: output)
        }
        XCTAssertEqual(Double(frames.count), 16_000, accuracy: 1)
        XCTAssertTrue(frames.allSatisfy(\.isFinite))
    }

    func testMacInvitationQRCodeScansAsTheSameLink() throws {
        let value = String(repeating: "b", count: 64)
        let link = "patter-pair://studio.local:2310?pin=\(value)&code=\(String(repeating: "1", count: 64))"
        XCTAssertEqual(TransferCode.fingerprint(in: link), Array(repeating: "bbbbbbbb", count: 8).joined(separator: " "))
        XCTAssertNil(TransferCode.fingerprint(in: "patter-pair://studio.local?code=\(value)"))
        let code = try XCTUnwrap(TransferCode.image(for: link))
        let scale: CGFloat = 6
        let side = CGFloat(code.width) * scale
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side + 64, height: side + 64), format: format)
        let picture = renderer.image { image in
            UIColor.white.setFill()
            image.fill(CGRect(x: 0, y: 0, width: side + 64, height: side + 64))
            image.cgContext.interpolationQuality = .none
            UIImage(cgImage: code).draw(in: CGRect(x: 32, y: 32, width: side, height: side))
        }
        XCTAssertEqual(try CodePhoto.read(XCTUnwrap(picture.cgImage)), link)
        XCTAssertNil(TransferCode.image(for: String(repeating: "x", count: 3_000)))
    }

    func testPairingAndCredentialOrigins() throws {
        let value = String(repeating: "f", count: 64)
        let url = "patter-pair://studio.local:2310?code=\(value)&pin=\(value)"
        let (profile, _) = try PairedMac.invitation(url)
        XCTAssertEqual(profile.baseURL.absoluteString, "https://studio.local:2310/v1")
        XCTAssertThrowsError(try PairedMac.invitation("patter-pair://studio?pin=0&code=0"))
        XCTAssertThrowsError(try RemoteProfile.address("http://example.com"))
        XCTAssertThrowsError(try RemoteProfile.address("https://username@example.com/v1"))
        var settings = Connection(endpoint: "https://example.org/v1", model: "a", key: "test-only")
        settings.editAddress("https://example.org/compatible/v1")
        XCTAssertFalse(settings.key.isEmpty)
        settings.editAddress("https://example.org:444/v1")
        XCTAssertTrue(settings.key.isEmpty)
    }

    func testFormatsAndErrorBoundaries() throws {
        let data = Data("example".utf8)
        for kind in ServiceFormat.allCases {
            let (route, fields) = ModelService.payload(kind, model: "fixture", prompt: "hello", image: data, gemma: nil, stream: true)
            XCTAssertFalse(route.isEmpty)
            XCTAssertEqual(fields["model"] as? String, "fixture")
            XCTAssertTrue(JSONSerialization.isValidJSONObject(fields))
        }
        XCTAssertEqual(try ModelService.decode(["choices":[["message":["content":"hi"]]]]), "hi")
        XCTAssertThrowsError(try ModelService.decode(["choices":[["finish_reason":"length","message":["content":"no"]]]]))
        XCTAssertEqual(ModelService.clean("<think>do not show</think>Translation"), "Translation")
        XCTAssertEqual(ModelService.clean("<think>not yet"), "")
    }

    func testEncryptedArchiveAndUntrustedInputs() throws {
        var prefs = Preferences()
        prefs.general = Connection(endpoint: "https://example.org/v1", model: "test-one", key: "test-only")
        prefs.mac = PairedMac(profile: RemoteProfile(name: "local", baseURL: URL(string: "https://studio.local/v1")!),
                              token: "never-share-this-fixture")
        prefs.text = .mac
        prefs.saveHistory = true
        prefs.speech = .senseVoice
        prefs.ocr = .paddle
        prefs.vision = .custom
        prefs.youTube = YouTubeConnection(key: "yt-local-fixture")
        let unwrapped = try SettingsArchive.encode(prefs)
        XCTAssertFalse(String(decoding: unwrapped, as: UTF8.self).contains("yt-local-fixture"))
        XCTAssertNil(try SettingsArchive.decode(unwrapped, current: Preferences()).preferences.youTube)
        XCTAssertEqual(try SettingsArchive.decode(unwrapped, current: prefs).preferences.youTube, prefs.youTube)
        XCTAssertFalse(String(decoding: unwrapped, as: UTF8.self).contains("never-share-this-fixture"))
        let version = "1234密码"
        let encrypted = try SettingsArchive.seal(prefs, password: version)
        XCTAssertFalse(encrypted.contains("test-only"))
        XCTAssertNotEqual(encrypted, try SettingsArchive.seal(prefs, password: version))
        XCTAssertThrowsError(try SettingsArchive.open(encrypted, password: "wrong", current: Preferences()))
        XCTAssertThrowsError(try SettingsArchive.open(String(encrypted.dropLast(4)) + "AAAA", password: version, current: Preferences()))
        let loaded = try SettingsArchive.open(" tabitomo-config:\n" + encrypted, password: version, current: Preferences())
        XCTAssertNil(loaded.preferences.mac)
        XCTAssertFalse(loaded.preferences.saveHistory)
        XCTAssertEqual(loaded.preferences.text, .apple)
        XCTAssertEqual(loaded.preferences.general, prefs.general)
        XCTAssertEqual(loaded.preferences.speech, .senseVoice)
        XCTAssertThrowsError(try SettingsArchive.decode(Data(#"{"version":99,"config":{}}"#.utf8), current: prefs))
        XCTAssertThrowsError(try SettingsArchive.decode(Data(#"{"generalAI":{"endpoint":"http://server.invalid","apiKey":"abc"}}"#.utf8), current: prefs))
    }
}
