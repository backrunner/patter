import XCTest
import AVFoundation
import UIKit
import Vision
import ImageIO
import UniformTypeIdentifiers
import WebKit
@testable import Patter

private func artifacts() throws -> URL {
    #if targetEnvironment(simulator)
    let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let directory = base.appending(path: ".build/patter-ios")
    guard FileManager.default.fileExists(atPath: directory.appending(path: "fixtures/question.mp4").path) else {
        throw XCTSkip("Run scripts/ios-fixtures for media tests.")
    }
    return directory
    #else
    throw XCTSkip("Host-side fixtures are only available in the simulator.")
    #endif
}

final class IntegrationTests: XCTestCase {
    func testWebAndNativeArchive() throws {
        let folder = try artifacts().appending(path: "fixtures")
        let url = folder.appending(path: "tabitomo.ttconfig")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("Sibling Tabitomo fixture not available.") }
        let password = "Public 测试 🎧 v1"
        let read = try SettingsArchive.open(LocalData.text(at: url), password: password, current: Preferences())
        XCTAssertEqual(read.preferences.general.host, "example.org")
        XCTAssertEqual(read.preferences.general.model, "patter-qa-test")
        XCTAssertEqual(read.preferences.speech, .senseVoice)
        XCTAssertEqual(read.preferences.ocr, .paddle)
        // Export ONLY a new test profile. Do not write actual settings to the fixture directory.
        var next = Preferences()
        next.general = Connection(endpoint: "https://example.org/v1", model: "native-qa-test")
        next.text = .general
        next.speech = .whisper
        next.ocr = .paddle
        let sealed = try SettingsArchive.seal(next, password: password)
        try sealed.write(to: folder.appending(path: "patter.ttconfig"), atomically: true, encoding: .utf8)
        let qr = try QRImage("tabitomo-config:" + sealed)
        XCTAssertGreaterThan(qr.image.width, 60)
    }

    func testOnDeviceVisionAndImageEncoding() async throws {
        let folder = try artifacts().appending(path: "fixtures")
        let image = try await TranslationImage.file(folder.appending(path: "menu.png")).decode()
        let jpeg = try await ImageReader.jpeg(image)
        XCTAssertLessThanOrEqual(jpeg.size.width, 1920)
        let result = try await ScreenReader.recognize(image, preferredLanguage: "ja-JP")
        let text = result.map(\.text).joined(separator: " ")
        XCTAssertTrue(text.contains("850"), text)
        XCTAssertTrue(text.contains("450"), text)
        XCTAssertTrue(text.contains("出口"), text)
        let photo = result.map(PhotoLine.vision)
        XCTAssertTrue(photo.allSatisfy { ($0.bounds?.minY ?? -1) >= 0 && ($0.bounds?.maxY ?? 2) <= 1.001 })
        let english = try await TranslationImage.file(folder.appending(path: "note.png")).decode()
        let sources = try await ScreenReader.recognize(english).map(\.text)
        XCTAssertEqual(sources.count, 2)
        XCTAssertTrue(sources.first?.contains("library") == true)
    }

    @MainActor func testOfflinePhotoAndTextInSimulatorWithoutLanguagePacks() async throws {
        let url = try artifacts().appending(path: "fixtures/library.png")
        let image = try await TranslationImage.file(url).decode()
        let engine = TranslationService(models: ModelLibrary())
        let pair = LanguagePair(from: Language("zh-Hant"), to: .chinese)
        let settings = Preferences()
        let reading = try await ImageReader.read(image, language: pair.from, prefs: settings, service: engine)
        let lines = reading.lines.map(\.source)
        let converted = try await engine.batch(lines, pair: pair, prefs: settings)
        XCTAssertTrue(lines.joined().contains("圖書館"), lines.joined())
        XCTAssertTrue(converted.joined().contains("图书馆"), converted.joined())
        let reverse = try await engine.perform("图书馆公告", pair: pair.reversed, using: settings)
        XCTAssertEqual(reverse, "圖書館公告")
    }

    @MainActor func testShareImageContainsTranslatedPixelsAndNoLocation() async throws {
        let url = try artifacts().appending(path: "fixtures/note.png")
        let image = try await TranslationImage.file(url).decode()
        let lines = try await ScreenReader.recognize(image, preferredLanguage: "en-US").map(PhotoLine.vision)
        var first = try XCTUnwrap(lines.first)
        first.result = "Old name"
        let work = PhotoWorkspace(input: PhotoInput(image: image), pair: .init())
        work.lines = [first]
        let edit = try XCTUnwrap(work.correction(for: first))
        XCTAssertTrue(edit.apply(first.source, "Central Station"))
        let bytes = try await TranslatedPhoto(image: image, lines: work.lines).png()
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.png.identifier)
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary as String])
        let output = try await TranslationImage.data(bytes).decode()
        XCTAssertEqual(image.width, output.width)
        XCTAssertEqual(image.height, output.height)
        let result = try await ScreenReader.recognize(output, preferredLanguage: "en-US")
        let recognized = result.map(\.text).joined(separator: " ").lowercased()
        XCTAssertTrue(recognized.contains("central station"), recognized)
        XCTAssertTrue(recognized.contains("train"), recognized)
        XCTAssertFalse(recognized.contains("library"), recognized)
    }

    @MainActor func testPhotoPickerReadsEveryPDFPageInOrder() async throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let pages = ["Platform number seven", "Please change trains"]
        try UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 500, height: 200)).writePDF(to: url) { context in
            for line in pages {
                context.beginPage()
                (line as NSString).draw(at: CGPoint(x: 42, y: 55),
                                       withAttributes: [.font: UIFont.systemFont(ofSize: 30), .foregroundColor: UIColor.black])
            }
        }
        let picker = PhotoPicker()
        picker.open(url)
        for _ in 0..<150 where picker.busy { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertNil(picker.problem)
        let first = try XCTUnwrap(picker.current)
        let document = try XCTUnwrap(first.document)
        XCTAssertEqual(document.count, pages.count)
        XCTAssertEqual(first.page, 0)
        let second = try await document.image(1)
        for (page, expected) in zip([first.image, second], pages) {
            let lines = try await ScreenReader.recognize(page, preferredLanguage: "en-US").map(\.text)
            XCTAssertTrue(lines.joined(separator: " ").contains(expected))
        }
    }

    @MainActor func testOfflineModelsManifest() throws {
        let store = ModelLibrary()
        XCTAssertNil(store.catalogError)
        XCTAssertEqual(Set(store.presets.map(\.id)), ["whisper-base", "sensevoice-small", "ppocr-v6-small", "asr", ModelLibrary.mt])
        for preset in store.presets {
            for asset in preset.files {
                if asset.url.scheme == "patter-bundle" {
                    let file = try XCTUnwrap(Bundle.main.resourceURL).appending(path: "ModelFiles/\(preset.id)/\(asset.path)")
                    try ModelTransfer.verify(file, asset: asset)
                } else {
                    XCTAssertEqual(asset.url.scheme, "https")
                    XCTAssertEqual(asset.url.host, "huggingface.co")
                    XCTAssertFalse(asset.url.path.contains("/main/"))
                }
            }
        }
    }

    @MainActor func testLocalOnnxRecognitionAndMoviePipeline() async throws {
        let root = try artifacts()
        let packs = root.appending(path: "models-check")
        let fixtures = root.appending(path: "fixtures")
        guard FileManager.default.fileExists(atPath: packs.appending(path: "whisper-base/base-encoder.int8.onnx").path) else {
            throw XCTSkip("Unpack optional public mobile model fixtures in .build/patter-ios/models-check.")
        }
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ModelLibrary(directory: dir)
        let service = TranslationService(models: store)
        var prefs = Preferences()
        let ids = ["ppocr-v6-small", "whisper-base", "sensevoice-small"]
        for id in ids {
            let pack = try XCTUnwrap(store.presets.first { $0.id == id })
            store.install(pack, folder: packs.appending(path: id))
            while store.progress[id] != nil { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertNil(store.failures[id], store.failures[id] ?? "")
            let directory = try store.location(id)
            if id == "ppocr-v6-small" {
                prefs.ocr = .paddle
                let image = try await TranslationImage.file(fixtures.appending(path: "note.png")).decode()
                let result = try await ImageReader.read(image, prefs: prefs, service: service)
                XCTAssertNil(result.note)
                let english = result.lines.map(\.source).joined(separator: " ")
                print("PP-OCR fixture:", english)
                XCTAssertTrue(english.lowercased().contains("library"))
                XCTAssertTrue(english.lowercased().contains("train"))
                XCTAssertTrue(result.lines.allSatisfy { $0.bounds != nil })
            } else {
                prefs.speech = id == "whisper-base" ? .whisper : .senseVoice
                let decoder = try await Recognizer.prepare(.english, prefs: prefs, service: service, file: true)
                var sentences = [String]()
                try await MediaAudio.process(MediaFile(fixtures.appending(path: "question.mp4"))) { piece, duration in
                    XCTAssertLessThanOrEqual(piece.end, duration + 0.1)
                    let segment = try await decoder.recognize(piece)
                    if let segment { sentences.append(segment) }
                }
                let transcript = sentences.joined(separator: " ")
                print("ASR fixture", id, transcript)
                XCTAssertTrue(transcript.localizedCaseInsensitiveContains("station"))
                XCTAssertTrue(transcript.localizedCaseInsensitiveContains("train"))
                if prefs.speech == .whisper {
                    try await verifyLive(fixtures, settings: prefs, service: service, translating: false)
                    let shadow = ShadowRecording(take: MediaFile(fixtures.appending(path: "question.wav")))
                    let target = Entry(source: "Excuse me, where is the nearest express train station?", result: "",
                                       pair: .init(from: .english, to: .chinese))
                    shadow.compare(target, app: StudyFixture(settings: prefs, service: service))
                    for _ in 0..<300 where shadow.state != .idle { try await Task.sleep(for: .milliseconds(100)) }
                    XCTAssertNil(shadow.problem)
                    let comparison = try XCTUnwrap(shadow.comparison)
                    XCTAssertTrue(comparison.heard.localizedCaseInsensitiveContains("station"))
                    XCTAssertTrue(comparison.skipped.contains("express"))
                    shadow.discard()
                    XCTAssertNil(shadow.comparison)
                    XCTAssertNil(shadow.file)
                }
            }
            await store.remove(pack)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        }
    }

    @MainActor func testLongTranscriptClockAndPauseAtAdjacentCues() throws {
        let session = StudySession()
        let backend = StudyFixture(settings: Preferences(), service: TranslationService(models: ModelLibrary()))
        let cues = (0..<20_000).map { i in Cue(start: Double(i), end: Double(i + 1), text: "Line \(i)") }
        session.paste(cues, app: backend, replace: true)
        session.cancel()
        defer { session.close() }
        session.player.receive(time: 19_999.2, playing: true)
        XCTAssertEqual(session.current?.source, "Line 19999")
        session.player.receive(time: 4.1, playing: true)
        XCTAssertEqual(session.index, 4)
        session.player.mode = .pause
        session.player.focus(try XCTUnwrap(session.current))
        session.player.receive(time: 5.01, playing: true)
        XCTAssertEqual(session.index, 4)
        XCTAssertTrue(session.player.pausedAfterLine)
        session.player.mode = .continuous
        session.player.receive(time: 5.2, playing: true)
        XCTAssertEqual(session.index, 5)
        session.player.receive(time: .nan, playing: false)
        XCTAssertEqual(session.index, 5)
    }

    @MainActor func testSubtitleCorrectionsKeepTimingForPracticeAndExport() throws {
        let study = StudySession()
        let backend = StudyFixture(settings: Preferences(), service: TranslationService(models: ModelLibrary()))
        study.paste(try CaptionFile.parse("0:02 An old statin.\n0:06 Second."), app: backend, replace: true)
        defer { study.close() }
        let first = try XCTUnwrap(study.current)
        XCTAssertNil(study.correction(for: first))
        study.cancel()
        let correction = try XCTUnwrap(study.correction(for: first))
        XCTAssertTrue(correction.apply("An old station.", "一座老车站。"))
        XCTAssertFalse(correction.apply("Stale", "Stale"))
        XCTAssertEqual(study.current?.id, first.id)
        XCTAssertEqual(study.current?.start, 2)
        XCTAssertEqual(study.current?.end, 6)
        XCTAssertEqual(study.rows[1].source, "Second.")
        XCTAssertTrue(TranscriptFormat.vtt.subtitle(study.rows).contains("一座老车站。"))
        let lesson = try SavedLesson(study, title: "Stations")
        let stale = try XCTUnwrap(study.current.flatMap { study.correction(for: $0) })
        study.close()
        XCTAssertFalse(stale.apply("Other", "Other"))
        try study.restore(lesson)
        XCTAssertEqual(study.current?.source, "An old station.")
        XCTAssertEqual(study.current?.result, "一座老车站。")
    }

    @MainActor func testPracticeArchiveRestoresSelectedLineWithoutNetworkOrMedia() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = LessonArchive(directory: folder)
        let session = StudySession()
        defer { session.close() }
        let backend = StudyFixture(settings: Preferences(), service: TranslationService(models: ModelLibrary()))
        let cues = try CaptionFile.parse("0:00 First line.\n0:06.450 Second line.")
        session.player.use(try YouTubeVideo("https://youtu.be/jNQXAC9IVRw?si=unwanted&t=7s"))
        session.paste(cues, app: backend, replace: false)
        session.cancel()
        XCTAssertThrowsError(try SavedLesson(session, title: "  "))
        let lesson = try SavedLesson(session, title: "  My practice  ")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(lesson), as: UTF8.self).contains("unwanted"))
        try await library.save(lesson)
        let id = session.lessonID
        try await library.save(SavedLesson(session, title: "Updated"))
        session.close()
        let items = try await LessonArchive(directory: folder).list()
        XCTAssertEqual(items.map(\.title), ["Updated"])
        let read = try await library.read(id)
        try session.restore(read)
        XCTAssertEqual(session.current?.source, "Second line.")
        XCTAssertEqual(session.index, 1)
        XCTAssertEqual(session.player.time, 6.45, accuracy: 0.001)
        XCTAssertEqual(session.player.video?.id, "jNQXAC9IVRw")
        XCTAssertFalse(session.busy)
        XCTAssertFalse(session.player.playing)
        XCTAssertTrue(session.needsTranslation)
        XCTAssertFalse(session.needsTranscription)
        try await library.remove(id)
        let empty = try await library.list()
        XCTAssertTrue(empty.isEmpty)
        try await library.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    @MainActor func testWebPlayerBlocksThenConfirmsSpeedAndPosition() async throws {
        let player = PracticePlayer()
        let video = try YouTubeVideo("https://youtu.be/Abc_1d-23XY")
        player.use(video)
        let config = WKWebViewConfiguration()
        let coordinator = YouTubeView.Coordinator(player: player)
        config.userContentController.add(coordinator, name: "patter")
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 225), configuration: config)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = try XCTUnwrap(scene.windows.first { $0.isKeyWindow } ?? scene.windows.first)
        window.addSubview(web)
        player.attach(web)
        defer {
            player.close()
            web.configuration.userContentController.removeScriptMessageHandler(forName: "patter")
            web.stopLoading()
            web.removeFromSuperview()
        }
        // Use the app's actual message bridge with a local player. No video
        // loads, network requests or user interactions are needed here.
        let html = YouTubeView.html(video: video, origin: "https://app.patter.ios", start: 0)
        let cut = try XCTUnwrap(html.range(of: #"<script src="https://www.youtube.com/iframe_api""#))
        let local = """
        <script>
        var state = -1, speed = 1, events;
        var YT = {Player:function(id, config) {
          events = config.events;
          this.getPlayerState = () => state;
          this.getAvailablePlaybackRates = () => state === -1 ? [] : [1, 1.25, 1.5];
          this.getPlaybackRate = () => speed;
          this.getCurrentTime = () => 7.25;
          this.getDuration = () => 24;
          this.playVideo = () => events.onAutoplayBlocked();
          this.pauseVideo = () => {state = 2;};
          this.setPlaybackRate = v => {
            if (v === 1.25) {speed = v; events.onPlaybackRateChange({data:v});}
          };
        }};
        onYouTubeIframeAPIReady();
        events.onReady();
        </script></body></html>
        """
        web.loadHTMLString(String(html[..<cut.lowerBound]) + local, baseURL: nil)
        for _ in 0..<150 where !player.ready { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(player.ready)
        XCTAssertTrue(player.speeds.isEmpty)
        player.play()
        for _ in 0..<60 where !player.needsPlayerTap { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(player.needsPlayerTap)
        XCTAssertFalse(player.playing)
        _ = try await web.evaluateJavaScript("state = 1; events.onStateChange({data:1}); 1")
        for _ in 0..<60 where !player.playing { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(player.needsPlayerTap)
        XCTAssertTrue(player.playing)
        XCTAssertEqual(player.speeds, [1, 1.25, 1.5])
        XCTAssertEqual(player.time, 7.25)
        player.setSpeed(1.5)
        XCTAssertEqual(player.rate, 1, "A declined request must not change the display.")
        player.setSpeed(1.25)
        for _ in 0..<60 where player.rate != 1.25 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(player.rate, 1.25)
    }

    @MainActor func testPlayerTerminationKeepsCuesAndReloadsTheSelectedTime() throws {
        let study = StudySession()
        defer { study.close() }
        let backend = StudyFixture(settings: Preferences(), service: TranslationService(models: ModelLibrary()))
        let player = study.player
        player.use(try YouTubeVideo("https://youtu.be/Abc_1d-23XY"))
        study.paste(try CaptionFile.parse("0:00 First.\n0:06 Second."), app: backend, replace: false)
        study.cancel()
        // Exercise the real coordinator without opening a web page.
        let view = WKWebView()
        let coordinator = YouTubeView.Coordinator(player: player)
        player.attach(view)
        player.youtubeEvent(["type": "ready"], from: view)
        player.youtubeEvent(["type": "tick", "time": 8.25, "playing": true], from: view)
        XCTAssertEqual(study.current?.source, "Second.")
        coordinator.webViewWebContentProcessDidTerminate(view)
        XCTAssertNotNil(player.issue)
        XCTAssertFalse(player.ready)
        XCTAssertFalse(player.playing)
        XCTAssertEqual(study.rows.count, 2)
        XCTAssertEqual(player.video?.playbackURL(at: study.current?.start).absoluteString,
                       "https://www.youtube.com/watch?v=Abc_1d-23XY&t=6s")
        player.detach(view)
        player.retryYouTube(at: study.current?.start)
        XCTAssertNil(player.issue)
        XCTAssertEqual(player.time, 6)
        player.youtubeEvent(["type": "ready"], from: view)
        XCTAssertFalse(player.ready, "A stale browser must not re-enable the controls.")
    }

    @MainActor func testMediaDecodesAndSeeksLocalFiles() async throws {
        let folder = try artifacts().appending(path: "fixtures")
        for name in ["question.wav", "question.mp4"] {
            var pieces = [SpeechPiece]()
            let asset = MediaFile(folder.appending(path: name))
            try await MediaAudio.process(asset) { part, duration in
                pieces.append(part)
                XCTAssertEqual(duration, 3.3, accuracy: 0.25)
                XCTAssertFalse(part.draft)
                XCTAssertEqual(Double(part.samples.count), (part.end - part.start) * 16_000, accuracy: 0.1)
            }
            let first = try XCTUnwrap(pieces.first)
            XCTAssertLessThan(first.start, 0.4)
            let last = try XCTUnwrap(pieces.last)
            XCTAssertGreaterThan(last.end, 2)
            XCTAssertLessThan(last.end, 3.5)
            var resumed = [SpeechPiece]()
            try await MediaAudio.process(asset, resumeAt: 1.6) { part, _ in resumed.append(part) }
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(resumed.first).start, 1.599)
            try await MediaAudio.process(asset, resumeAt: 5) { _, _ in XCTFail("Replayed a finished track") }
            let player = PracticePlayer()
            player.use(asset)
            defer { player.close() }
            func waitForPlayback(_ condition: () -> Bool) async throws {
                let deadline = ContinuousClock.now + .seconds(8)
                while !condition(), player.issue == nil, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(30))
                }
                XCTAssertNil(player.issue)
            }
            try await waitForPlayback { player.ready }
            XCTAssertTrue(player.ready)
            XCTAssertEqual(player.audioOnly, name.hasSuffix(".wav"))
            XCTAssertEqual(player.duration, 3.3, accuracy: 0.3)
            let row = Entry(source: "a", result: "b", pair: .init(), start: 0.5, end: 1.2)
            player.av?.isMuted = true
            player.mode = .pause
            player.replay(row)
            player.receive(time: 0.5, playing: false)
            XCTAssertTrue(player.playing, "The seek callback must not cancel the pending playback state.")
            player.pause()
            XCTAssertFalse(player.playing)
            player.replay(row)
            try await waitForPlayback { player.pausedAfterLine }
            XCTAssertFalse(player.playing)
            XCTAssertTrue(player.pausedAfterLine)
            XCTAssertEqual(player.time, 1.12, accuracy: 0.15)
            player.scrub(to: 0.3)
            XCTAssertFalse(player.pausedAfterLine)
            XCTAssertEqual(player.time, 0.3, accuracy: 0.05)
            player.mode = .repeatLine
            // Check that playback actually progressed and wrapped back
            // instead of accepting a player still waiting at its start time.
            var advanced = false, looped = false
            player.timeChanged = { [weak player] in
                guard let player else { return }
                if player.time > 0.85 { advanced = true }
                if advanced && player.time < 0.75 { looped = true }
            }
            player.replay(row)
            try await waitForPlayback { looped && player.playing }
            XCTAssertTrue(looped, "\(name) never returned to the selected line")
            XCTAssertTrue(player.playing)
            XCTAssertLessThan(player.time, 1.3)
            player.timeChanged = nil
            player.pause()
            player.mode = .pause
            player.replay(Entry(source: "end", result: "", pair: .init(), start: 2.7, end: 5))
            try await waitForPlayback { player.pausedAfterLine }
            XCTAssertTrue(player.pausedAfterLine)
            XCTAssertFalse(player.playing)
            XCTAssertEqual(player.time, player.duration - 0.08, accuracy: 0.15)
        }
    }
}

