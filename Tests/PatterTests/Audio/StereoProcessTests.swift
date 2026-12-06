import AVFAudio
import CoreAudio
import XCTest
@testable import CaptureKit
@testable import Patter

/// Runs on the capture consumer queue. No Core Audio device opens in these tests.
private final class SyntheticStereoTap: ProcessAudioInput, @unchecked Sendable {
    private let lock = NSLock()
    private var lanes = [[CapturedPCM](), [CapturedPCM]()]
    private var ignored = Set<Int>()
    private var stops = 0
    var failure: AudioCaptureError? { nil }
    var stopCount: Int { lock.withLock { stops } }
    var discarded: Set<Int> { lock.withLock { ignored } }

    func fill(_ input: [[Float]]) {
        let origin = AudioGetCurrentHostTime()
        lock.withLock {
            for (index, samples) in input.enumerated() {
                for start in stride(from: 0, to: samples.count, by: 1024) {
                    let time = origin + AudioConvertNanosToHostTime(UInt64(start) * 62_500)
                    lanes[index].append(CapturedPCM(samples: Array(samples[start..<min(start + 1024, samples.count)]),
                        sampleRate: 16_000, hostTime: time, sampleStart: UInt64(start), droppedFrames: 0))
                }
            }
        }
    }
    func read(maxFrames: Int, channel: Int) -> CapturedPCM? {
        lock.withLock {
            guard stops == 0, !ignored.contains(channel), !lanes[channel].isEmpty else { return nil }
            return lanes[channel].removeFirst()
        }
    }
    func discardChannel(_ channel: Int) { lock.withLock { ignored.insert(channel); lanes[channel].removeAll() } }
    func stop() { lock.withLock { stops += 1 } }
}

final class StereoProcessTests: XCTestCase {
    private func source(chrome: Bool = false) -> AudioProcessSource {
        AudioProcessSource(objectID: 81, pid: -1, processStart: 999,
                           bundleID: chrome ? "com.google.Chrome" : "test.patter.stereo",
                           name: "Synthetic Stereo", isRunningOutput: true)
    }

