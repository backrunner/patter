import AVFoundation
import Foundation

/// Copy the tap buffer while it's valid. Conversion, metering and Rust
/// segmentation happen on the consumer, outside the audio callback.
private final class TapOutput: @unchecked Sendable {
    struct Chunk: Sendable {
        let samples: [Float]
        let rate: Double
        let start: UInt64
    }
    let pipe = AsyncThrowingStream<Chunk, Error>.makeStream(bufferingPolicy: .bufferingOldest(24))
    private var first: AVAudioFramePosition?

    func receive(_ buffer: AVAudioPCMBuffer, _ timestamp: AVAudioTime) {
        let count = Int(buffer.frameLength)
        guard count > 0, let channels = buffer.floatChannelData, timestamp.isSampleTimeValid else { return }
        let origin = first ?? timestamp.sampleTime
        first = origin
        guard timestamp.sampleTime >= origin else { pipe.continuation.finish(throwing: Self.interrupted); return }
        let data = Array(UnsafeBufferPointer(start: channels[0], count: count))
        let chunk = Chunk(samples: data, rate: buffer.format.sampleRate, start: UInt64(timestamp.sampleTime - origin))
        if case .dropped = pipe.continuation.yield(chunk) { pipe.continuation.finish(throwing: Self.interrupted) }
    }

    static var interrupted: PatterError {
        PatterError(l("Recording interrupted. Check the microphone and try again.", "录音中断，请检查麦克风后重试。"))
    }
}

/// A take produces mono 16 kHz PCM and monotonic sample offsets. Stopping
/// completes the stream after any chunks already delivered by the audio tap.
@MainActor protocol SpeechInput: AnyObject {
    func start() async throws
    func consume(_ yield: @MainActor ([Float], UInt64) throws -> Void) async throws
    func stop()
}

@MainActor final class Microphone: SpeechInput {
    private let engine = AVAudioEngine()
    private let output = TapOutput()
    private var observers = [NSObjectProtocol]()
    private var installed = false
    private var active = false
    private let route = UUID()

    static func permission() async throws {
        guard await AVAudioApplication.requestRecordPermission() else {
            throw PatterError(l("Allow microphone access in Settings to record speech.", "请在系统设置中允许 Patter 使用麦克风。"))
        }
    }

    func start() async throws {
        guard !active else { return }
        try await Self.permission()
        try Task.checkCancellation()
        do {
            try await AudioRoute.shared.begin(.microphone, for: route)
            active = true
            try Task.checkCancellation()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate >= 8_000, format.channelCount > 0, !format.isInterleaved,
                  format.commonFormat == .pcmFormatFloat32 else { throw TapOutput.interrupted }
            let tap = output
            input.installTap(onBus: 0, bufferSize: 1024, format: format, block: tap.receive)
            installed = true
            engine.prepare()
            try engine.start()
            let center = NotificationCenter.default
            for name in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification,
                         .AVAudioEngineConfigurationChange] {
                observers.append(center.addObserver(forName: name, object: name == .AVAudioEngineConfigurationChange ? engine : nil,
                                                    queue: nil) { [weak tap] _ in
                    tap?.pipe.continuation.finish(throwing: TapOutput.interrupted)
                })
            }
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers = []
        if installed { engine.inputNode.removeTap(onBus: 0); installed = false }
        engine.stop()
        output.pipe.continuation.finish()
        if active {
            AudioRoute.release(route)
            active = false
        }
    }

    func consume(_ yield: @MainActor ([Float], UInt64) throws -> Void) async throws {
        try await Self.convert(output.pipe.stream, yield: yield)
    }

    private nonisolated static func convert(_ stream: AsyncThrowingStream<TapOutput.Chunk, Error>,
                                             yield: @MainActor ([Float], UInt64) throws -> Void) async throws {
        let resampler = InputResampler()
        for try await chunk in stream {
            try Task.checkCancellation()
            let (start, samples) = try resampler.resample(chunk.samples, start: chunk.start, rate: chunk.rate)
            if !samples.isEmpty { try await yield(samples, start) }
        }
    }
}
