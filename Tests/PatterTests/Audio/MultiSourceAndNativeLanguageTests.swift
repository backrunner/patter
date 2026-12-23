import CoreAudio
import Foundation
import PatterLanguageKit
import XCTest
@testable import CaptureKit
@testable import Patter

private final class MockAudioInput: ProcessAudioInput, @unchecked Sendable {
    private let lock = NSLock()
    private var stops = 0
    private var discarded = Set<Int>()
    var failure: AudioCaptureError? { nil }
    var stopCount: Int { lock.withLock { stops } }
    var discardedChannels: Set<Int> { lock.withLock { discarded } }

    func read(maxFrames: Int, channel: Int) -> CapturedPCM? { nil }
    func discardChannel(_ channel: Int) { _ = lock.withLock { discarded.insert(channel) } }
    func stop() { lock.withLock { stops += 1 } }
}

final class MultiSourceAndNativeLanguageTests: XCTestCase {
    func testVectorizedPCMEncodingMatchesReferenceAndHandlesNonFinite() {
        let samples: [Float] = [-1.5, -1.0, -0.5, -0.0001, 0.0, 0.25, 0.5, 0.9999, 1.0, 2.5]
        let encoded = InferencePCM.encode(samples)
        XCTAssertEqual(encoded.count, samples.count * 2)
        let decoded: [Int16] = encoded.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let expected: [Int16] = samples.map { value in
            let bounded = max(-1, min(1, value))
            return Int16(clamping: Int((bounded * 32768).rounded())).littleEndian
        }
        XCTAssertEqual(decoded, expected)

        let dirty: [Float] = [0.5, .nan, .infinity, -.infinity, -0.5]
        let dirtyEncoded = InferencePCM.encode(dirty)
        let dirtyDecoded: [Int16] = dirtyEncoded.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        XCTAssertEqual(dirtyDecoded, [16384, 0, 0, 0, -16384])
    }

    func testNativeLanguagePolicySuppressesOrSkipsTranslation() {
        // Pure Chinese (short and long)
        let shortZh = InferenceResult(id: "1", text: "好的。", language: "Chinese", languages: ["Chinese"])
        XCTAssertTrue(RoutedInferenceWorker.isPurelyLanguage("zh-Hans", in: shortZh))

        let suppressed = RoutedInferenceWorker.applyNativePolicy(shortZh, native: "zh-Hans", allowNativeCaptions: false, target: "English")
        XCTAssertEqual(suppressed?.text, "")
        XCTAssertNil(suppressed?.translation)

        let allowedNoMT = RoutedInferenceWorker.applyNativePolicy(shortZh, native: "zh-Hans", allowNativeCaptions: true, target: "English")
        XCTAssertEqual(allowedNoMT?.text, "好的。")
        XCTAssertNil(allowedNoMT?.translation)

        let zhLong = InferenceResult(id: "2", text: "图书馆准备开门，读者可以借书。", language: "Chinese", languages: ["Chinese"])
        let tradConvert = RoutedInferenceWorker.applyNativePolicy(zhLong, native: "zh-Hans", allowNativeCaptions: true, target: "zh-Hant")
        XCTAssertEqual(tradConvert?.text, "图书馆准备开门，读者可以借书。")
        XCTAssertEqual(tradConvert?.translation, "圖書館準備開門，讀者可以借書。")

        // Mixed Chinese + English must NOT be suppressed or treated as pure native
        let mixed = InferenceResult(id: "3", text: "图书馆开门了。The library is open.", language: nil, languages: ["Chinese", "English"])
        XCTAssertFalse(RoutedInferenceWorker.isPurelyLanguage("zh-Hans", in: mixed))
        XCTAssertNil(RoutedInferenceWorker.applyNativePolicy(mixed, native: "zh-Hans", allowNativeCaptions: false, target: "zh-Hans"))
        XCTAssertNil(RoutedInferenceWorker.applyNativePolicy(mixed, native: "zh-Hans", allowNativeCaptions: true, target: "zh-Hans"))

        // Foreign English when native is Chinese must NOT be treated as pure native
        let foreignEn = InferenceResult(id: "4", text: "The library is open.", language: "English", languages: ["English"])
        XCTAssertFalse(RoutedInferenceWorker.isPurelyLanguage("zh-Hans", in: foreignEn))
        XCTAssertNil(RoutedInferenceWorker.applyNativePolicy(foreignEn, native: "zh-Hans", allowNativeCaptions: false, target: "zh-Hans"))

        // Pure English when native is English
        let shortEn = InferenceResult(id: "5", text: "Okay.", language: "English", languages: ["English"])
        XCTAssertTrue(RoutedInferenceWorker.isPurelyLanguage("English", in: shortEn))
        let enAllowed = RoutedInferenceWorker.applyNativePolicy(shortEn, native: "English", allowNativeCaptions: true, target: "Chinese")
        XCTAssertEqual(enAllowed?.text, "Okay.")
        XCTAssertNil(enAllowed?.translation)

        // Short Japanese / Korean
        let shortJa = InferenceResult(id: "6", text: "わかりました。", language: "Japanese", languages: ["Japanese"])
        XCTAssertTrue(RoutedInferenceWorker.isPurelyLanguage("Japanese", in: shortJa))
        let shortKo = InferenceResult(id: "7", text: "감사합니다.", language: "Korean", languages: ["Korean"])
        XCTAssertTrue(RoutedInferenceWorker.isPurelyLanguage("Korean", in: shortKo))
    }

