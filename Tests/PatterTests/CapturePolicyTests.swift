import CoreAudio
import XCTest
@testable import CaptureKit
@testable import Patter

/// Every hardware factory in this suite is injected. No process tap is created.
final class CapturePolicyTests: XCTestCase {
    private func source(_ id: UInt32) -> AudioProcessSource {
        AudioProcessSource(objectID: id, pid: -1, processStart: 42, bundleID: "test.patter.privacy.\(id)",
                           name: "Synthetic \(id)", isRunningOutput: true)
    }

    @MainActor
    func testPermissionDenialRevokesOtherPreparingTapsAndPreservesFile() async throws {
        let peerStarted = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let peerRevoked = expectation(description: "peer cancelled at input")
        let pipeline = LivePipeline { source, permit, _ in
            if source.id == 1 {
                guard peerStarted.wait(timeout: .now() + 3) == .success else { throw CancellationError() }
                throw AudioCaptureError.permission("Synthetic tap", kAudioDevicePermissionsError)
            }
            peerStarted.signal()
            _ = resume.wait(timeout: .now() + 5)
            XCTAssertTrue(permit.isCancelled)
            peerRevoked.fulfill()
            throw CancellationError()
        }
        defer { resume.signal(); pipeline.shutdown() }
        let temp = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: temp) }
        try RemoteEndpoint.wav(Array(repeating: 0, count: 160_000)).write(to: temp)
        let fileReady = expectation(description: "file started")
        let denied = expectation(description: "permission reported")
        var stops = Set<UInt64>()
        pipeline.onEvent = { event in
            switch event {
            case .started(77, _, _): fileReady.fulfill()
            case let .stopped(id, _): stops.insert(id)
            case .sessionFailure: denied.fulfill()
            default: break
            }
        }
        pipeline.startFile(temp, id: 77, models: ModelLibrary.root, translation: nil)
        await fulfillment(of: [fileReady], timeout: 3)
        pipeline.start([source(1), source(2)], models: ModelLibrary.root, translation: nil)
        await fulfillment(of: [denied], timeout: 4)
        XCTAssertEqual(stops, [1, 2])
        resume.signal()
        await fulfillment(of: [peerRevoked], timeout: 3)
    }

    @MainActor
    func testBlockedSetupTimesOutAndLateReturnCannotStart() async throws {
        let release = DispatchSemaphore(value: 0)
        let timeout = expectation(description: "startup timeout reported")
        let retired = expectation(description: "expired input revoked")
        let pipeline = LivePipeline(startupTimeout: 0.1) { _, permit, _ in
            _ = release.wait(timeout: .now() + 3)
            XCTAssertTrue(permit.isCancelled)
            retired.fulfill()
            throw CancellationError()
        }
        defer { release.signal(); pipeline.shutdown() }
        pipeline.onEvent = { event in
            switch event {
            case .started: XCTFail("Timed-out source was published")
            case .sessionFailure: timeout.fulfill()
            default: break
            }
        }
        pipeline.start([source(3)], models: ModelLibrary.root, translation: nil)
        await fulfillment(of: [timeout], timeout: 3)
        release.signal()
        await fulfillment(of: [retired], timeout: 3)
    }

    @MainActor
    func testSystemMonitoringUpdatesTrayWithoutShowingEmptyCaptions() async throws {
        let scanned = expectation(description: "system snapshot read")
        let state = AppState(enumerateSources: { scanned.fulfill(); return [] })
        let device = UUID()
        state.remoteConfiguration = RemoteConfiguration(stages: StageLocations(asr: device, mt: device))
        state.includeSystem = true
        var visibility = [(tracking: Bool, overlay: Bool)]()
        state.onActivity = { visibility.append((state.running, $0)) }
        defer { state.onActivity = nil }
        state.start()
        await fulfillment(of: [scanned], timeout: 3)
        XCTAssertTrue(state.monitoringSystem)
        XCTAssertTrue(state.active.isEmpty)
        XCTAssertTrue(visibility.contains { $0.tracking && !$0.overlay })
        let emit = try XCTUnwrap(state.pipeline.onEvent)
        emit(.sessionFailure("Fixture stopped"))
        XCTAssertFalse(state.running)
        XCTAssertEqual(visibility.last?.tracking, false)
        XCTAssertEqual(visibility.last?.overlay, false)
    }

    @MainActor
    func testExcludingEnrolledSourceRejectsPendingUIEvents() async throws {
        let defaults = UserDefaults.standard
        let keys = ["excludedSources", "preferredAudioApps"]
        let previous = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        let preparing = expectation(description: "source preparing")
        let cancelled = expectation(description: "pending input revoked")
        let release = DispatchSemaphore(value: 0)
        let pipeline = LivePipeline { _, gate, _ in
            preparing.fulfill()
            _ = release.wait(timeout: .now() + 4)
            XCTAssertTrue(gate.isCancelled)
            cancelled.fulfill()
            throw CancellationError()
        }
        defer { release.signal(); pipeline.shutdown() }
        let state = AppState(pipeline: pipeline, enumerateSources: { [] }, saveTranscripts: { false })
        let device = RemoteProfile(name: "Fixture", baseURL: try RemoteProfile.address("http://127.0.0.1:1"))
        state.remoteConfiguration = RemoteConfiguration(devices: [device], stages: StageLocations(asr: device.id, mt: device.id))
        let item = source(4)
        state.blocked.remove(item.bundleID)
        state.start([item])
        await fulfillment(of: [preparing], timeout: 3)
        let emit = try XCTUnwrap(pipeline.onEvent)
        emit(.started(4, 10, "Fixture"))
        state.exclude(item)
        let line = Caption(id: .init(source: 4, epoch: 10, segment: 1), sourceID: 4, source: "Fixture",
                           start: 0, end: 100, text: "Late result", translation: nil)
        emit(.preview(line))
        emit(.caption(line))
        XCTAssertTrue(state.captions.isEmpty)
        XCTAssertNil(state.latest[4])
        release.signal()
        await fulfillment(of: [cancelled], timeout: 3)
    }
}
