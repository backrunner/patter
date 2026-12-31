import AVFoundation
import CoreMedia
import CoreTransferable
import UniformTypeIdentifiers

/// A picker transfers a temporary URL. Keep a private copy only until the
/// current practice session is replaced. File picker URLs remain in place.
final class MediaFile: Transferable, @unchecked Sendable {
    let url: URL
    let access: FileAccess
    private let temporary: Bool

    init(_ url: URL, temporary: Bool = false) {
        self.url = url
        access = FileAccess(url)
        self.temporary = temporary
    }

    deinit { if temporary { try? FileManager.default.removeItem(at: url) } }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { item in
            let url = URL.temporaryDirectory.appending(path: "Patter-\(UUID().uuidString)")
                .appendingPathExtension(item.file.pathExtension)
            do {
                try FileManager.default.copyItem(at: item.file, to: url)
                try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
                try Task.checkCancellation()
                return MediaFile(url, temporary: true)
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
        }
    }
}

enum MediaAudio {
    /// Read decoded PCM incrementally and wait for ASR between utterances.
    /// Do not buffer an entire movie or discard finals on a slow device.
    static func process(_ file: MediaFile, resumeAt start: Double = 0,
                        consume: @escaping @MainActor (SpeechPiece, Double) async throws -> Void) async throws {
        defer { withExtendedLifetime(file) {} }
        guard file.url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        guard start.isFinite, start >= 0 else { throw unreadable }
        try Task.checkCancellation()
        let asset = AVURLAsset(url: file.url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0, duration < 1e9,
              let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw PatterError(l("Choose a file with an audio track.", "请选择带有音轨的视频或音频文件。"))
        }
        // Flush can emit a final ending at the duration. Resuming then must
        // not start over and append the same track a second time.
        if start >= duration { return }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Self.unreadable }
        reader.add(output)
        if start > 0 {
            reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 16_000),
                                           end: CMTime(seconds: duration, preferredTimescale: 16_000))
        }
        let stream = try SpeechSegments(drafts: false)
        guard reader.startReading() else { throw reader.error ?? Self.unreadable }
        defer { reader.cancelReading() }

        var position = UInt64(max(0, start) * 16_000)
        while let buffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let time = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            if time.isFinite, time >= 0, time < 1e9 {
                // Keep silent edits and track offsets aligned with the player.
                let sample = UInt64((time * 16_000).rounded())
                if sample > position + 32 { position = sample }
            }
            let samples = try pcm(buffer)
            let pieces = try stream.accept(samples, at: position)
            position += UInt64(samples.count)
            for part in pieces { try await consume(part, duration) }
        }
        guard reader.status == .completed else { throw reader.error ?? Self.unreadable }
        for part in try stream.finish() { try await consume(part, duration) }
    }

    private static var unreadable: PatterError {
        PatterError(l("This audio track can’t be decoded. Try a local, unprotected media file.",
                      "无法解码音轨，请使用本地未加密的媒体文件。"))
    }

    private static func pcm(_ buffer: CMSampleBuffer) throws -> [Float] {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else {
            if CMSampleBufferGetNumSamples(buffer) == 0 { return [] }
            throw unreadable
        }
        let bytes = CMBlockBufferGetDataLength(block)
        guard bytes > 0 else { return [] }
        guard bytes % 4 == 0, bytes <= 64 * 1024 * 1024 else { throw unreadable }
        var samples = [Float](repeating: 0, count: bytes / 4)
        let status = samples.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: $0.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr else { throw unreadable }
        return samples
    }
}