    @MainActor
    func testSimultaneousMultiInputAndProcessEnrollment() async throws {
        let defaults = UserDefaults.standard
        let savedApps = defaults.object(forKey: "preferredAudioApps")
        let savedInputs = defaults.object(forKey: "preferredAudioInputs")
        defer {
            if let savedApps { defaults.set(savedApps, forKey: "preferredAudioApps") }
            else { defaults.removeObject(forKey: "preferredAudioApps") }
            if let savedInputs { defaults.set(savedInputs, forKey: "preferredAudioInputs") }
            else { defaults.removeObject(forKey: "preferredAudioInputs") }
        }

        let micA = AudioInputDevice(deviceID: 101, uid: "mic-a", name: "USB Mic A", channelCount: 1, sampleRate: 48_000, isDefaultInput: true)
        let interfaceB = AudioInputDevice(deviceID: 102, uid: "usb-b", name: "Studio Interface", channelCount: 2, sampleRate: 48_000, isDefaultInput: false)
        let appC = AudioProcessSource(objectID: 201, pid: -1, processStart: 777, bundleID: "test.patter.multi", name: "Meeting App", isRunningOutput: true)

        let lock = NSLock()
        var createdInputs = [UInt32: MockAudioInput]()
        let mockProcess = MockAudioInput()

        let pipeline = LivePipeline(
            prepareInputCapture: { device, _, stereo in
                if device.id == interfaceB.id { XCTAssertTrue(stereo) }
                else { XCTAssertFalse(stereo) }
                let mock = MockAudioInput()
                lock.withLock { createdInputs[device.id] = mock }
                return mock
            },
            prepareCapture: { _, _, _ in mockProcess }
        )
        defer { pipeline.shutdown() }

        let state = AppState(
            pipeline: pipeline,
            enumerateSources: { [appC] },
            enumerateInputs: { [micA, interfaceB] }
        )
        let remote = RemoteProfile(name: "Mock", baseURL: try RemoteProfile.address("http://127.0.0.1:1"))
        state.remoteConfiguration = RemoteConfiguration(devices: [remote], stages: .init(asr: remote.id, mt: remote.id))
        state.blocked.removeAll()
        state.selected.removeAll()
        state.selectedInputs.removeAll()

        // Enable stereo split on 2-channel interface and select all 3 sources simultaneously -> 4 active lanes!
        state.setIndependentChannels(true, for: interfaceB)
        state.toggleInput(micA)
        state.toggleInput(interfaceB)
        state.toggle(appC)
        XCTAssertTrue(state.hasSelectedSources)

        let allStarted = expectation(description: "4 simultaneous lanes started")
        allStarted.expectedFulfillmentCount = 4
        let oneStopped = expectation(description: "single channel lane stopped")
        let remainingStopped = expectation(description: "remaining 3 lanes stopped")
        remainingStopped.expectedFulfillmentCount = 3

        let originalReceive = try XCTUnwrap(pipeline.onEvent)
        var stoppedCount = 0
        pipeline.onEvent = { event in
            originalReceive(event)
            switch event {
            case .started:
                allStarted.fulfill()
            case .stopped:
                stoppedCount += 1
                if stoppedCount == 1 { oneStopped.fulfill() }
                else { remainingStopped.fulfill() }
            default:
                break
            }
        }

        state.start()
        await fulfillment(of: [allStarted], timeout: 5)
        XCTAssertEqual(state.active.count, 4)
        XCTAssertTrue(state.isInputEnrolled(micA))
        XCTAssertTrue(state.isInputEnrolled(interfaceB))
        XCTAssertTrue(state.isEnrolled(appC))
        XCTAssertTrue(state.active.keys.allSatisfy { !state.isFileTrack($0) })

        // Stop only channel 1 of interfaceB: channel 2, micA, and appC keep running!
        let lanesB = state.inputChannelLanes(interfaceB)
        XCTAssertEqual(lanesB.count, 2)
        state.pipeline.stop(lanesB[0].id)
        await fulfillment(of: [oneStopped], timeout: 5)
        XCTAssertEqual(state.active.count, 3)
        XCTAssertTrue(state.isInputEnrolled(interfaceB))
        let captureB = try XCTUnwrap(lock.withLock { createdInputs[interfaceB.id] })
        XCTAssertEqual(captureB.discardedChannels, [0])
        XCTAssertEqual(captureB.stopCount, 0)

        // Stop everything cleanly
        state.stopAll()
        await fulfillment(of: [remainingStopped], timeout: 5)
        XCTAssertTrue(state.active.isEmpty)
        XCTAssertEqual(captureB.stopCount, 1)
        XCTAssertEqual(mockProcess.stopCount, 1)
    }