extension IntegrationTests {
    @MainActor func testLoopbackMac() async throws {
        let folder = try artifacts().appending(path: "fixtures")
        let url = folder.appending(path: "unit.invite")
        let marker = try? String(contentsOf: folder.appending(path: "mac-test.ready"), encoding: .utf8)
        try XCTSkipUnless(marker != nil && marker == ProcessInfo.processInfo.environment["SIMULATOR_UDID"],
                          "Use scripts/ios-paired-test to create an isolated loopback host.")
        if !FileManager.default.fileExists(atPath: url.path) {
            try Data().write(to: folder.appending(path: "unit.request"))
            for _ in 0..<80 where !FileManager.default.fileExists(atPath: url.path) {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        let value = try String(contentsOf: url, encoding: .utf8)
        try FileManager.default.removeItem(at: url)
        guard (try PairedMac.invitation(value)).0.baseURL.host == "127.0.0.1" else { throw CocoaError(.fileReadCorruptFile) }
        let mac = try await PairedMac.connect(value)
        let endpoint = try mac.client()
        defer { RemoteEndpoint.forget(mac.profile.id) }
        let result = try await endpoint.translate("The train leaves at noon.", to: "zh-Hans", from: "English", requiresTranslation: true)
        print("Mac text fixture", result)
        XCTAssertTrue(result.contains("午"))
        let image = try await TranslationImage.file(folder.appending(path: "menu.png")).decode()
        let menu = try await ScreenReader.recognize(image, preferredLanguage: "ja-JP").map(\.text)
        let values = try await endpoint.translateBatch(menu, to: "zh-Hans", from: "Japanese", requiresTranslation: true)
        print("Mac menu fixture", values.joined(separator: " · "))
        XCTAssertEqual(menu.count, values.count)
        XCTAssertTrue(values.joined().contains("850"))
        XCTAssertTrue(values.joined().contains("450"))
        var transcript = [String]()
        try await MediaAudio.process(MediaFile(folder.appending(path: "question.mp4"))) { part, _ in
            let text = try await endpoint.transcribe(part.samples).text ?? ""
            transcript.append(text)
        }
        print("Mac speech fixture", transcript.joined(separator: " "))
        XCTAssertTrue(transcript.joined(separator: " ").localizedCaseInsensitiveContains("station"))
        var prefs = Preferences()
        prefs.mac = mac
        prefs.speech = .mac
        prefs.text = .mac
        let consent = FixtureConsent()
        let service = TranslationService(models: ModelLibrary(), consent: consent)
        try await verifyLive(folder, settings: prefs, service: service, translating: true)
        XCTAssertEqual(consent.requests, [.audio, .text])
        consent.revoke()
        consent.denyText = true
        let session = StudySession()
        defer { session.close() }
        let backend = StudyFixture(settings: prefs, service: service)
        session.importMedia(MediaFile(folder.appending(path: "two-questions.wav")), app: backend, attach: false)
        for _ in 0..<600 where session.busy { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertFalse(session.busy)
        XCTAssertEqual(session.failedAt, .translation)
        XCTAssertNotNil(session.problem)
        XCTAssertFalse(session.needsTranscription)
        XCTAssertTrue(session.needsTranslation)
        XCTAssertGreaterThanOrEqual(session.rows.count, 2)
        XCTAssertTrue(session.rows.allSatisfy { $0.result.isEmpty })
        XCTAssertEqual(consent.requests, [.media])
        XCTAssertEqual(consent.denials, 1)
        let before = session.rows.map(\.id)
        consent.revoke()
        consent.denyText = false
        session.translate(backend)
        for _ in 0..<400 where session.busy { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(consent.requests, [.text])
        XCTAssertNil(session.problem)
        XCTAssertFalse(session.needsTranslation)
        XCTAssertEqual(session.rows.map(\.id), before)
        XCTAssertTrue(session.rows.allSatisfy { !$0.result.isEmpty })
        XCTAssertTrue(session.rows.map(\.result).joined().contains("站"))
        session.player.receive(time: try XCTUnwrap(session.rows.last?.start) + 0.1, playing: false)
        let saved = try SavedLesson(session, title: "Two questions")
        let json = try JSONEncoder().encode(saved)
        XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("two-questions.wav"))
        consent.revoke()
        session.close()
        try session.restore(JSONDecoder().decode(SavedLesson.self, from: json))
        XCTAssertFalse(session.player.loaded)
        XCTAssertFalse(session.needsTranslation)
        XCTAssertFalse(session.needsTranscription)
        XCTAssertEqual(session.rows, saved.rows)
        XCTAssertEqual(session.index, session.rows.count - 1)
        session.attachPlayback(MediaFile(folder.appending(path: "two-questions.wav")))
        for _ in 0..<80 where !session.player.ready { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(session.player.ready)
        XCTAssertFalse(session.player.playing)
        XCTAssertEqual(session.player.time, try XCTUnwrap(saved.rows.last?.start), accuracy: 0.2)
        XCTAssertTrue(consent.requests.isEmpty)
    }
}

/// Exercise the live path with the same cadence as a microphone, but only with
/// the speech synthesized by scripts/ios-fixtures.
@MainActor private final class StreamedFixture: SpeechInput {
    let samples: [Float]
    var drained = false
    var stopped = false

    init(file: URL) throws {
        let audio = try AVAudioFile(forReading: file)
        let format = audio.processingFormat
        guard format.channelCount == 1, format.sampleRate == 16_000,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(audio.length)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try audio.read(into: buffer)
        guard let source = buffer.floatChannelData?[0] else { throw CocoaError(.fileReadCorruptFile) }
        samples = Array(UnsafeBufferPointer(start: source, count: Int(buffer.frameLength)))
    }

    func start() async throws { try Task.checkCancellation() }
    func stop() { stopped = true }

    func consume(_ yield: @MainActor ([Float], UInt64) throws -> Void) async throws {
        for start in stride(from: 0, to: samples.count, by: 1600) {
            try await Task.sleep(for: .milliseconds(100))
            guard !stopped else { return }
            try yield(Array(samples[start..<min(start + 1600, samples.count)]), UInt64(start))
        }
        drained = true
        while !stopped { try await Task.sleep(for: .milliseconds(10)) }
    }
}

private struct StudyFixture: StudyServices {
    let settings: Preferences
    let service: TranslationService
}

@MainActor private final class FixtureConsent: SharingAuthorizing {
    private(set) var requests = Set<SharingConsent.Payload>()
    var denyText = false
    private(set) var denials = 0
    func require(_ kind: SharingConsent.Payload, at url: URL) throws {
        guard url.host == "127.0.0.1", [.audio, .text, .media].contains(kind) else { throw URLError(.noPermissionsToReadFile) }
        if denyText && kind == .text { denials += 1; throw URLError(.noPermissionsToReadFile) }
        requests.insert(kind)
    }
    func revoke() { requests = [] }
}

extension IntegrationTests {
    @MainActor fileprivate func verifyLive(_ folder: URL, settings: Preferences, service: TranslationService,
                                            translating: Bool) async throws {
        let source = try StreamedFixture(file: folder.appending(path: "question.wav"))
        let session = LiveSession()
        let pair = LanguagePair(from: .english, to: .chinese)
        defer { session.cancel() }
        session.start(source, pair: pair, translate: translating, settings: settings, service: service, history: nil)
        var partial = "", preview = ""
        let deadline = ContinuousClock.now + .seconds(35)
        while session.active && .now < deadline {
            if source.drained && session.phase == .listening { session.finish() }
            if !session.draft.isEmpty { partial = session.draft }
            if !session.draftTranslation.isEmpty { preview = session.draftTranslation }
            try await Task.sleep(for: .milliseconds(20))
        }
        print("Live fixture", settings.speech, "draft", partial, "preview", preview,
              "final", session.turns.map { "\($0.source) / \($0.result)" }.joined(separator: " | "))
        XCTAssertEqual(session.phase, .idle)
        XCTAssertNil(session.failure)
        XCTAssertNil(session.translationFailure)
        XCTAssertTrue(source.stopped)
        XCTAssertTrue(session.draft.isEmpty && session.draftTranslation.isEmpty)
        XCTAssertTrue(session.translating.isEmpty)
        XCTAssertTrue(session.text.localizedCaseInsensitiveContains("station"))
        let last = try XCTUnwrap(session.turns.last)
        XCTAssertGreaterThan(last.end ?? 0, 2.0)
        XCTAssertLessThan(last.end ?? 99, 3.6)
        if translating {
            XCTAssertTrue(session.turns.map(\.result).joined().contains("站"))
        }
        if session.supportsDrafts { XCTAssertFalse(partial.isEmpty) }

        let cancelled = try StreamedFixture(file: folder.appending(path: "question.wav"))
        session.clear()
        session.start(cancelled, pair: pair, translate: translating, settings: settings, service: service, history: nil)
        try await Task.sleep(for: .milliseconds(600))
        session.cancel()
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(cancelled.stopped)
        XCTAssertFalse(session.active)
        XCTAssertTrue(session.turns.isEmpty && session.draft.isEmpty)
    }
}

extension IntegrationTests {
    /// Downloads live model assets only for an explicitly opted-in simulator run.
    @MainActor func testDownloadAndResumeOCR() async throws {
        let root = try artifacts()
        let marker = try? String(contentsOf: root.appending(path: "fixtures/download-test.ready"), encoding: .utf8)
        try XCTSkipUnless(marker != nil && marker == ProcessInfo.processInfo.environment["SIMULATOR_UDID"],
                          "Enable the optional simulator download test.")
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ModelLibrary(directory: dir)
        let model = try XCTUnwrap(store.presets.first { $0.id == "ppocr-v6-small" })
        let id = model.id
        store.install(model)
        let until = ContinuousClock.now + .seconds(200)
        for _ in 0..<800 where store.progress[id] == 0 { try await Task.sleep(for: .milliseconds(50)) }
        if let value = store.progress[id], value > 0 && value < 1 {
            store.pause(id)
            while store.progress[id] != nil && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(50)) }
            if !store.installed.contains(id) {
                XCTAssertTrue(store.paused.contains(id))
                store.install(model)
            }
        }
        while store.progress[id] != nil && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(100)) }
        defer { store.pause(id) }
        XCTAssertNil(store.failures[id], store.failures[id] ?? "")
        let dest = try store.location(id)
        for asset in model.files { try ModelTransfer.verify(dest.appending(path: asset.path), asset: asset) }
        await store.remove(model)
        XCTAssertFalse(store.installed.contains(id))
    }
}
