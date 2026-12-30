import AppKit
import XCTest
@testable import CaptureKit
@testable import Patter

/// Reads known mono samples without opening a microphone or requesting permission.
private final class TestMicrophone: ProcessAudioInput {
    let device: AudioInputDevice
    let samples: [Float]
    private var cursor = 0
    private let lock = NSLock()
    private var stopped = false
    var didStop: Bool { lock.withLock { stopped } }
    var failure: AudioCaptureError? { nil }

    init(_ samples: [Float] = Array(repeating: 0.1, count: 48_000), rate: Double = 48_000) {
        self.samples = samples
        device = AudioInputDevice(deviceID: 42, uid: "desk", name: "Test", channelCount: 1,
                                  sampleRate: rate, isDefaultInput: true)
    }
    func read(maxFrames: Int, channel: Int) -> CapturedPCM? {
        guard cursor < samples.count else { return nil }
        let start = cursor
        cursor = min(samples.count, cursor + maxFrames)
        return CapturedPCM(samples: Array(samples[start..<cursor]), sampleRate: device.sampleRate,
                           hostTime: 0, sampleStart: UInt64(start), droppedFrames: 0)
    }
    func discardChannel(_ channel: Int) {}
    func stop() { lock.withLock { stopped = true } }

    func input(recognize: @escaping (VoiceInput.Route, [Float]) async throws -> InferenceResult) -> VoiceInput {
        VoiceInput(defaultDevice: { self.device }, open: { _, _ in self }, recognize: recognize)
    }
}

@MainActor
final class VoiceInputTests: XCTestCase {
    private var savedStandardLearned: Any?

    override func setUp() {
        super.setUp()
        savedStandardLearned = UserDefaults.standard.object(forKey: TranslationDirection.learnedKey)
        UserDefaults.standard.removeObject(forKey: TranslationDirection.learnedKey)
    }

