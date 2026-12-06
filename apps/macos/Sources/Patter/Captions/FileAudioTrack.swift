import AVFoundation
import AudioToolbox

/// A user-selected file source paced against the same monotonic clock as live audio.
/// Read from the pipeline's serial consumer queue.
final class FileAudioTrack {
    let startNS: UInt64
    let channel: Int?
    private let file: AVAudioFile
    private let converter: AVAudioConverter
    private let input: AVAudioPCMBuffer
    private var emitted: UInt64 = 0
    private var inputEnded = false
    private(set) var isFinished = false

    static func independentChannels(in url: URL) throws -> Range<Int> {
        let file = try AVAudioFile(forReading: url)
        return try independentChannels(count: Int(file.processingFormat.channelCount))
    }

    private static func independentChannels(count: Int) throws -> Range<Int> {
        guard count >= 2 else { throw PatterError(l("This recording is mono. Open it as a mixed recording.", "此录音是单声道，请按照普通录音打开。")) }
        guard count <= 8 else { throw PatterError(l("Separate up to eight recorded channels at a time.", "独立声道模式最多支持八个声道。")) }
        return 0..<count
    }

    init(url: URL, startNS: UInt64, channel: Int? = nil) throws {
        guard url.isFileURL else {
            throw PatterError(l("Choose a local audio file.", "请选择本地音频文件。"))
        }
        self.startNS = startNS
        self.channel = channel
        file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        guard let mono = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let converter = AVAudioConverter(from: format, to: mono),
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
            throw PatterError(l("Unsupported audio file format.", "不支持该音频文件格式。"))
        }
        if let channel {
            let available = try Self.independentChannels(count: Int(format.channelCount))
            guard available.contains(channel) else { throw PatterError(l("The selected channel is missing.", "所选声道不存在。")) }
            converter.downmix = false
            converter.channelMap = [NSNumber(value: channel)]
        } else {
            converter.downmix = true
        }
        self.converter = converter
        self.input = input
    }

    func readDue(nowNS: UInt64) throws -> [Float] {
        guard !isFinished, nowNS > startNS else { return [] }
        let elapsedFrames = (nowNS - startNS) / 62_500
        guard elapsedFrames > emitted else { return [] }
        let due = AVAudioFrameCount(min(3200, elapsedFrames - emitted))
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: due) else {
            throw PatterError(l("Audio buffer unavailable.", "音频缓冲不可用。"))
        }
        var readError: Error?
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { requested, flag in
            guard !self.inputEnded else { flag.pointee = .endOfStream; return nil }
            // AVAudioFile can fail a read crossing the final packet without
            // populating NSError (notably short 22.05 kHz big-endian AIFFs).
            // Supply the actual final frames and signal EOF on the next pull.
            let remaining = self.file.length - self.file.framePosition
            guard remaining > 0 else {
                self.inputEnded = true
                flag.pointee = .endOfStream
                return nil
            }
            let toRead = AVAudioFrameCount(min(remaining, Int64(min(requested, self.input.frameCapacity))))
            self.input.frameLength = 0
            do {
                // The processing format is linear PCM with one frame per packet.
                try self.file.read(into: self.input, frameCount: toRead)
            } catch let error as NSError {
                if error.domain == NSOSStatusErrorDomain && error.code == Int(kAudioFileEndOfFileError) {
                    self.inputEnded = true
                } else {
                    readError = error
                }
            }
            guard readError == nil, self.input.frameLength > 0 else {
                self.inputEnded = true
                flag.pointee = .endOfStream
                return nil
            }
            flag.pointee = .haveData
            return self.input
        }
        if let readError {
            throw PatterError(l("Reading audio frames failed.", "读取音频帧失败。") + " " + readError.localizedDescription)
        }
        if status == .error {
            throw conversionError ?? PatterError(l("Audio conversion failed.", "音频转换失败。")) as NSError
        }
        isFinished = status == .endOfStream || (inputEnded && output.frameLength == 0)
        let count = Int(output.frameLength)
        emitted += UInt64(count)
        return Array(UnsafeBufferPointer(start: output.floatChannelData?[0], count: count))
    }
}
