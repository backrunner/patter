import Foundation
import XCTest
@testable import Patter

final class MusicGateTests: XCTestCase {
    func testWarmupSuppressesOnlyDraftsAndFirstMusicWindowSuppressesImmediately() {
        var decision = MusicGateDecision()
        XCTAssertEqual(decision.phase, .warmup)
        XCTAssertTrue(decision.shouldSuppress(isDraft: true), "Hold early drafts until the first window classifies.")
        XCTAssertFalse(decision.shouldSuppress(isDraft: false))
        XCTAssertFalse(decision.isSuppressed)

        // First window is instrumental music -> suppress immediately before any lyrics can flash.
        XCTAssertTrue(decision.observe(.init(speech: 0.01, music: 0.85, singing: 0.02)))
        XCTAssertTrue(decision.isSuppressed)
        XCTAssertTrue(decision.shouldSuppress(isDraft: true))
        XCTAssertTrue(decision.shouldSuppress(isDraft: false))
    }

    func testSpeechOverBackgroundMusicIsNeverSuppressed() {
        var decision = MusicGateDecision()
        XCTAssertFalse(decision.observe(.init(speech: 0.90, music: 0.70, singing: 0.03)))
        XCTAssertEqual(decision.phase, .speech)
        XCTAssertFalse(decision.isSuppressed)
        XCTAssertFalse(decision.shouldSuppress(isDraft: true))
        XCTAssertFalse(decision.shouldSuppress(isDraft: false))
    }

    func testVocalSingingSuppressesAndResumesImmediatelyOnSpeech() {
        var decision = MusicGateDecision()
        XCTAssertTrue(decision.observe(.init(speech: 0.18, music: 0.80, singing: 0.62)))
        XCTAssertTrue(decision.isSuppressed)

        // Even a single confident speech window resumes captions immediately.
        XCTAssertTrue(decision.observe(.init(speech: 0.88, music: 0.45, singing: 0.04)))
        XCTAssertFalse(decision.isSuppressed)
        XCTAssertEqual(decision.phase, .speech)
    }

    func testBriefJingleAfterSpeechDoesNotCutOffCaptions() {
        var decision = MusicGateDecision()
        decision.observe(.init(speech: 0.92, music: 0.10, singing: 0.01))
        XCTAssertEqual(decision.phase, .speech)

        // One isolated music window after speech -> stay in speech.
        XCTAssertFalse(decision.observe(.init(speech: 0.05, music: 0.85, singing: 0.05)))
        XCTAssertFalse(decision.isSuppressed)

        // Second consecutive music window -> switch to suppressed.
        XCTAssertTrue(decision.observe(.init(speech: 0.04, music: 0.88, singing: 0.05)))
        XCTAssertTrue(decision.isSuppressed)

        // Brief quiet pause between phrases keeps suppression active; extended quiet clears it.
        for _ in 0..<3 {
            XCTAssertFalse(decision.observe(.init(speech: 0.05, music: 0.10, singing: 0.01)))
            XCTAssertTrue(decision.isSuppressed)
        }
        XCTAssertTrue(decision.observe(.init(speech: 0.05, music: 0.10, singing: 0.01)))
        XCTAssertFalse(decision.isSuppressed)
    }

    func testSoundAnalysisClassifiesSyntheticMusicAndSuppressesIt() {
        let suppressed = expectation(description: "SoundAnalysis suppresses musical chords")
        suppressed.assertForOverFulfill = false
        let gate = SoundAnalysisMusicGate { isSuppressed in
            if isSuppressed { suppressed.fulfill() }
        }
        defer { gate.finish() }

        let sampleRate = 16_000
        let chords: [[Double]] = [
            [261.63, 329.63, 392.00],
            [293.66, 369.99, 440.00],
            [329.63, 415.30, 493.88],
            [261.63, 329.63, 392.00],
        ]
        var samples = [Float](repeating: 0, count: sampleRate * chords.count)
        for i in 0..<samples.count {
            let t = Double(i) / Double(sampleRate)
            let chord = chords[min(Int(t), chords.count - 1)]
            let env = exp(-(t - floor(t)) * 3.0)
            var sum = 0.0
            for f in chord {
                sum += sin(2 * .pi * f * t) + 0.4 * sin(4 * .pi * f * t) + 0.15 * sin(6 * .pi * f * t)
            }
            samples[i] = Float(sum * env * 0.18)
        }

        // Feed in realistic 160-sample (~10ms) chunks matching LivePipeline.tick(), including non-finite samples.
        samples[10] = .nan
        samples[20] = .infinity
        for offset in stride(from: 0, to: samples.count, by: 160) {
            gate.feed(Array(samples[offset..<min(offset + 160, samples.count)]))
        }

        wait(for: [suppressed], timeout: 5)
        XCTAssertTrue(gate.isSuppressed)
        XCTAssertTrue(gate.shouldSuppress(isDraft: true))
        XCTAssertTrue(gate.shouldSuppress(isDraft: false))
    }

    func testSoundAnalysisGateDeallocatesWithoutRetainCycle() {
        weak var weakGate: SoundAnalysisMusicGate?
        autoreleasepool {
            let gate = SoundAnalysisMusicGate()
            weakGate = gate
            var samples = [Float](repeating: 0, count: 16_000 * 2)
            for i in 0..<samples.count {
                let t = Double(i) / 16_000.0
                let env = exp(-(t - floor(t)) * 3.0)
                samples[i] = Float((sin(2 * .pi * 261.63 * t) + sin(2 * .pi * 329.63 * t) + sin(2 * .pi * 392.0 * t)) * env * 0.18)
            }
            gate.feed(samples)
            XCTAssertTrue(gate.shouldSuppress(isDraft: false), "Warmup flush should classify and suppress musical chords.")
            gate.finish()
        }
        let deadline = Date().addingTimeInterval(2)
        while weakGate != nil && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertNil(weakGate, "SNAudioStreamAnalyzer observer must not retain the music gate.")
    }
}