    @MainActor
    func testNativeLanguageDefaultsToSystemLanguage() {
        let defaults = UserDefaults.standard
        let savedNative = defaults.object(forKey: "nativeLanguage")
        let savedAllow = defaults.object(forKey: "allowNativeLanguageCaptions")
        defer {
            if let savedNative { defaults.set(savedNative, forKey: "nativeLanguage") }
            else { defaults.removeObject(forKey: "nativeLanguage") }
            if let savedAllow { defaults.set(savedAllow, forKey: "allowNativeLanguageCaptions") }
            else { defaults.removeObject(forKey: "allowNativeLanguageCaptions") }
        }
        defaults.removeObject(forKey: "nativeLanguage")
        defaults.removeObject(forKey: "allowNativeLanguageCaptions")

        let state = AppState(enumerateSources: { [] }, enumerateInputs: { [] })
        XCTAssertEqual(state.nativeLanguage, "")
        XCTAssertEqual(state.effectiveNativeLanguage, PatterLanguages.localTarget)
        XCTAssertTrue(state.allowNativeLanguageCaptions)

        state.nativeLanguage = "Japanese"
        XCTAssertEqual(state.effectiveNativeLanguage, "Japanese")
        XCTAssertEqual(PatterLanguages.effectiveNativeLanguage, "Japanese")

        state.allowNativeLanguageCaptions = false
        XCTAssertFalse(PatterLanguages.allowNativeLanguageCaptions)
    }

