import AVFoundation

/// Converts one input stream to the mono 16 kHz format used by speech recognition.
final class InputResampler {
    private var converter: AVAudioConverter?
    private var resampleInput: AVAudioPCMBuffer?
    private var resampleOutput: AVAudioPCMBuffer?
    private var outputStart: UInt64 = 0
    private var expectedInput: UInt64?

    func reset() {
        converter?.reset()
        expectedInput = nil
    }

    func resample(_ samples: [Float], start sampleStart: UInt64, rate sampleRate: Double) throws -> (UInt64, [Float]) {
        if let expectedInput, expectedInput != sampleStart {
            converter?.reset()
            let gap = sampleStart > expectedInput ? sampleStart - expectedInput : 0
            outputStart += max(1, UInt64(Double(gap) * 16000 / sampleRate))
        }
        expectedInput = sampleStart + UInt64(samples.count)
        let start = outputStart
        if sampleRate == 16_000 {
            outputStart += UInt64(samples.count)
            return (start, samples)
        }
        if converter == nil || converter?.inputFormat.sampleRate != sampleRate {
            guard let input = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
                  let output = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
                  let resampler = AVAudioConverter(from: input, to: output) else {
                throw PatterError(l("Unsupported audio format.", "不支持的音频格式。"))
            }
            resampler.primeMethod = .none
            converter = resampler
            resampleInput = nil
            resampleOutput = nil
        }
        let resampler = converter!
        let inputFrames = AVAudioFrameCount(samples.count)
        let capacity = AVAudioFrameCount(ceil(Double(samples.count) * 16000 / sampleRate)) + 128
        if resampleInput == nil || resampleInput!.frameCapacity < inputFrames {
            resampleInput = AVAudioPCMBuffer(pcmFormat: resampler.inputFormat, frameCapacity: max(inputFrames, 4096))
        }
        if resampleOutput == nil || resampleOutput!.frameCapacity < capacity {
            resampleOutput = AVAudioPCMBuffer(pcmFormat: resampler.outputFormat, frameCapacity: max(capacity, 2048))
        }
        guard let input = resampleInput, let output = resampleOutput else {
            throw PatterError(l("Audio buffer unavailable.", "音频缓冲不可用。"))
        }
        output.frameLength = 0
        // The converter can request fewer frames than the tap provides (e.g.
        // 4096 of a 4800-frame chunk). Supplying more buffers the tail until
        // the next pull and can leave tens of milliseconds behind on stop.
        var cursor = 0
        var error: NSError?
        let status = resampler.convert(to: output, error: &error) { requested, flag in
            let remaining = min(samples.count - cursor, Int(requested))
            guard remaining > 0 else { flag.pointee = .noDataNow; return nil }
            input.frameLength = AVAudioFrameCount(remaining)
            samples.withUnsafeBufferPointer {
                input.floatChannelData![0].update(from: $0.baseAddress! + cursor, count: remaining)
            }
            cursor += remaining
            flag.pointee = .haveData
            return input
        }
        if status == .error { throw error ?? PatterError(l("Resampling failed.", "音频重采样失败。")) as NSError }
        outputStart += UInt64(output.frameLength)
        return (start, Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength))))
    }
}
