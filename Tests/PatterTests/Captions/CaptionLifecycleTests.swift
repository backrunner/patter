import AVFAudio
import PatterCore
import XCTest
@testable import Patter

final class CaptionLifecycleTests: XCTestCase {
    @MainActor
    func testFinalOriginalSurvivesStopAndTranslationUpsertsInAudioOrder() async throws {
        let state = AppState()
        let emit = try XCTUnwrap(state.pipeline.onEvent)
        func line(_ source: UInt64, _ epoch: UInt64, _ segment: UInt64, start: UInt64, translation: String? = nil) -> Caption {
            Caption(id: .init(source: source, epoch: epoch, segment: segment), sourceID: source, source: "fixture",
                    start: start, end: start + 10, text: "Original \(source)", translation: translation)
        }
        let a = line(1, 10, 0, start: 80), b = line(2, 20, 0, start: 40)
        emit(.started(1, 10, "A")); emit(.started(2, 20, "B"))
        emit(.caption(a)); emit(.caption(b))
        emit(.stopped(1, 10))
        emit(.caption(line(1, 10, 0, start: 80, translation: "cancelled")))
        XCTAssertNil(state.latest[1])
        XCTAssertEqual(state.captions.map(\.id), [b.id, a.id])
        XCTAssertNil(state.captions[1].translation)
        emit(.caption(line(2, 20, 0, start: 40, translation: "已译")))
        emit(.caption(b)); emit(.preview(b))
        XCTAssertEqual(state.captions.map(\.id), [b.id, a.id])
        XCTAssertEqual(state.captions.first?.translation, "已译")
        XCTAssertEqual(state.latest[2]?.translation, "已译")
        let draft = line(2, 20, 1, start: 150)
        emit(.preview(draft)); emit(.emptyFinal(draft.id))
        XCTAssertEqual(state.latest[2]?.id, b.id)
        emit(.preview(draft))
        emit(.caption(line(2, 20, 0, start: 40, translation: "已译")))
        XCTAssertEqual(state.latest[2]?.id, draft.id)
        emit(.started(1, 11, "new A")); emit(.stopped(1, 10)); emit(.preview(a)); emit(.caption(a))
        XCTAssertEqual(state.active[1], "new A")
        XCTAssertNil(state.latest[1])
        XCTAssertEqual(state.captions.count, 2)
    }

    func testFourLongFilesWaitForSlowDecoderWithoutLosingFinalsAtEOF() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let frames = 16_000 * 21
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
            buffer.frameLength = buffer.frameCapacity
            let samples = try XCTUnwrap(buffer.floatChannelData?[0])
            samples.initialize(repeating: 0.2, count: frames)
            try file.write(from: buffer)
        }
        let core = try XCTUnwrap(patter_core_new())
        defer { patter_core_free(core) }
        let feeds = try (1...4).map { _ in FileFeed(try FileAudioTrack(url: url, startNS: 1)) }
        let epochs = feeds.indices.map { patter_core_start(core, UInt64($0 + 1)) }
        defer { for i in feeds.indices { _ = patter_core_stop(core, UInt64(i + 1), epochs[i]) } }
        var finished = [Bool](repeating: false, count: 4)
        var segments = [[UInt64]](repeating: [], count: 4)
        // The replay clock is already beyond EOF. Give the shared decoder only one
        // segment every 80 polls, long enough to overflow the unthrottled file path.
        for tick in 0..<3000 {
            for i in feeds.indices where !finished[i] {
                finished[i] = try feeds[i].advance(core: core, id: UInt64(i + 1), epoch: epochs[i], now: 50_000_000_000)
            }
            if tick % 80 == 0, let item = patter_core_next(core) {
                segments[Int(item.pointee.source_id) - 1].append(item.pointee.segment_id)
                patter_segment_free(item)
            }
        }
        for i in feeds.indices {
            var stats = PatterSourceStats()
            XCTAssertTrue(patter_core_stats(core, UInt64(i + 1), epochs[i], &stats))
            XCTAssertTrue(finished[i])
            XCTAssertEqual(stats.samples_received, UInt64(frames))
            XCTAssertEqual(stats.ready_segments, 0)
            XCTAssertEqual(stats.dropped_segments, 0)
            XCTAssertEqual(segments[i], Array(0...5))
        }
    }
}