    override func tearDown() {
        if let savedStandardLearned {
            UserDefaults.standard.set(savedStandardLearned, forKey: TranslationDirection.learnedKey)
        } else {
            UserDefaults.standard.removeObject(forKey: TranslationDirection.learnedKey)
        }
        savedStandardLearned = nil
        super.tearDown()
    }
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }

    private func start(_ model: QuickTranslator, from surface: QuickTranslator.VoiceSurface = .page) async throws {
        model.startVoice(from: surface)
        try await wait { if case .recording = model.voiceState { return true }; return false }
    }

    func testDictationResamplesAndEditsSelectionBeforeTranslating() async throws {
        let mic = TestMicrophone()
        let voice = mic.input { route, samples in
            guard case .local = route else { throw PatterError("Unexpected remote route") }
            XCTAssertTrue(mic.didStop)
            XCTAssertEqual(Double(samples.count), 16_000, accuracy: 64)
            return InferenceResult(id: "1", text: " open today.\n", language: "en")
        }
        var translations = [String]()
        let model = QuickTranslator(voiceInput: voice, translate: { text, _, _, app, _ in
            XCTAssertEqual(app, "notes")
            translations.append(text)
            return text.uppercased()
        })
        let dest = InputDestination(pid: 42, bundle: "notes", appName: "Notes",
                                    mode: .replaceSelection(source: "The library is", axSelection: nil), element: nil)
        model.show("The library is", origin: .selection("Notes"), destination: dest)
        try await wait { !model.output.isEmpty }
        model.startVoice(from: .window)
        XCTAssertFalse(model.voiceActive, "no ASR installed")
        model.voiceSettings = .init(localReady: true, configuration: .init())
        try await start(model, from: .window)
        model.cancelVoice(from: .page)
        XCTAssertTrue(model.voiceActive)
        let applied = await model.applyDestination()
        XCTAssertFalse(applied)
        model.finishVoice()
        try await wait { model.output == "THE LIBRARY IS OPEN TODAY." }
        model.edited()
        XCTAssertFalse(model.voiceActive)
        XCTAssertEqual(model.input, "The library is open today.")
        XCTAssertEqual(model.origin, .typed)
        XCTAssertEqual(model.destination?.mode, dest.mode, "Dictating corrections must preserve the original replacement target")
        XCTAssertEqual(translations, ["The library is", model.input])
    }

    func testDictationAppendedToReadOnlySelectionKeepsItsTranslationRoute() async throws {
        let mic = TestMicrophone()
        let voice = mic.input { _, _ in InferenceResult(id: "1", text: "明天见。", language: "zh") }
        let model = QuickTranslator(voiceInput: voice, translate: { text, _, _, app, _ in
            XCTAssertEqual(app, "notes")
            return text
        })
        model.voiceSettings = .init(localReady: true, configuration: .init())
        model.show("你好。", origin: .selection("Notes"), app: "notes")
        try await wait { !model.output.isEmpty }
        try await start(model)
        model.finishVoice()
        try await wait { model.output == "你好。明天见。" }
    }

    func testRemoteInputOverrideNeedsConfirmationAndUsesShortSpeechLanguage() async throws {
        let defaults = UserDefaults.standard
        let keys = ["quickSource", "quickTarget"]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        let profile = RemoteProfile(name: "Test", baseURL: try RemoteProfile.address("https://audio.example"))
        let settings = VoiceInput.Settings(localReady: true, configuration: RemoteConfiguration(
            devices: [profile], overrides: ["input:desk": StageLocations(asr: profile.id)]))
        let mic = TestMicrophone()
        let voice = mic.input { route, _ in
            guard case let .remote(remote) = route, remote == profile else { throw PatterError("Wrong route") }
            return InferenceResult(id: "2", text: "OK", language: "en")
        }
        let model = QuickTranslator(voiceInput: voice, translate: { _, target, _, _, _ in target })
        model.source = ""
        model.target = "English"
        model.voiceSettings = settings
        try await start(model)
        model.finishVoice()
        try await wait { if case .confirm = model.voiceState { return true }; return false }
        XCTAssertTrue(mic.didStop)
        XCTAssertTrue(model.input.isEmpty)
        model.finishVoice()
        try await wait { !model.output.isEmpty }
        XCTAssertEqual(model.input, "OK")
        XCTAssertNotEqual(model.output, "English")
        model.input = "123"; model.edited()
        try await wait { model.output == "English" }
        XCTAssertNil(model.direction?.source)
    }

    func testRecordingLimitAndRouteChangeDiscardUnsentAudio() async throws {
        let profile = RemoteProfile(name: "Test", baseURL: try RemoteProfile.address("https://audio.example"))
        let config = RemoteConfiguration(devices: [profile], stages: StageLocations(asr: profile.id))
        let state = AppState(library: ModelLibrary(catalog: []))
        state.remoteConfiguration = .init()
        XCTAssertFalse(state.quickTranslator.voiceSettings.available)
        state.remoteConfiguration = config
        XCTAssertTrue(state.quickTranslator.voiceSettings.available, "a remote model works without local weights")

        let mic = TestMicrophone(Array(repeating: 0.1, count: 31 * 16_000), rate: 16_000)
        let voice = mic.input { _, _ in
            XCTFail("Unconfirmed audio must not leave the device")
            return InferenceResult(id: "unused")
        }
        let model = QuickTranslator(voiceInput: voice)
        model.voiceSettings = state.quickTranslator.voiceSettings
        model.startVoice(from: .window)
        try await wait { if case .confirm = model.voiceState { return true }; return false }
        if case let .confirm(_, samples) = model.voiceState { XCTAssertEqual(samples.count, 480_000) }
        XCTAssertTrue(mic.didStop)
        state.remoteConfiguration = .init()
        model.voiceSettings = state.quickTranslator.voiceSettings
        model.finishVoice()
        XCTAssertFalse(model.voiceActive)
        if case .idle = model.voiceState {} else { XCTFail("Recording not discarded") }
    }

    func testClosingOrEditingDiscardsRecordingAndLateResults() async throws {
        let mic = TestMicrophone()
        let voice = mic.input { _, _ in
            XCTFail("Cancelled microphone input must not be transcribed")
            return InferenceResult(id: "unused")
        }
        let model = QuickTranslator(voiceInput: voice)
        model.voiceSettings = .init(localReady: true, configuration: .init())
        try await start(model, from: .window)
        let window = QuickTranslateWindow(model: model, onConnections: {})
        window.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        try await wait { mic.didStop }
        XCTAssertFalse(model.voiceActive)

        let started = expectation(description: "Waiting for ASR")
        let late = TestMicrophone().input { _, _ in
            started.fulfill()
            try? await Task.sleep(for: .seconds(2))
            return InferenceResult(id: "3", text: "late result")
        }
        let second = QuickTranslator(voiceInput: late, translate: { text, _, _, _, _ in text })
        second.voiceSettings = model.voiceSettings
        try await start(second)
        second.finishVoice()
        await fulfillment(of: [started], timeout: 2)
        second.input = "newer typing"; second.edited()
        try await wait { second.output == "newer typing" }
        XCTAssertFalse(second.voiceActive)
        XCTAssertEqual(second.input, "newer typing")
    }

    func testSilenceAndPermissionErrorsLeaveDraftAlone() async throws {
        let silent = TestMicrophone(Array(repeating: 0, count: 48_000)).input { _, _ in
            XCTFail("Silence should be ignored")
            return InferenceResult(id: "unused")
        }
        var denied = silent
        denied.open = { _, _ in throw AudioCaptureError.permission("Microphone", -54) }
        for input in [silent, denied] {
            let model = QuickTranslator(voiceInput: input, translate: { text, _, _, _, _ in text })
            model.voiceSettings = .init(localReady: true, configuration: .init())
            model.show("draft", origin: .typed)
            model.startVoice(from: .page)
            try await wait {
                if case .recording = model.voiceState { model.finishVoice() }
                if case .failed = model.voiceState { return true }
                return false
            }
            XCTAssertFalse(model.voiceActive)
            XCTAssertEqual(model.input, "draft")
            XCTAssertEqual(model.output, "draft")
        }
    }
}

