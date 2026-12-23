import CoreAudio
import XCTest
@testable import CaptureKit
@testable import Patter

private final class FakeMusicFilter: AudioMusicFilter, @unchecked Sendable {
    private let lock = NSLock()
    private let onChange: (Bool) -> Void
    private var suppressed = false
    private var finished = false
    private(set) var fedSampleCount = 0

    init(onChange: @escaping (Bool) -> Void) { self.onChange = onChange }
    var isSuppressed: Bool { lock.withLock { suppressed } }
    var isFinished: Bool { lock.withLock { finished } }
    func setSuppressed(_ value: Bool) {
        let changed = lock.withLock { () -> Bool in
            guard suppressed != value else { return false }
            suppressed = value
            return true
        }
        if changed { onChange(value) }
    }
    func feed(_ samples: [Float]) { lock.withLock { fedSampleCount += samples.count } }
    func shouldSuppress(isDraft: Bool) -> Bool { lock.withLock { suppressed } }
    func finish() { lock.withLock { finished = true } }
}

private final class FakeCapture: ProcessAudioInput, @unchecked Sendable {
    private let lock = NSLock()
    private var broken: AudioCaptureError?
    private var stops = 0
    private let slow: DispatchSemaphore?
    init(slow: DispatchSemaphore? = nil) { self.slow = slow }
    var failure: AudioCaptureError? { lock.withLock { broken } }
    var stopped: Bool { lock.withLock { stops > 0 } }
    func fail(_ error: AudioCaptureError) { lock.withLock { broken = error } }
    func read(maxFrames: Int, channel: Int) -> CapturedPCM? { nil }
    func discardChannel(_ channel: Int) {}
    func stop() { _ = slow?.wait(timeout: .now() + 5); lock.withLock { stops += 1 } }
}

/// A Mac whose apps, power claims and clock the test controls.
private final class FakeMac: @unchecked Sendable {
    private let lock = NSLock()
    private var apps: [AudioProcessSource] = []
    private var claims = Set<String>()
    private var claimReads = 0
    private var time: TimeInterval = 1000
    private var catalogs: UInt32 = 0
    private var listener: (@Sendable () -> Void)?
    private var captures: [UInt32: [FakeCapture]] = [:]
    /// When set, catalogs and releasing a capture wait for a signal.
    var slowCatalog: DispatchSemaphore?
    var slowRelease: DispatchSemaphore?

    var playing: [AudioProcessSource] {
        get { lock.withLock { apps } }
        set { lock.withLock { apps = newValue } }
    }
    var awake: Set<String> {
        get { lock.withLock { claims } }
        set { lock.withLock { claims = newValue } }
    }
    var now: TimeInterval {
        get { lock.withLock { time } }
        set { lock.withLock { time = newValue } }
    }
    func readClaims() -> Set<String> { lock.withLock { claimReads += 1; return claims } }
    var timesLooked: Int { lock.withLock { claimReads } }
    static let marker: UInt32 = 900_000
    var nextMarker: UInt32 { lock.withLock { Self.marker + catalogs + 1 } }
    /// Each catalog ends with a silent process that numbers it.
    func catalog() -> [AudioProcessSource] {
        let catalog = lock.withLock {
            catalogs += 1
            return apps + [AudioProcessSource(objectID: Self.marker + catalogs, pid: 1, processStart: 1, bundleID: "", name: "", isRunningOutput: false)]
        }
        _ = slowCatalog?.wait(timeout: .now() + 5)
        return catalog
    }
    func observe(_ changed: @escaping @Sendable () -> Void) -> AnyObject {
        lock.withLock { listener = changed }
        changed()
        return NSObject()
    }
    func report() { lock.withLock { listener }?() }
    func capture(_ source: UInt32) -> FakeCapture {
        let capture = FakeCapture(slow: slowRelease)
        lock.withLock { captures[source, default: []].append(capture) }
        return capture
    }
    func captures(of source: UInt32) -> [FakeCapture] { lock.withLock { captures[source] ?? [] } }
}