    func testMultilingualSwitchingGuardsAndBidirectionalRouting() {
        // Mixed same-script Latin must NOT be classified as pure English or suppressed.
        let enEs = InferenceResult(id: "m1", text: "I think maybe podemos hacerlo mañana", language: "English", languages: ["English"])
        XCTAssertFalse(RoutedInferenceWorker.isPurelyLanguage("English", in: enEs))
        XCTAssertNil(RoutedInferenceWorker.applyNativePolicy(enEs, native: "English", allowNativeCaptions: false, target: "English"))

        // Chinese + short Japanese kana must NOT skip translation when only Chinese is understood.
        let zhJa = InferenceResult(id: "m2", text: "我们明天下午三点在会议室见，はい。", language: "Chinese", languages: ["Chinese"])
        XCTAssertFalse(RoutedInferenceWorker.shouldSkip(zhJa, target: "zh-Hans", understood: ["Chinese"]))

        // Short phrases in understood languages skip translation cleanly.
        let shortEn = InferenceResult(id: "m3", text: "Okay!", language: "English", languages: ["English"])
        XCTAssertTrue(RoutedInferenceWorker.shouldSkip(shortEn, target: "zh-Hans", understood: ["English"]))
        XCTAssertFalse(RoutedInferenceWorker.shouldSkip(shortEn, target: "zh-Hans", understood: []))

        // Bidirectional routing flips target -> alternateTarget only for speech purely in target.
        let pureZh = InferenceResult(id: "b1", text: "今天下午三点我们开个短会。", language: "Chinese", languages: ["Chinese"])
        XCTAssertEqual(RoutedInferenceWorker.resolveTarget(for: pureZh, target: "zh-Hans", alternateTarget: "English"), "English")
        XCTAssertEqual(RoutedInferenceWorker.resolveTarget(for: shortEn, target: "zh-Hans", alternateTarget: "English"), "zh-Hans")
        let pureJa = InferenceResult(id: "b2", text: "明日の十時に会議室で会いましょう。", language: "Japanese", languages: ["Japanese"])
        XCTAssertEqual(RoutedInferenceWorker.resolveTarget(for: pureJa, target: "zh-Hans", alternateTarget: "English"), "zh-Hans")
        // Same-language alternate (e.g. zh-Hans -> zh-Hant) is ignored.
        XCTAssertEqual(RoutedInferenceWorker.resolveTarget(for: pureZh, target: "zh-Hans", alternateTarget: "zh-Hant"), "zh-Hans")

        // ASR coverage helper distinguishes Qwen3-ASR 30-language support from MT-only languages.
        XCTAssertTrue(PatterLanguages.isASRSupported("zh-Hans"))
        XCTAssertTrue(PatterLanguages.isASRSupported("English"))
        XCTAssertTrue(PatterLanguages.isASRSupported("Japanese"))
        XCTAssertFalse(PatterLanguages.isASRSupported("Ukrainian"))
        XCTAssertFalse(PatterLanguages.isASRSupported("Hebrew"))
    }

    func testLanguageAliasesSingleLetterChineseCompoundsAndNonEnglishCompanionDisplay() {
        XCTAssertEqual(RoutedInferenceWorker.resolveTarget(
            for: InferenceResult(id: "c1", text: "买了一件T恤，去A座开会。", language: "Chinese", languages: ["Chinese"]),
            target: "zh-Hans", alternateTarget: "English"
        ), "English")
        XCTAssertEqual(TranslationTarget("zh-Hant").chineseOriginal("买了一件T恤，去A座开会。", language: "Chinese"),
                       "買了一件T恤，去A座開會。")
        XCTAssertEqual(TranslationTarget("zh-Hant").displayUnderstood(
            "图书馆准备开门。La bibliothèque est ouverte.",
            language: nil,
            observed: ["Chinese", "French"]
        ), "圖書館準備開門。La bibliothèque est ouverte.")
        XCTAssertTrue(RoutedInferenceWorker.isPurelyLanguage(
            "en_US",
            in: InferenceResult(id: "e1", text: "The public library is open today.", language: "en-GB", languages: ["English"])
        ))
        XCTAssertTrue(RoutedInferenceWorker.shouldSkip(
            InferenceResult(id: "n1", text: "Okay!", language: "tl", languages: ["Tagalog"]),
            target: "zh-Hans",
            understood: ["Filipino"]
        ))
        XCTAssertTrue(RoutedInferenceWorker.shouldSkip(
            InferenceResult(id: "n2", text: "Tusen takk skal du ha for hjelpen i dag.", language: "nb", languages: ["Norwegian Bokmål"]),
            target: "zh-Hans",
            understood: ["Norwegian"]
        ))
    }
}