extension RemoteInferenceTests {
    @MainActor
    func testVoiceInputWithLocalModels() async throws {
        guard let path = ProcessInfo.processInfo.environment["PATTER_TEST_WORKER"] else {
            throw XCTSkip("Set PATTER_TEST_WORKER to dictate through the selected local models.")
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let selected = LocalModelSetup.selected
        let setup = LocalModelSetup(asr: selected.asr, mt: selected.mt, diarizer: selected.diarizer,
                                    executable: URL(fileURLWithPath: path), vad: selected.vad)
        let defaults = UserDefaults.standard
        let keys = ["screenTargetLanguage", TranslationDirection.secondKey, "quickSource", "quickTarget"]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        defaults.set("zh-Hans", forKey: keys[0])
        defaults.set("English", forKey: keys[1])
        defaults.set("", forKey: keys[2])
        let cases = [
            ("Samantha", "The library opens on Friday.", "English", "zh-Hans", "library", "图书馆"),
            ("Tingting", "图书馆星期五开放。", "zh-Hans", "English", "图书馆", "library"),
        ]
        for (speaker, words, preferred, expected, original, translation) in cases {
            let samples = try speech(in: folder, voice: speaker, words: words)
            let mic = TestMicrophone(samples, rate: 16_000)
            let voice = mic.input { route, pcm in try await route.transcribe(pcm, setup: setup) }
            let model = QuickTranslator(voiceInput: voice, translate: { text, target, language, _, _ in
                try await TextTranslationService.shared.translate(text, to: target, from: language,
                    snapshot: TextTranslationRoute(endpoint: nil, model: setup))
            })
            model.target = preferred
            model.voiceSettings = .init(localReady: true, configuration: .init())
            model.startVoice(from: .page)
            let deadline = ContinuousClock.now + .seconds(60)
            while ContinuousClock.now < deadline {
                if case .recording = model.voiceState { model.finishVoice() }
                if !model.voiceActive, model.issue != nil || !model.output.isEmpty { break }
                if case let .failed(message, _) = model.voiceState { XCTFail(message); return }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertNil(model.issue)
            XCTAssertTrue(model.input.localizedCaseInsensitiveContains(original), model.input)
            XCTAssertEqual(model.direction?.target, expected)
            XCTAssertTrue(model.output.localizedCaseInsensitiveContains(translation), model.output)
        }
    }
}
