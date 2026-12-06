import Foundation
import MLX
import MLXAudioVAD

struct SpeakerTurn: Encodable, Sendable {
    let start, end: Double
    let speakers: [Int]
    let text: String
    let language: String?
    var languages: [String]?
    var translation: String?
}

// A source key includes its capture epoch. Never feed another source's audio into its speaker cache.
final class SpeakerTracker {
    struct Region {
        var start, end: Double
        let speakers: [Int]
    }

    private var model: SortformerModel?
    private var states: [String: StreamingState] = [:]
    private var recent: [String] = []

    var isLoaded: Bool { model != nil }

    func evict() {
        model = nil
        states.removeAll()
        recent.removeAll()
    }

    func regions(audio: MLXArray, source: String, directory: URL) async throws -> [Region] {
        let model = try self.model ?? SortformerModel.fromModelDirectory(directory)
        self.model = model
        recent.removeAll { $0 == source }
        recent.append(source)
        if recent.count > 16 { states.removeValue(forKey: recent.removeFirst()) }
        let state = states.removeValue(forKey: source) ?? model.initStreamingState()
        let proc = model.config.processorConfig
        let frameSeconds = Double(proc.hopLength * model.config.fcEncoderConfig.subsamplingFactor) / Double(proc.samplingRate)
        let offset = Double(state.framesProcessed) * frameSeconds
        let (result, next) = try await model.feed(chunk: audio, state: state, minDuration: 0.16, mergeGap: 0.16)
        states[source] = next
        let duration = Double(audio.dim(0)) / 16_000
        let segments = result.segments.compactMap { segment -> Region? in
            let start = max(0, Double(segment.start) - offset)
            let end = min(duration, Double(segment.end) - offset)
            return end > start ? Region(start: start, end: end, speakers: [segment.speaker + 1]) : nil
        }
        // Partition overlap once, keeping all active identities instead of duplicating a mixed waveform.
        let boundaries = Set(segments.flatMap { [$0.start, $0.end] }).sorted()
        var regions: [Region] = []
        for (start, end) in zip(boundaries, boundaries.dropFirst()) {
            let speakers = segments.filter { $0.start < end && $0.end > start }.flatMap(\.speakers).sorted()
            guard !speakers.isEmpty else { continue }
            if let last = regions.last, last.speakers == speakers, start - last.end < 0.60 {
                regions[regions.count - 1].end = end
            } else {
                regions.append(Region(start: start, end: end, speakers: speakers))
            }
        }
        // Very short boundaries are unstable and too small for useful ASR.
        return regions.filter { $0.end - $0.start >= 0.24 }
    }
}
