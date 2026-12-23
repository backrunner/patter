import XCTest
@testable import CaptureKit

final class AutomaticPlaybackTests: XCTestCase {
    private var playback = AutomaticPlayback()
    private var signals: [UInt32: AutomaticPlayback.Signal] = [:]

    private func source(_ id: UInt32, start: UInt64 = 42) -> AudioProcessSource {
        AudioProcessSource(objectID: id, pid: Int32(id) + 10, processStart: start,
                           bundleID: "test.Player", name: "Player \(id)", isRunningOutput: true)
    }

    /// Returns "+id" for captions that start and "-id" for captions that end.
    @discardableResult
    private func play(_ playing: [(UInt32, AutomaticPlayback.Signal)], at now: TimeInterval) -> [String] {
        signals = Dictionary(uniqueKeysWithValues: playing)
        let change = playback.update(playing.map { source($0.0) }, at: now) { signals[$0.id]! }
        return change.ended.map { "-\($0)" } + change.started.map { "+\($0.id)" }
    }

    func testVideoStartsAtOnceAndEndsAfterTheSoundStops() {
        XCTAssertEqual(play([(1, .video)], at: 0), ["+1"])
        XCTAssertEqual(play([(1, .video)], at: 400), [])
        XCTAssertEqual(play([], at: 401), [])
        XCTAssertEqual(playback.nextCheck(at: 411), 20)
        XCTAssertEqual(play([], at: 430), [])
        XCTAssertEqual(play([], at: 431), ["-1"])
        XCTAssertNil(playback.nextCheck(at: 431), "Nothing is left to check once playback ends.")
        XCTAssertEqual(play([(1, .video)], at: 500), ["+1"])
    }

    func testPausesAndNextEpisodeStayOnePlayback() {
        play([(1, .video)], at: 0)
        for pause in stride(from: 10.0, to: 100, by: 30) {
            XCTAssertEqual(play([], at: pause), [])
            XCTAssertEqual(play([(1, .video)], at: pause + 29), [])
        }
        XCTAssertTrue(playback.isCaptioning(1))
    }

    func testSoundAloneWaitsForAVideoToAnnounceItself() {
        XCTAssertEqual(play([(1, .unknown)], at: 0), [])
        XCTAssertEqual(playback.nextCheck(at: 0), 0.5, "The video's claim follows its sound within moments.")
        XCTAssertEqual(play([(1, .video)], at: 0.5), ["+1"])

        playback = AutomaticPlayback()
        for now in stride(from: 0.0, to: 7200, by: 3) { XCTAssertEqual(play([(1, .unknown)], at: now), []) }
        XCTAssertEqual(playback.nextCheck(at: 7200), 3)
        XCTAssertEqual(play([(1, .video)], at: 7200), ["+1"], "A video in the same browser still starts captions.")
    }

    func testCallStartsOnceItSettlesAndAlertsDoNot() {
        XCTAssertEqual(play([(1, .sound)], at: 0), [])
        XCTAssertEqual(play([], at: 1.2), [], "An alert ended first.")
        XCTAssertEqual(play([(1, .sound)], at: 5), [])
        XCTAssertEqual(playback.nextCheck(at: 5.5), 1.5)
        XCTAssertEqual(play([(1, .sound)], at: 7), ["+1"])
        // Nobody speaks for a while, but the call is still open.
        for now in stride(from: 10.0, to: 1000, by: 10) { XCTAssertEqual(play([(1, .sound)], at: now), []) }
    }

    func testMusicNeverStartsAndNeedsNoChecks() {
        XCTAssertEqual(play([(1, .ignored)], at: 0), [])
        XCTAssertEqual(play([(1, .ignored)], at: 500), [])
        XCTAssertNil(playback.nextCheck(at: 500))
    }

    func testMusicAfterAFilmEndsCaptionsButSpeechKeepsThem() {
        play([(1, .video)], at: 0)
        XCTAssertEqual(play([(1, .unknown)], at: 100), [])
        playback.heard(1, at: 110)
        XCTAssertEqual(play([(1, .unknown)], at: 229), [], "Someone was still speaking in a hidden tab.")
        XCTAssertEqual(play([(1, .unknown)], at: 230), ["-1"])
        XCTAssertEqual(play([(1, .video)], at: 240), ["+1"])
    }

