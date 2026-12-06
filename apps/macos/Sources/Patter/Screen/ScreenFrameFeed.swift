import CoreImage
import ScreenCaptureKit

/// The stream retains at most one waiting frame while Vision or the translator is busy.
final class ScreenFrameFeed: NSObject, SCStreamOutput, SCStreamDelegate {
    private let queue = DispatchQueue(label: "app.patter.screen.frames", qos: .utility)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let frames: AsyncThrowingStream<CVPixelBuffer, Error>.Continuation
    private var iterator: AsyncThrowingStream<CVPixelBuffer, Error>.Iterator
    @MainActor private var capture: SCStream?
    @MainActor private var stopped = false

    override init() {
        let channel = AsyncThrowingStream<CVPixelBuffer, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        frames = channel.continuation
        iterator = channel.stream.makeAsyncIterator()
        super.init()
    }

    @MainActor func start(filter: SCContentFilter, configuration: SCStreamConfiguration) async throws {
        try Task.checkCancellation()
        configuration.queueDepth = 3
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.capturesAudio = false
        configuration.showsCursor = false
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        capture = stream
        try await stream.startCapture()
        if stopped { try? await stream.stopCapture(); throw CancellationError() }
    }

    @MainActor func update(filter: SCContentFilter) async throws {
        guard let capture, !stopped else { throw CancellationError() }
        try await capture.updateContentFilter(filter)
    }

    @MainActor func next() async throws -> CGImage {
        guard let frame = try await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return try await Task.detached(priority: .utility) { [context] in
            let image = CIImage(cvPixelBuffer: frame)
            guard let output = context.createCGImage(image, from: image.extent) else {
                throw PatterError(l("Could not read the display frame.", "无法读取显示器画面。"))
            }
            return output
        }.value
    }

    @MainActor func stop() {
        stopped = true
        frames.finish()
        if let capture {
            self.capture = nil
            Task { try? await capture.stopCapture() }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { frames.finish(throwing: error) }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let metadata = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let value = metadata.first?[.status] as? Int, SCFrameStatus(rawValue: value) == .complete,
              let pixels = sample.imageBuffer else { return }
        frames.yield(pixels)
    }
}
