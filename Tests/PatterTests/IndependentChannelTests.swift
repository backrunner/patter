import AVFoundation
import XCTest
@testable import Patter

final class IndependentChannelTests: XCTestCase {
    private func file(in root: URL, channels: Int, toneChannel: Int = 0) throws -> URL {
        let url = root.appending(path: "\(channels)-\(toneChannel).caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: AVAudioChannelCount(channels)))
        let data = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 9600))
        data.frameLength = data.frameCapacity
        let planes = try XCTUnwrap(data.floatChannelData)
        for frame in 0..<Int(data.frameLength) {
            for channel in 0..<channels {
                planes[channel][frame] = channel == toneChannel ? sin(Float(frame) * 0.08) * 0.4 : 0
            }
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: data)
        return url
    }

    func testExplicitChannelSelectionRejectsMonoAndKeepsSilentChannelSilent() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stereo = try file(in: root, channels: 2)
        XCTAssertEqual(try FileAudioTrack.independentChannels(in: stereo), 0..<2)
        let mono = try file(in: root, channels: 1)
        XCTAssertThrowsError(try FileAudioTrack.independentChannels(in: mono))
        XCTAssertThrowsError(try FileAudioTrack(url: stereo, startNS: 0, channel: 2))
        func samples(_ url: URL, channel: Int?) throws -> [Float] {
            let track = try FileAudioTrack(url: url, startNS: 0, channel: channel)
            var samples = [Float]()
            for _ in 0..<10 where !track.isFinished { samples += try track.readDue(nowNS: 10_000_000_000) }
            XCTAssertTrue(track.isFinished)
            return samples
        }
        let left = try samples(stereo, channel: 0), right = try samples(stereo, channel: 1)
        XCTAssertEqual(left.count, right.count)
        XCTAssertGreaterThan(left.map(abs).max() ?? 0, 0.2)
        XCTAssertEqual(right.map(abs).max() ?? 1, 0, accuracy: 1e-6)
        XCTAssertGreaterThan(try samples(stereo, channel: nil).map(abs).max() ?? 0, 0.05)
        let rightOnly = try file(in: root, channels: 2, toneChannel: 1)
        XCTAssertGreaterThan(try samples(rightOnly, channel: nil).map(abs).max() ?? 0, 0.05)
        XCTAssertGreaterThan(try samples(rightOnly, channel: 1).map(abs).max() ?? 0, 0.2)
        XCTAssertEqual(try samples(rightOnly, channel: 0).map(abs).max() ?? 1, 0, accuracy: 1e-6)
    }
}