    func testStopLastsUntilThatPlaybackEnds() {
        play([(1, .video), (2, .unknown)], at: 0)
        playback.stopAll(at: 10)
        XCTAssertTrue(playback.isHolding)
        XCTAssertEqual(play([(1, .video), (2, .unknown)], at: 20), [])
        XCTAssertEqual(play([(1, .video), (2, .video)], at: 25), ["+2"], "Another app's video is the next one.")
        XCTAssertEqual(play([(1, .unknown), (2, .video)], at: 100), [])
        XCTAssertEqual(play([(1, .video), (2, .video)], at: 600), [], "The sound never stopped, so this is the same playback.")
        XCTAssertEqual(play([(2, .video)], at: 610), [])
        XCTAssertFalse(playback.isHolding)
        XCTAssertEqual(play([(2, .video)], at: 640), [])
        XCTAssertEqual(play([(1, .video), (2, .video)], at: 650), ["+1"])
    }

    func testStopExpiresWhenASourceNeverGoesQuiet() {
        play([(1, .video)], at: 0)
        playback.stop(source(1), at: 10)
        for now in stride(from: 40.0, to: 610, by: 30) { XCTAssertEqual(play([(1, .unknown)], at: now), []) }
        play([(1, .unknown)], at: 610)
        XCTAssertFalse(playback.isHolding)
        XCTAssertEqual(play([(1, .video)], at: 620), ["+1"])
    }

    func testStopIncludesACallAboutToStart() {
        play([(1, .sound)], at: 0)
        playback.stopAll(at: 1)
        XCTAssertEqual(play([(1, .sound)], at: 3), [])
    }

    func testStartCaptionsTheBestOfWhatIsPlaying() {
        XCTAssertFalse(playback.request(at: 0), "Nothing is playing.")
        play([(1, .unknown), (2, .ignored)], at: 0)
        XCTAssertTrue(playback.request(at: 1))
        XCTAssertEqual(play([(1, .unknown), (2, .ignored)], at: 1), ["+1"])
        XCTAssertTrue(playback.isRequested(1))
        // The user asked for this one, so a long silence does not end it.
        XCTAssertEqual(play([(1, .unknown), (2, .ignored)], at: 600), [])
        XCTAssertEqual(play([(1, .unknown), (2, .ignored)], at: 601), ["-1"])

        playback = AutomaticPlayback()
        play([(2, .ignored)], at: 0)
        XCTAssertTrue(playback.request(at: 1))
        XCTAssertEqual(playback.nextCheck(at: 1), 0.1, "Manual Start on an ignored source must schedule an immediate check.")
        XCTAssertEqual(play([(2, .ignored)], at: 1), ["+2"], "Music is all there is.")

        playback = AutomaticPlayback()
        play([(1, .video), (2, .ignored), (3, .sound)], at: 0)
        play([(1, .video), (2, .ignored), (3, .sound)], at: 2)
        playback.stopAll(at: 3)
        XCTAssertTrue(playback.request(at: 4))
        XCTAssertEqual(play([(1, .video), (2, .ignored), (3, .sound)], at: 4), ["+1", "+3"], "Start undoes Stop.")
    }

    func testBrokenCaptureRetriesThenGivesUp() {
        play([(1, .video)], at: 0)
        var now = 5.0
        for delay in AutomaticPlayback.retries {
            XCTAssertTrue(playback.failed(1, at: now))
            XCTAssertTrue(playback.failed(1, at: now), "The other channel reports the same failure.")
            XCTAssertEqual(playback.nextCheck(at: now), delay)
            XCTAssertEqual(play([(1, .video)], at: now + delay / 2), [])
            now += delay
            XCTAssertEqual(play([(1, .video)], at: now), ["+1"])
        }
        XCTAssertFalse(playback.failed(1, at: now))
        XCTAssertEqual(play([(1, .video)], at: now + 20), [])

        playback = AutomaticPlayback()
        play([(1, .video)], at: 0)
        for hour in 1...10 {
            let now = Double(hour) * 3600
            XCTAssertTrue(playback.failed(1, at: now), "Changing headphones now and then is not a fault.")
            XCTAssertEqual(play([(1, .video)], at: now + 1), ["+1"])
        }
    }