    @MainActor
    func testChromeLeaseSurvivesStoppingFirstChannel() async throws {
        let defaults = UserDefaults.standard
        let preferred = defaults.object(forKey: "preferredAudioApps")
        defer {
            if let preferred { defaults.set(preferred, forKey: "preferredAudioApps") }
            else { defaults.removeObject(forKey: "preferredAudioApps") }
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tap = SyntheticStereoTap()
        let created = expectation(description: "one hardware factory call")
        let pipeline = LivePipeline { _, _, stereo in
            XCTAssertTrue(stereo)
            created.fulfill()
            return tap
        }
        defer { pipeline.shutdown() }
        let state = AppState(pipeline: pipeline, chromeLeaseDirectory: folder, enumerateSources: { [] })
        let remote = RemoteProfile(name: "Fixture", baseURL: try RemoteProfile.address("http://127.0.0.1:1"))
        state.remoteConfiguration = RemoteConfiguration(devices: [remote], stages: .init(asr: remote.id, mt: remote.id))
        let process = source(chrome: true)
        state.blocked.removeAll()
        XCTAssertFalse(state.independentChannels(process))
        state.setIndependentChannels(true, for: process)
        let stops = expectation(description: "both lanes stop")
        stops.expectedFulfillmentCount = 2
        let leftStop = expectation(description: "left stopped")
        let bothStarted = expectation(description: "both lanes starting from one tap")
        bothStarted.expectedFulfillmentCount = 2
        let receive = try XCTUnwrap(pipeline.onEvent)
        pipeline.onEvent = { event in
            receive(event)
            switch event {
            case .started: bothStarted.fulfill()
            case let .stopped(id, _):
                if id == UInt64(process.id) { leftStop.fulfill() }
                stops.fulfill()
            default: break
            }
        }
        state.start([process])
        await fulfillment(of: [created, bothStarted], timeout: 3)
        XCTAssertEqual(state.active.count, 2)
        XCTAssertTrue(state.isEnrolled(process))
        XCTAssertThrowsError(try BrowserCaptureLease.acquireTab(in: folder))
        pipeline.stop(UInt64(process.id))
        await fulfillment(of: [leftStop], timeout: 3)
        XCTAssertEqual(tap.discarded, [0])
        XCTAssertEqual(tap.stopCount, 0)
        XCTAssertTrue(state.isEnrolled(process))
        XCTAssertEqual(state.channelLanes(process).map(\.channel), [1])
        XCTAssertThrowsError(try BrowserCaptureLease.acquireTab(in: folder))
        state.toggle(process)
        await fulfillment(of: [stops], timeout: 3)
        XCTAssertEqual(tap.stopCount, 1)
        XCTAssertFalse(state.isEnrolled(process))
        XCTAssertNoThrow(try BrowserCaptureLease.acquireTab(in: folder))
    }

    @MainActor
    func testStereoExclusionCancelsBothOldEpochs() async throws {
        let defaults = UserDefaults.standard
        let keys = ["excludedSources", "preferredAudioApps"]
        let previous = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        let tap = SyntheticStereoTap()
        let pipeline = LivePipeline { _, _, _ in tap }
        defer { pipeline.shutdown() }
        let state = AppState(pipeline: pipeline, enumerateSources: { [] }, saveTranscripts: { false })
        let remote = RemoteProfile(name: "Fixture", baseURL: try RemoteProfile.address("http://127.0.0.1:1"))
        state.remoteConfiguration = RemoteConfiguration(devices: [remote], stages: .init(asr: remote.id, mt: remote.id))
        let process = source()
        state.blocked.removeAll()
        state.setIndependentChannels(true, for: process)
        let started = expectation(description: "two lanes")
        started.expectedFulfillmentCount = 2
        let stopped = expectation(description: "two excluded lanes")
        stopped.expectedFulfillmentCount = 2
        var epochs = [UInt64: UInt64]()
        let receive = try XCTUnwrap(pipeline.onEvent)
        pipeline.onEvent = { event in
            receive(event)
            switch event {
            case let .started(id, epoch, _): epochs[id] = epoch; started.fulfill()
            case .stopped: stopped.fulfill()
            default: break
            }
        }
        state.start([process])
        await fulfillment(of: [started], timeout: 3)
        state.exclude(process)
        XCTAssertEqual(tap.stopCount, 1)
        for (id, epoch) in epochs {
            let caption = Caption(id: .init(source: id, epoch: epoch, segment: 0), sourceID: id, source: "",
                                  start: 0, end: 99, text: "Late excluded audio", translation: nil)
            receive(.preview(caption)); receive(.caption(caption))
        }
        XCTAssertTrue(state.captions.isEmpty)
        XCTAssertTrue(state.latest.isEmpty)
        await fulfillment(of: [stopped], timeout: 3)
    }

    @MainActor
    func testOverlappingStereoSpeechLabelsInProcessPipeline() async throws {
        guard let worker = ProcessInfo.processInfo.environment["PATTER_TEST_WORKER"] else {
            throw XCTSkip("Set PATTER_TEST_WORKER to run actual model inference with a synthetic process tap.")
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func voice(_ speaker: String, _ text: String) throws -> [Float] {
            let file = folder.appending(path: speaker + ".wav")
            let say = Process()
            say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            say.arguments = ["-v",speaker,"-o",file.path,"--file-format=WAVE","--data-format=LEI16@16000",text]
            try say.run(); say.waitUntilExit()
            let audio = try AVAudioFile(forReading: file, commonFormat: .pcmFormatFloat32, interleaved: false)
            let out = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)))
            try audio.read(into: out)
            return Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength))) + [Float](repeating: 0, count: 16_000)
        }
        let tap = SyntheticStereoTap()
        tap.fill([try voice("Samantha", "The library is open today."), try voice("Daniel", "The train will arrive at noon.")])
        let created = expectation(description: "exactly one process tap")
        let pipeline = LivePipeline(executable: URL(fileURLWithPath: worker)) { _, _, stereo in
            XCTAssertTrue(stereo)
            created.fulfill()
            return tap
        }
        defer { pipeline.shutdown() }
        let final = expectation(description: "independent transcripts")
        final.expectedFulfillmentCount = 2
        var captions = [UInt64: Caption]()
        pipeline.onEvent = { event in
            if case let .issue(message) = event { XCTFail(message) }
            if case let .caption(line) = event, captions[line.sourceID] == nil {
                captions[line.sourceID] = line
                final.fulfill()
            }
        }
        let process = source()
        pipeline.start([process], models: ModelLibrary.root, translation: nil, stereoSources: [process.id])
        await fulfillment(of: [created, final], timeout: 25)
        let lanes = ProcessAudioLane.lanes(for: process.id, stereo: true)
        let left = try XCTUnwrap(captions[lanes[0].id]), right = try XCTUnwrap(captions[lanes[1].id])
        XCTAssertTrue(left.text.localizedCaseInsensitiveContains("library"))
        XCTAssertFalse(left.text.localizedCaseInsensitiveContains("train"))
        XCTAssertTrue(right.text.localizedCaseInsensitiveContains("train"))
        XCTAssertFalse(right.text.localizedCaseInsensitiveContains("library"))
        XCTAssertEqual(left.speakerTurns.first?.speakers, [1])
        XCTAssertEqual(right.speakerTurns.first?.speakers, [2])
        XCTAssertEqual(left.timelineOrigin, right.timelineOrigin)
        XCTAssertLessThan(max(left.start,right.start), min(left.end,right.end))
        pipeline.shutdown()
        XCTAssertEqual(tap.stopCount, 1)
    }
}