/// Playback, power claims, time and capture are all injected. No process tap is created.
final class AutomaticCaptionsTests: XCTestCase {
    private let mac = FakeMac()
    private var folder: URL!
    private var saved: [String: Any?] = [:]

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        for key in ["automaticCaptions", "automaticCaptionRules", "skipAutomaticMusic", "preferSystemAudio", "preferredAudioApps", "excludedSources"] {
            saved[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
    override func tearDown() {
        for (key, value) in saved {
            if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Sound comes from a helper, as in every browser.
    private func app(_ id: UInt32, _ bundle: String, category: String? = nil, microphone: Bool = false,
                     processName: String = "") -> AudioProcessSource {
        AudioProcessSource(objectID: id, pid: Int32(id) + 40_000, processStart: 7, bundleID: bundle + ".helper", name: bundle,
                           isRunningOutput: true, isRunningInput: microphone,
                           application: AudioApplication(bundleID: bundle, name: bundle, category: category),
                           processName: processName)
    }
    private var browser: AudioProcessSource { app(1, "test.Browser") }

    @MainActor private func makeState(enabled: Bool = true) throws -> AppState {
        let mac = self.mac
        let state = AppState(pipeline: LivePipeline { source, _, _ in mac.capture(source.id) }, chromeLeaseDirectory: folder,
                             enumerateSources: { mac.catalog() }, enumerateInputs: { [] }, readDisplayWake: { mac.readClaims() },
                             observePlayback: { mac.observe($0) }, clock: { mac.now }, saveTranscripts: { false })
        let remote = RemoteProfile(name: "Fixture", baseURL: try RemoteProfile.address("http://127.0.0.1:1"))
        state.remoteConfiguration = RemoteConfiguration(devices: [remote], stages: .init(asr: remote.id, mt: remote.id))
        addTeardownBlock { @MainActor in state.setAutomaticCaptions(false); state.pipeline.shutdown() }
        if enabled { state.setAutomaticCaptions(true) }
        return state
    }
    @MainActor private func eventually(_ message: String, file: StaticString = #filePath, line: UInt = #line,
                                       _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(3)) }
        XCTAssertTrue(condition(), message, file: file, line: line)
    }
    /// Announce a change and wait until Patter has acted on a catalog read after it.
    @MainActor private func play(_ apps: [AudioProcessSource], awake: Set<String> = [], after seconds: TimeInterval = 0,
                                 _ state: AppState) async {
        mac.playing = apps; mac.awake = awake; mac.now += seconds
        let marker = mac.nextMarker
        mac.report()
        await eventually("The catalog was not read.") { state.sources.contains { $0.id >= marker } }
        // Let the pipeline report the captures this started or stopped.
        await eventually("A capture is still starting.") { state.starting.isEmpty }
    }
    private func caption(_ text: String, source: UInt64, epoch: UInt64, segment: UInt64 = 1) -> Caption {
        Caption(id: .init(source: source, epoch: epoch, segment: segment), sourceID: source, source: "Fixture",
                start: 0, end: 100, text: text, translation: nil)
    }
    /// Deliver recognized words the way the pipeline does.
    @MainActor private func speak(_ text: String, segment: UInt64 = 1, in source: UInt64, _ state: AppState, epoch: UInt64) throws {
        try XCTUnwrap(state.pipeline.onEvent)(.preview(caption(text, source: source, epoch: epoch, segment: segment)))
    }
    @MainActor private func trackEpochs(_ state: AppState) throws -> () -> UInt64 {
        let receive = try XCTUnwrap(state.pipeline.onEvent)
        let epoch = Latest()
        state.pipeline.onEvent = { event in
            if case let .started(_, value, _) = event { epoch.value = value }
            receive(event)
        }
        return { epoch.value }
    }
    private final class Latest: @unchecked Sendable { var value: UInt64 = 0 }

    @MainActor func testVideoStartsAndEndsCaptionsWithoutChoosingASource() async throws {
        let state = try makeState()
        let epoch = try trackEpochs(state)
        XCTAssertFalse(state.running, "Waiting leaves languages and models editable.")
        await play([browser], awake: ["test.Browser"], state)
        XCTAssertEqual(Array(state.active.keys), [1])
        XCTAssertTrue(state.selected.isEmpty)
        XCTAssertEqual(state.captionLanes, [], "Nothing to read yet, so nothing covers the video.")
        try speak("Hello", in: 1, state, epoch: epoch())
        XCTAssertEqual(state.captionLanes, [1])

        await play([], after: 5, state)
        XCTAssertEqual(state.active.count, 1, "A pause keeps the captions.")
        await play([], after: 30, state)
        await eventually("Captions outlived the video.") { state.active.isEmpty }
        XCTAssertTrue(state.automaticCaptions)
        XCTAssertFalse(state.running)
        XCTAssertTrue(mac.captures(of: 1).allSatisfy(\.stopped))
        XCTAssertNil(state.issue)
    }

    @MainActor func testVideoClaimThatFollowsTheSoundNeedsNoFurtherEvent() async throws {
        let state = try makeState()
        await play([browser], state)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(state.running, "Sound alone may be anything.")
        let catalogs = mac.nextMarker
        mac.awake = ["test.Browser"]
        await eventually("The claim went unnoticed.") { !state.active.isEmpty }
        XCTAssertEqual(mac.nextMarker, catalogs, "Looking again must not cost another tour of Core Audio.")
    }

    @MainActor func testStopHoldsThisPlaybackAndTheNextStartsAgain() async throws {
        let state = try makeState()
        await play([browser], awake: ["test.Browser"], state)
        state.stopAll()
        await eventually("Stop did not stop.") { state.active.isEmpty }
        await play([browser], awake: ["test.Browser"], after: 60, state)
        XCTAssertTrue(state.active.isEmpty)
        XCTAssertTrue(state.holdingPlayback)
        XCTAssertTrue(state.automaticCaptions, "Stop is for this video, not for the mode.")
        await play([], after: 1, state)
        await play([], after: 30, state)
        XCTAssertFalse(state.holdingPlayback)
        await play([browser], awake: ["test.Browser"], after: 1, state)
        XCTAssertEqual(state.active.count, 1)
    }

    @MainActor func testStopCoversACallThatIsAboutToStart() async throws {
        let state = try makeState()
        let meeting = app(3, "test.Meeting", microphone: true)
        await play([browser], awake: ["test.Browser"], state)
        await play([browser, meeting], awake: ["test.Browser"], after: 1, state)
        state.stopAll()
        await eventually("Stop did not stop.") { state.active.isEmpty }
        await play([browser, meeting], awake: ["test.Browser"], after: 5, state)
        XCTAssertFalse(state.running)
    }

    @MainActor func testVideoStartingWhileTheCatalogIsReadIsNotMissed() async throws {
        let state = try makeState()
        await play([], state)
        let gate = DispatchSemaphore(value: 0)
        mac.slowCatalog = gate
        let marker = mac.nextMarker
        mac.report()
        await eventually("The catalog was not read.") { mac.nextMarker > marker }
        // This read already took its snapshot. The video belongs to the next one.
        mac.playing = [browser]; mac.awake = ["test.Browser"]
        mac.report()
        try await Task.sleep(for: .milliseconds(50))
        mac.slowCatalog = nil
        gate.signal()
        await eventually("The video was missed.") { !state.active.isEmpty }
    }

    @MainActor func testVideoResumingBeforeTheOldCaptureIsGoneStartsOnce() async throws {
        let state = try makeState()
        let release = DispatchSemaphore(value: 0)
        mac.slowRelease = release
        await play([browser], awake: ["test.Browser"], state)
        mac.slowRelease = nil
        await play([], after: 1, state)
        await play([], after: 30, state)
        await play([browser], awake: ["test.Browser"], after: 1, state)
        XCTAssertEqual(mac.captures(of: 1).count, 1, "The first capture is still letting go.")
        release.signal()
        await eventually("The old capture stayed.") { mac.captures(of: 1)[0].stopped && state.active.isEmpty }
        await play([browser], awake: ["test.Browser"], after: 1, state)
        XCTAssertEqual(mac.captures(of: 1).count, 2)
        XCTAssertEqual(state.active.count, 1)
        XCTAssertNil(state.issue)
    }

    @MainActor func testUncheckingTheSourceHoldsOnlyThatSource() async throws {
        let state = try makeState()
        await play([browser, app(2, "test.Player", category: "public.app-category.video")], awake: ["test.Browser", "test.Player"], state)
        XCTAssertEqual(state.active.count, 2)
        state.toggle(browser)
        await eventually("Unchecking did not stop the source.") { state.active.count == 1 }
        await play([browser, app(2, "test.Player", category: "public.app-category.video")], awake: ["test.Browser", "test.Player"], after: 5, state)
        XCTAssertEqual(Array(state.active.keys), [2])
    }

    @MainActor func testCallNeedsMicrophoneAndSoundAndMusicNeverCounts() async throws {
        let state = try makeState()
        let meeting = app(3, "test.Meeting", microphone: true)
        let music = app(4, "test.Music", category: "public.app-category.music")
        await play([meeting, music], awake: ["test.Music"], state)
        XCTAssertFalse(state.running, "A chime when joining is not yet a call.")
        await play([meeting, music], awake: ["test.Music"], after: 2, state)
        XCTAssertEqual(Array(state.active.keys), [3])
    }

    @MainActor func testStartCaptionsWhateverIsPlaying() async throws {
        let state = try makeState()
        XCTAssertTrue(state.canStart)
        XCTAssertFalse(state.hasSelectedSources)
        await play([], state)
        state.start()
        XCTAssertNotNil(state.issue)
        XCTAssertFalse(state.running)

        await play([browser], after: 60, state)
        XCTAssertFalse(state.running)
        state.start()
        XCTAssertNil(state.issue)
        await eventually("Start did nothing.") { state.active.count == 1 }
        XCTAssertEqual(state.captionLanes, [1], "The user asked, so show that Patter is listening.")
        XCTAssertTrue(state.selected.isEmpty)
        await play([], after: 1, state)
        await play([], after: 30, state)
        await eventually("Captions outlived the sound.") { state.active.isEmpty }
    }

    @MainActor func testLockedScreenEndsCaptureAndUnlockingResumesIt() async throws {
        let state = try makeState()
        let film = app(2, "test.Player", category: "public.app-category.video")
        await play([browser, film], awake: ["test.Browser", "test.Player"], state)
        state.toggle(browser)
        await eventually("Unchecking did not stop the source.") { state.active.count == 1 }
        state.suspendCapture()
        await eventually("The lock did not end capture.") { state.active.isEmpty }
        mac.now += 5
        mac.report()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(state.running, "Nothing starts behind the lock screen.")
        XCTAssertTrue(state.automaticCaptions)

        state.resumeAutomaticCaptions()
        await eventually("Unlocking did not resume the film.") { state.active.keys.contains(2) }
        await play([browser, film], awake: ["test.Browser", "test.Player"], after: 1, state)
        XCTAssertEqual(Array(state.active.keys), [2], "The user stopped the other one before.")
    }

    @MainActor func testBrokenCaptureReconnectsQuietlyAndReportsOnlyARealFault() async throws {
        let state = try makeState()
        await play([browser], awake: ["test.Browser"], state)
        for delay in AutomaticPlayback.retries {
            let attempts = mac.captures(of: 1).count
            mac.captures(of: 1).last?.fail(.formatChanged)
            await eventually("The broken capture stayed.") { state.active.isEmpty }
            XCTAssertNil(state.issue, "Connecting headphones is not a problem to report.")
            await play([browser], awake: ["test.Browser"], after: delay, state)
            XCTAssertEqual(mac.captures(of: 1).count, attempts + 1)
            XCTAssertEqual(state.active.count, 1)
        }
        mac.captures(of: 1).last?.fail(.formatChanged)
        await eventually("The fault went unreported.") { state.issue != nil }
        await play([browser], awake: ["test.Browser"], after: 20, state)
        XCTAssertTrue(state.active.isEmpty)
    }

    @MainActor func testQuittingTheAppIsNotAFault() async throws {
        let state = try makeState()
        await play([browser], awake: ["test.Browser"], state)
        mac.playing = []
        mac.captures(of: 1).last?.fail(.sourceChanged)
        await eventually("The capture outlived its app.") { state.active.isEmpty }
        await play([], after: 2, state)
        XCTAssertNil(state.issue)
        XCTAssertEqual(mac.captures(of: 1).count, 1)
    }

    @MainActor func testSourceCaptionedByHandStaysWithTheUser() async throws {
        let state = try makeState()
        await play([browser], state)
        state.toggle(browser)
        state.start()
        await eventually("The chosen source did not start.") { state.active.count == 1 }
        await play([browser], awake: ["test.Browser"], after: 5, state)
        let looked = mac.timesLooked
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(mac.timesLooked, looked, "There is nothing to decide, so nothing to keep looking for.")
        await play([], after: 5, state)
        await play([], after: 300, state)
        XCTAssertEqual(state.active.count, 1, "Only the user ends what the user started.")
        XCTAssertEqual(mac.captures(of: 1).count, 1)
        mac.captures(of: 1).last?.fail(.formatChanged)
        await eventually("A fault in a chosen source went unreported.") { state.issue != nil }
    }

    @MainActor func testStoppingAChosenSourceDoesNotHandItOver() async throws {
        let state = try makeState()
        await play([browser], awake: [], state)
        for stop in [{ state.stopAll() }, { state.toggle(self.browser) }] {
            if state.selected.isEmpty { state.toggle(browser) }
            state.start()
            await eventually("The chosen source did not start.") { state.active.count == 1 }
            await play([browser], awake: ["test.Browser"], after: 5, state)
            let captures = mac.captures(of: 1).count
            stop()
            await eventually("The source did not stop.") { mac.captures(of: 1).allSatisfy(\.stopped) && state.active.isEmpty }
            await play([browser], awake: ["test.Browser"], after: 5, state)
            XCTAssertFalse(state.running)
            XCTAssertEqual(mac.captures(of: 1).count, captures, "The video still plays, but the user is done with it.")
        }
    }

    @MainActor func testStoppingSystemAudioAlsoCoversWhatWasUnchecked() async throws {
        let state = try makeState()
        let film = app(2, "test.Player", category: "public.app-category.video")
        state.includeSystem = true
        await play([browser, film], awake: ["test.Browser", "test.Player"], after: 0, state)
        state.stopAll()
        await eventually("Stop did not stop.") { state.active.isEmpty }
        await play([], after: 1, state)
        await play([], after: 31, state)
        state.start()
        XCTAssertTrue(state.monitoringSystem)
        await play([browser, film], awake: ["test.Browser", "test.Player"], after: 1, state)
        XCTAssertEqual(state.active.count, 2)
        state.toggle(film)
        await eventually("Unchecking did not stop the source.") { state.active.count == 1 }
        state.stopAll()
        await eventually("Stop did not stop.") { state.active.isEmpty }
        await play([browser, film], awake: ["test.Browser", "test.Player"], after: 1, state)
        XCTAssertFalse(state.running)
    }

    @MainActor func testRulesCoverTheWholeAppAndTakeEffectWhileItPlays() async throws {
        let state = try makeState()
        let podcast = app(5, "test.Podcasts", category: "public.app-category.music")
        state.setAutomaticRule(.always, for: "test.Podcasts")
        await play([podcast], state)
        await play([podcast], after: 2, state)
        XCTAssertEqual(Array(state.active.keys), [5])
        XCTAssertEqual(state.automaticApplications.map(\.bundleID), ["test.Podcasts"])
        state.setAutomaticRule(.never, for: "test.Podcasts")
        await eventually("Never did not end the captions.") { state.active.isEmpty }
        await play([podcast], after: 10, state)
        XCTAssertFalse(state.running)
        XCTAssertFalse(state.holdingPlayback, "It is not waiting to resume.")
        state.setAutomaticRule(.always, for: "test.Podcasts")
        await play([podcast], after: 3, state)
        await play([podcast], after: 3, state)
        XCTAssertEqual(state.active.count, 1, "The new rule outweighs the earlier stop.")

        XCTAssertEqual(try makeState(enabled: false).automaticRules, ["test.Podcasts": .always], "Rules outlive the app.")
        state.setAutomaticRule(nil, for: "test.Podcasts")
        XCTAssertTrue(try makeState(enabled: false).automaticRules.isEmpty)
    }

    @MainActor func testExcludedAppsStayExcluded() async throws {
        let state = try makeState()
        state.setAutomaticRule(.always, for: "test.Browser")
        state.blocked = ["test.Browser"]
        await play([browser], awake: ["test.Browser"], state)
        await play([browser], awake: ["test.Browser"], after: 10, state)
        XCTAssertFalse(state.running)
        state.start()
        XCTAssertFalse(state.running)
    }

    @MainActor func testTurningTheModeOffEndsOnlyWhatItStarted() async throws {
        let state = try makeState()
        let chosen = app(6, "test.Chosen")
        await play([chosen], state)
        state.toggle(chosen)
        state.start()
        await eventually("The chosen source did not start.") { state.active.count == 1 }
        await play([chosen, browser], awake: ["test.Browser"], after: 5, state)
        XCTAssertEqual(state.active.count, 2)
        state.setAutomaticCaptions(false)
        await eventually("The automatic source stayed.") { state.active.count == 1 }
        XCTAssertEqual(Array(state.active.keys), [6])
        XCTAssertFalse(UserDefaults.standard.bool(forKey: "automaticCaptions"))
    }

    @MainActor func testMissingModelsExplainThemselvesWithoutMovingTheWindow() async throws {
        let mac = self.mac
        let state = AppState(library: ModelLibrary(directory: folder), pipeline: LivePipeline { source, _, _ in mac.capture(source.id) },
                             chromeLeaseDirectory: folder, enumerateSources: { mac.catalog() }, enumerateInputs: { [] },
                             readDisplayWake: { mac.readClaims() }, observePlayback: { mac.observe($0) }, clock: { mac.now }, saveTranscripts: { false })
        state.remoteConfiguration = RemoteConfiguration()
        state.setAutomaticCaptions(true)
        XCTAssertFalse(state.automaticCaptions)
        XCTAssertEqual(state.page, .models, "The switch leads to what it needs.")
        XCTAssertNotNil(state.issue)

        // The model disappears later, while nobody is looking at the window.
        let remote = RemoteProfile(name: "Fixture", baseURL: try RemoteProfile.address("http://127.0.0.1:1"))
        state.remoteConfiguration = RemoteConfiguration(devices: [remote], stages: .init(asr: remote.id, mt: remote.id))
        state.setAutomaticCaptions(true)
        defer { state.setAutomaticCaptions(false); state.pipeline.shutdown() }
        state.remoteConfiguration = RemoteConfiguration()
        state.page = .transcript
        await play([browser], awake: ["test.Browser"], state)
        XCTAssertFalse(state.running)
        XCTAssertNotNil(state.issue)
        XCTAssertEqual(state.page, .transcript)
        state.issue = nil
        await play([browser], awake: ["test.Browser"], after: 10, state)
        XCTAssertNil(state.issue, "Say it once for each playback.")
    }

    @MainActor func testChromeTabCaptionsOutrankAutomaticOnes() async throws {
        let state = try makeState()
        let chrome = app(7, "com.google.Chrome")
        var tab: BrowserCaptureLease? = try .acquireTab(in: folder)
        XCTAssertNotNil(tab)
        await play([chrome], awake: ["com.google.Chrome"], state)
        XCTAssertFalse(state.running)
        XCTAssertNil(state.issue, "The user already reads this video's captions in the tab.")
        tab = nil
        await play([chrome], awake: ["com.google.Chrome"], after: 10, state)
        XCTAssertFalse(state.running, "Ending tab captions is not a request for other ones.")
        state.start()
        await eventually("Start did nothing.") { state.active.count == 1 }
        state.stopAll()
        await eventually("Stop did not stop.") { state.active.isEmpty }

        await play([], after: 1, state)
        await play([], after: 30, state)
        await play([chrome], awake: ["com.google.Chrome"], after: 1, state)
        XCTAssertEqual(Array(state.active.keys), [7])
        let folder = self.folder!
        let claimed = await Task.detached {
            (try? BrowserCaptureLease.claimTab(in: folder) { DispatchQueue.main.async { state.yieldChrome() } }) != nil
        }.value
        XCTAssertTrue(claimed, "Captions the user starts in a tab take over.")
        await eventually("Two captures of Chrome.") { state.active.isEmpty }
        await play([chrome], awake: ["com.google.Chrome"], after: 5, state)
        XCTAssertFalse(state.running)
    }

    @MainActor func testChromeCapturedByHandDoesNotYield() async throws {
        let state = try makeState()
        let chrome = app(7, "com.google.Chrome")
        await play([chrome], state)
        state.toggle(chrome)
        state.start()
        await eventually("The chosen source did not start.") { state.active.count == 1 }
        let folder = self.folder!
        let refused = await Task.detached {
            (try? BrowserCaptureLease.claimTab(in: folder) { DispatchQueue.main.async { state.yieldChrome() } }) == nil
        }.value
        XCTAssertTrue(refused)
        XCTAssertEqual(state.active.count, 1)
    }

    @MainActor func testAudioOnlyInVideoPlayerAndBuiltInMusicAppsDoNotAutoStart() async throws {
        let state = try makeState()
        let vlc = app(10, "org.videolan.vlc", category: "public.app-category.video", processName: "VLC")
        let netease = app(11, "com.netease.163music", category: nil, processName: "NeteaseMusic")
        // Audio-only in VLC (no display wake) and NetEase Music (even WITH display wake for lyrics/MV) stay idle.
        await play([vlc, netease], awake: ["com.netease.163music"], state)
        await play([vlc, netease], awake: ["com.netease.163music"], after: 5, state)
        XCTAssertFalse(state.running)

        // Playing an actual video in VLC claims display wake and starts automatically.
        await play([vlc, netease], awake: ["org.videolan.vlc", "com.netease.163music"], after: 1, state)
        XCTAssertEqual(Array(state.active.keys), [10])

        // Explicitly overriding a built-in music app with `.always` still works.
        state.setAutomaticRule(.always, for: "com.netease.163music")
        await play([vlc, netease], awake: ["org.videolan.vlc", "com.netease.163music"], after: 2, state)
        await play([vlc, netease], awake: ["org.videolan.vlc", "com.netease.163music"], after: 2, state)
        XCTAssertEqual(Set(state.active.keys), [10, 11])
    }

    @MainActor func testProcessNameBlacklistStopsAutomaticAndGlobalCaptureAndPersists() async throws {
        let state = try makeState()
        let player = app(12, "com.custom.MediaPlayer", category: nil, processName: "CustomMusicDaemon")
        await play([player], awake: ["com.custom.MediaPlayer"], state)
        XCTAssertEqual(Array(state.active.keys), [12])

        // Blacklist by process name (case-insensitive) immediately stops active automatic capture.
        XCTAssertTrue(state.setAutomaticRule(.never, forRuleInput: "custommusicdaemon"))
        await eventually("Process blacklist did not stop automatic captions.") { state.active.isEmpty }
        XCTAssertEqual(state.automaticBlacklist, ["process:custommusicdaemon"])
        await play([player], awake: ["com.custom.MediaPlayer"], after: 5, state)
        XCTAssertFalse(state.running)

        // Persists across AppState reloads.
        let reloaded = try makeState(enabled: false)
        XCTAssertEqual(reloaded.automaticRules["process:custommusicdaemon"], .never)

        // Global process-name exclusion also persists across reloads and blocks manual capture.
        XCTAssertTrue(state.excludeRule(rawInput: "mpv"))
        XCTAssertTrue(state.blocked.contains("process:mpv"))
        let reloadedBlocked = try makeState(enabled: false)
        XCTAssertTrue(reloadedBlocked.blocked.contains("process:mpv"))

        // Case-insensitive rule deduplication prevents conflicting duplicate entries.
        XCTAssertTrue(state.setAutomaticRule(.always, forRuleInput: "CustomMusicDaemon"))
        XCTAssertEqual(state.automaticRules.count, 1)
        XCTAssertEqual(state.automaticRule(forKey: "process:custommusicdaemon"), .always)
        XCTAssertTrue(state.excludeRule(rawInput: "MPV"))
        XCTAssertEqual(state.blocked.filter { $0.caseInsensitiveCompare("process:mpv") == .orderedSame }.count, 1)
    }

    @MainActor func testExcludeAndAllowWhilePlayingUpdatesAutomaticCaptionsImmediately() async throws {
        let state = try makeState()
        await play([browser], awake: ["test.Browser"], state)
        XCTAssertEqual(Array(state.active.keys), [1])

        state.exclude("test.Browser")
        await eventually("Excluding did not stop active automatic capture.") { state.active.isEmpty }
        XCTAssertFalse(state.holdingPlayback)

        // Allowing the app back while the video is still playing resumes automatic captions right away.
        state.allow("test.Browser")
        await eventually("Allowing excluded app did not resume automatic capture.") { Array(state.active.keys) == [1] }
    }

    @MainActor func testAutomaticMusicGateTracksSuppressionAndRespondsToToggle() async throws {
        let mac = self.mac
        let lock = NSLock()
        var filters: [FakeMusicFilter] = []
        let pipeline = LivePipeline(
            makeMusicFilter: { onChange in
                let filter = FakeMusicFilter(onChange: onChange)
                lock.withLock { filters.append(filter) }
                return filter
            },
            prepareCapture: { source, _, _ in mac.capture(source.id) }
        )
        let state = AppState(pipeline: pipeline, chromeLeaseDirectory: folder,
                             enumerateSources: { mac.catalog() }, enumerateInputs: { [] },
                             readDisplayWake: { mac.readClaims() }, observePlayback: { mac.observe($0) },
                             clock: { mac.now }, saveTranscripts: { false })
        let remote = RemoteProfile(name: "Fixture", baseURL: try RemoteProfile.address("http://127.0.0.1:1"))
        state.remoteConfiguration = RemoteConfiguration(devices: [remote], stages: .init(asr: remote.id, mt: remote.id))
        addTeardownBlock { @MainActor in state.setAutomaticCaptions(false); state.pipeline.shutdown() }
        state.setAutomaticCaptions(true)

        XCTAssertTrue(state.skipAutomaticMusic)
        let epoch = try trackEpochs(state)
        await play([browser], awake: ["test.Browser"], state)
        XCTAssertEqual(Array(state.active.keys), [1])
        let activeFilter = try XCTUnwrap(lock.withLock { filters.last })

        try speak("Intro", in: 1, state, epoch: epoch())
        XCTAssertEqual(state.captionLanes, [1])
        activeFilter.setSuppressed(true)
        await eventually("State did not reflect music suppression.") { state.isSkippingMusic }
        XCTAssertEqual(state.captionLanes, [])
        XCTAssertNil(state.latest[1])

        // Switching inference route re-attaches the music filter for the new epoch cleanly.
        state.pipeline.changeRoutes([1: try state.remoteConfiguration.route()])
        await eventually("Route switch did not create a fresh music filter.") { lock.withLock { filters.count } >= 2 }
        let postRouteFilter = try XCTUnwrap(lock.withLock { filters.last })
        postRouteFilter.setSuppressed(true)
        await eventually("Post-route music suppression did not update state.") { state.isSkippingMusic }

        // Turning off "Skip music" disables the live music filter and clears skipping state immediately.
        state.skipAutomaticMusic = false
        await eventually("Disabling skipAutomaticMusic did not release filter.") { !state.isSkippingMusic && postRouteFilter.isFinished }
        // A late classifier callback must not suppress the new filter in the same epoch.
        state.skipAutomaticMusic = true
        await eventually("Filter was not replaced.") { lock.withLock { filters.count } == 3 }
        postRouteFilter.setSuppressed(false)
        postRouteFilter.setSuppressed(true)
        // Drain the classifier queue and then the events it submitted to the main queue.
        pipeline.exclude([])
        await withCheckedContinuation { done in
            DispatchQueue.main.async { done.resume() }
        }
        XCTAssertFalse(state.isSkippingMusic)

        // Manual Start ("requested") never attaches a music filter even when skipAutomaticMusic is on.
        state.stopAll()
        await eventually("Stop did not stop.") { state.active.isEmpty }
        state.skipAutomaticMusic = true
        let countBeforeManual = lock.withLock { filters.count }
        await play([browser], awake: [], after: 35, state)
        state.start()
        await eventually("Manual start did not start.") { state.active.count == 1 }
        XCTAssertEqual(lock.withLock { filters.count }, countBeforeManual, "Manual start must allow transcribing music/lyrics.")
    }
}