    func testPostponedSourceStartsAfterItsDelay() {
        play([(1, .video)], at: 0)
        playback.postpone(1, until: 5)
        XCTAssertFalse(playback.isCaptioning(1))
        XCTAssertEqual(playback.nextCheck(at: 1), 4)
        XCTAssertEqual(play([(1, .video)], at: 4), [])
        XCTAssertEqual(play([(1, .video)], at: 5), ["+1"])
    }

    func testRecycledProcessNumberIsANewPlayback() {
        play([(1, .video)], at: 0)
        playback.stop(source(1), at: 1)
        let change = playback.update([source(1, start: 43)], at: 2) { _ in .video }
        XCTAssertEqual(change.started.map(\.processStart), [43])
    }

    func testInterruptionResumesWhatTheUserDidNotStop() {
        play([(1, .video), (2, .video)], at: 0)
        playback.stop(source(2), at: 5)
        playback.interrupt(at: 10)
        XCTAssertFalse(playback.isCaptioning(1))
        XCTAssertEqual(play([(1, .video), (2, .video)], at: 20), ["+1"])
        playback.interrupt(at: 30)
        XCTAssertEqual(play([(1, .video), (2, .video)], at: 3600), ["+1", "+2"], "An hour later both are new.")
    }

    func testSignalsComeFromTheAppNotItsHelper() {
        func signal(_ category: String? = nil, rule: AutomaticPlayback.Rule? = nil, awake: Bool = false,
                    calling: Bool = false, owned: Bool = true) -> AutomaticPlayback.Signal {
            var helper = source(1)
            if owned { helper.application = AudioApplication(bundleID: "test.App", name: "App", category: category) }
            return AutomaticPlayback.signal(for: helper, rule: rule, awake: awake ? ["test.App"] : ["test.Player"],
                                            calling: calling ? ["test.App"] : [])
        }
        XCTAssertEqual(signal(), .unknown)
        XCTAssertEqual(signal(awake: true), .video)
        XCTAssertEqual(signal(calling: true), .sound)
        XCTAssertEqual(signal("public.app-category.video"), .unknown, "Audio-only playback in a video player does not claim the display.")
        XCTAssertEqual(signal("public.app-category.video", awake: true), .video)
        XCTAssertEqual(signal("public.app-category.music", awake: true, calling: true), .ignored)
        XCTAssertEqual(signal("public.app-category.role-playing-games", awake: true), .ignored)
        XCTAssertEqual(signal("public.app-category.games"), .ignored)
        XCTAssertEqual(signal(rule: .always), .sound)
        XCTAssertEqual(signal("public.app-category.music", rule: .always), .sound)
        XCTAssertEqual(signal("public.app-category.video", rule: .never, awake: true, calling: true), .ignored)
        XCTAssertEqual(signal(rule: .always, awake: true, owned: false), .ignored, "An unattributable process has no app to ask about.")
    }

    func testBuiltInMusicAppsAndProcessRules() {
        var netease = source(1)
        netease.application = AudioApplication(bundleID: "com.netease.163music", name: "NeteaseMusic", category: nil)
        netease.processName = "NeteaseMusic"
        XCTAssertEqual(AutomaticPlayback.signal(for: netease, rule: nil, awake: ["com.netease.163music"], calling: []), .ignored)
        XCTAssertEqual(AutomaticPlayback.signal(for: netease, rule: .always, awake: [], calling: []), .sound)

        var qqMusic = source(2)
        qqMusic.application = AudioApplication(bundleID: "com.tencent.QQMusicMac", name: "QQ音乐", category: "public.app-category.entertainment")
        qqMusic.processName = "QQMusic"
        XCTAssertEqual(AutomaticPlayback.signal(for: qqMusic, rule: nil, awake: ["com.tencent.QQMusicMac"], calling: []), .ignored)

        var browser = source(3)
        browser.application = AudioApplication(bundleID: "com.example.Browser", name: "Example Browser", category: nil)
        browser.processName = "BrowserHelper"
        XCTAssertEqual(AutomaticPlayback.rule(for: browser, in: ["process:browserhelper": .never]), .never)
        XCTAssertEqual(AutomaticPlayback.rule(for: browser, in: ["com.example.Browser": .always, "process:BrowserHelper": .never]), .never)
        XCTAssertEqual(AutomaticPlayback.rule(for: browser, in: ["process:Example Browser": .always]), .always)
        XCTAssertNil(AutomaticPlayback.rule(for: browser, in: ["process:OtherApp": .never]))
    }
}
