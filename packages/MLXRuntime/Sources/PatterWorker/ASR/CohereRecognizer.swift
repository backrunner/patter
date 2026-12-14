import Foundation
import MLX
import MLXAudioSTT
import PatterLanguageKit

/// A single model owns both the packed projections and the optional FP32 alignment heads.
final class CohereRecognizer {
    private let model: CohereTranscribe2Model
    private let fast: FastCohereRunner?

    init(directory: URL) async throws {
        model = try await CohereTranscribe2Model.fromModelDirectory(directory)
        fast = ProcessInfo.processInfo.environment["PATTER_COHERE_REFERENCE"] == "1"
            ? nil : try? FastCohereRunner(model)
    }

    func transcribe(
        _ audio: MLXArray, options: CohereTranscription, draft: Bool, onPartial: ((String) -> Void)?
    ) throws -> (transcript: ASRTranscript, accelerated: Bool) {
        try Task.checkCancellation()
        let mode: CohereTranscribe2Options.TranscriptMode = options.clean ? .clean : .verbatim
        let parameters = STTGenerateParameters(maxTokens: 1024, temperature: 0, topP: 1, topK: 0, language: options.language)
        let prompt = try model.promptTokens(language: options.language, transcriptMode: mode.rawValue)
        if audio.size < CohereFrontend.hopLength { return (.fromPlainText(""), false) }

        // Alignment needs two intermediate encoder states. Never pay for it on a live draft.
        if !draft && options.wordTimestamps && model.supportsWordTimestamps {
            do {
                let output = try model.generate(audio: audio, generationParameters: parameters,
                                                options: .init(transcriptMode: mode, wordTimestamps: true))
                var transcript = ASRTranscript.fromPlainText(output.text)
                let duration = Double(audio.size) / Double(CohereFrontend.sampleRate)
                let words = (output.segments ?? []).flatMap { $0["words"] as? [[String: Any]] ?? [] }
                transcript.words = words.compactMap { row -> TimedWord? in
                    guard let text = row["word"] as? String, !text.isEmpty,
                          let start = row["start"] as? Double, let end = row["end"] as? Double,
                          start.isFinite, end.isFinite, start >= 0, start < duration, end > start else { return nil }
                    return TimedWord(word: text, start: start, end: min(end, duration))
                }
                return (transcript, false)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // CTC alignment can be impossible for short clips. Keep the caption.
                try Task.checkCancellation()
            }
        }

        // Preserve upstream silence-aware chunking and language-specific joins on long audio.
        if let fast, audio.ndim == 1, audio.size <= 35 * CohereFrontend.sampleRate {
            let text = try fast.decode(audio, prompt: prompt, limit: parameters.maxTokens, onPartial: onPartial)
            return (.fromPlainText(text), true)
        }
        let output = try model.generate(audio: audio, generationParameters: parameters, options: .init(transcriptMode: mode))
        return (.fromPlainText(output.text), false)
    }
}
