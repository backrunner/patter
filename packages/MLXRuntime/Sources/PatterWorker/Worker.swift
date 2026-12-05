import AVFAudio
import Darwin
import Foundation
import PatterLanguageKit
import MLX
import MLXAudioCore
import MLXAudioSTT
import MLXAudioVAD
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import NaturalLanguage
import Tokenizers

private enum WorkerError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        switch self { case .invalid(let message): return message }
    }
}

private struct Request: Decodable {
    let id: String
    let pcm16Base64: String?
    let audioPath: String?
    let targetLanguage: String?
    let emitOriginal: Bool?
    let text: String?
    let sourceLanguage: String?
    let requiresTranslation: Bool?
    let sourceID: String?
    let skipLanguages: [String]?
    let cacheScope: String?
    let isDraft: Bool?
    let metrics: Bool?

    func loadAudio() throws -> MLXArray {
        let maxSeconds = 30
        switch (pcm16Base64, audioPath) {
        case let (.some(encoded), nil):
            let maxBytes = 16_000 * maxSeconds * 2
            guard encoded.utf8.count <= ((maxBytes + 2) / 3) * 4,
                  let bytes = Data(base64Encoded: encoded), !bytes.isEmpty,
                  bytes.count <= maxBytes, bytes.count.isMultiple(of: 2) else {
                throw WorkerError.invalid("Invalid PCM16 payload (must be 16 kHz mono, up to 30 seconds).")
            }
            let samples = bytes.withUnsafeBytes { raw in
                stride(from: 0, to: raw.count, by: 2).map { offset in
                    let sample = raw.loadUnaligned(fromByteOffset: offset, as: Int16.self)
                    return Float(Int16(littleEndian: sample)) / 32768
                }
            }
            return MLXArray(samples)
        case let (nil, .some(path)):
            let url = URL(fileURLWithPath: path)
            let file = try AVAudioFile(forReading: url)
            let seconds = Double(file.length) / file.processingFormat.sampleRate
            guard seconds.isFinite, seconds > 0, seconds <= Double(maxSeconds) else {
                throw WorkerError.invalid("Provide one audio segment of at most 30 seconds.")
            }
            return try loadAudioArray(from: url, sampleRate: 16_000).1
        default:
            throw WorkerError.invalid("Provide exactly one of pcm16Base64 and audioPath.")
        }
    }
}

private struct Response: Encodable, Sendable {
    var id: String
    var stage: String?
    var text: String?
    var language: String?
    var translation: String?
    var speakerTurns: [SpeakerTurn]?
    var languages: [String]?
    var translationError: String?
    var error: String?
    var metrics: [String: Int]?

    mutating func displayUnderstood(in target: TranslationTarget) {
        guard target.script != nil, let text else { return }
        if var turns = speakerTurns {
            for index in turns.indices {
                let turn = turns[index]
                let display = target.displayUnderstood(turn.text, language: turn.language, observed: turn.languages ?? [])
                if display != turn.text { turns[index].translation = display }
            }
            speakerTurns = turns
            if turns.contains(where: { $0.translation != nil }) {
                translation = turns.map { $0.translation ?? $0.text }.joined(separator: "\n")
            }
        } else {
            let display = target.displayUnderstood(text, language: language, observed: languages ?? [])
            if display != text { translation = display }
        }
    }
}

private struct Options {
    let asr: URL?
    let mt: URL?
    let diarization: URL?
    let vad: URL?

    init(arguments: [String]) throws {
        var paths = [String: URL]()
        var index = 0
        while index < arguments.count {
            let option = arguments[index]
            guard ["--asr", "--mt", "--diarization", "--vad"].contains(option), paths[option] == nil,
                  index + 1 < arguments.count else {
                throw WorkerError.invalid("Usage: patter-mlx-worker [--asr DIRECTORY] [--mt DIRECTORY] [--diarization DIRECTORY] [--vad DIRECTORY]")
            }
            paths[option] = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
            index += 2
        }
        guard paths["--asr"] != nil || paths["--mt"] != nil else { throw WorkerError.invalid("Provide an ASR or translation model directory.") }
        vad = paths["--vad"]
        diarization = paths["--diarization"]
        asr = paths["--asr"]
        mt = paths["--mt"]
    }
}

private struct TranslationPart {
    let text: String
    let language: String?
    let understoodText: String?
}

// Requests are processed sequentially by the pipe loop. Only model weights are retained.
// A fresh decoder and text chat session are used for each completed source segment.
private final class Runtime {
    private let leases = ModelFolderLeases()
    let options: Options
    var recognizer: Qwen3ASRModel?
    var translator: ModelContainer?
    var usesHYMT = false
    var detector: SileroVAD?
    var vadRejected = 0
    let speakers = SpeakerTracker()
    let speech = SpeechTranscription()
    var asrLoads = 0
    var mtLoads = 0
    var mtDecodes = 0

    func metrics() -> [String: Int] {
        ["vadLoads": detector == nil ? 0 : 1, "vadRejected": vadRejected, "asrLoads": asrLoads, "mtLoads": mtLoads, "mtDecodes": mtDecodes, "asrDecodes": speech.decoderCalls, "asrCacheHits": speech.cacheHits,
         "mlxActiveBytes": Memory.activeMemory, "mlxCacheBytes": Memory.cacheMemory,
         "mlxPeakBytes": Memory.peakMemory, "mlxCacheLimitBytes": Memory.cacheLimit]
    }

    init(_ options: Options) { self.options = options }

    func process(_ request: Request, emit: @Sendable (Response) throws -> Void) async throws -> Response {
        guard !request.id.isEmpty else { throw WorkerError.invalid("Missing request id.") }
        let scope = request.cacheScope.flatMap { !$0.isEmpty && $0.utf8.count <= 256 ? $0 : nil }
        defer { if request.isDraft != true { speech.finish(scope) } }
        let text: String
        let language: String?
        var turns: [SpeakerTurn]?
        var asrLanguages = Set<String>()
        if let input = request.text {
            guard request.audioPath == nil, request.pcm16Base64 == nil,
                  request.targetLanguage?.isEmpty == false, input.utf8.count <= 32_768 else {
                throw WorkerError.invalid("Text translation requires a target language and up to 32 KiB of text.")
            }
            text = input.trimmingCharacters(in: .whitespacesAndNewlines)
            language = request.sourceLanguage ?? LanguageDetection.dominantName(text)
        } else {
            let audio = try request.loadAudio()
            if let path = options.vad {
                if detector == nil {
                    try leases.hold(path)
                    detector = try SileroVAD.fromModelDirectory(path)
                }
                if let detector, try detector.getSpeechTimestamps(audio, threshold: 0.45, minSpeechDurationMs: 80).isEmpty {
                    vadRejected += 1
                    return Response(id: request.id, text: "")
                }
            }
            guard let asr = options.asr else { throw WorkerError.invalid("Transcription model is unavailable.") }
            if recognizer == nil {
                try leases.hold(asr)
                recognizer = try await Qwen3ASRModel.fromModelDirectory(asr)
                asrLoads += 1
            }
            guard let recognizer else { throw WorkerError.invalid("Unable to load ASR model.") }
            if let directory = options.diarization, let source = request.sourceID, !source.isEmpty {
                try leases.hold(directory)
                let spans = try await speakers.regions(audio: audio, source: source, directory: directory)
                var recognized = [SpeakerTurn]()
                for span in spans {
                    let begin = max(0, Int(span.start * 16_000))
                    let end = min(audio.dim(0), Int(span.end * 16_000))
                    guard end > begin else { continue }
                    // A single speaker attribution covers the full segment, including quiet onsets.
                    let slice = spans.count == 1 ? audio : audio[begin..<end]
                    let result = speech.run(recognizer, audio: slice, scope: scope)
                    let words = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !words.isEmpty {
                        recognized.append(SpeakerTurn(start: span.start, end: span.end, speakers: span.speakers,
                                                      text: words, language: result.language, languages: result.languages.sorted()))
                    }
                }
                if !recognized.isEmpty { turns = recognized }
            }
            if let turns {
                text = turns.map(\.text).joined(separator: "\n")
                asrLanguages = Set(turns.flatMap { $0.languages ?? [] })
                language = turns.allSatisfy { $0.language != nil } && asrLanguages.count == 1 ? asrLanguages.first : nil
            } else {
                let result = speech.run(recognizer, audio: audio, scope: scope)
                text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                language = result.language
                asrLanguages = result.languages
            }
        }
        let detected = asrLanguages.union(LanguageDetection.names(in: text, reported: language)).sorted()
        var response = Response(id: request.id, text: text, language: language, speakerTurns: turns,
                                languages: detected.isEmpty ? nil : detected)
        guard let requested = request.targetLanguage?.trimmingCharacters(in: .whitespacesAndNewlines),
              !requested.isEmpty, !text.isEmpty else { return response }
        guard requested.count <= 64, !requested.contains(where: { $0.isNewline }) else {
            response.translationError = "Invalid target language."
            return response
        }
        let destination = TranslationTarget(requested)
        let target = destination.modelLanguage
        let understood = (request.skipLanguages ?? []).prefix(32).map { TranslationTarget($0).modelLanguage } + [target]
        let required = request.text != nil && request.requiresTranslation == true
        if !required && (destination.chineseOriginal(text, language: language, observed: detected) != nil
            || LanguageDetection.canSkip(understood: understood, detected: language, text: text, names: detected)) {
            response.displayUnderstood(in: destination)
            return response
        }
        // A mixed segment may be understood sentence by sentence even when the full
        // utterance has no confident dominant language. Check before loading MT.
        func part(_ value: String, language: String?, names: [String]) -> TranslationPart {
            let understoodText: String?
            if destination.chineseOriginal(value, language: language, observed: names) != nil
                || LanguageDetection.canSkip(understood: understood, detected: language, text: value, names: names) {
                understoodText = destination.displayUnderstood(value, language: language, observed: names)
            } else {
                understoodText = nil
            }
            return TranslationPart(text: value, language: language, understoodText: understoodText)
        }
        let parts: [TranslationPart]
        if required {
            // A separate ASR stage heard a language the user does not understand.
            // The target-looking transcript alone cannot invalidate that evidence.
            parts = [TranslationPart(text: text, language: language, understoodText: nil)]
        } else if let turns {
            parts = turns.map { turn in
                let names = Set(turn.languages ?? []).union(LanguageDetection.names(in: turn.text, reported: turn.language))
                return part(turn.text, language: turn.language, names: names.sorted())
            }
        } else if detected.count > 1 {
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = text
            var located = Set<String>()
            let sentences = tokenizer.tokens(for: text.startIndex..<text.endIndex).map { range in
                let line = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                let source = LanguageDetection.dominantName(line)
                let names = LanguageDetection.names(in: line, reported: source)
                let sentence = part(line, language: source, names: names)
                if sentence.understoodText == nil { located.formUnion(names) }
                return sentence
            }
            parts = LanguageDetection.needsWholeTranslation(audioLanguages: asrLanguages, understood: understood, located: located)
                ? [TranslationPart(text: text, language: language, understoodText: nil)] : sentences
        } else {
            parts = [TranslationPart(text: text, language: language, understoodText: nil)]
        }
        guard parts.contains(where: { $0.understoodText == nil }) else {
            response.displayUnderstood(in: destination)
            return response
        }
        guard let mt = options.mt else {
            response.translationError = "Translation model is unavailable."
            return response
        }
        if request.emitOriginal == true {
            var original = response
            original.stage = "original"
            try emit(original)
        }
        do {
            if translator == nil {
                try leases.hold(mt)
                usesHYMT = HYMTAdapter.usesAdapter(in: mt)
            }
            if usesHYMT, HYMTAdapter.language(target) == nil { throw HYMTAdapter.AdapterError.unsupportedLanguage(target) }
            if translator == nil {
                translator = try await LLMModelFactory.shared.loadContainer(
                    from: mt, using: #huggingFaceTokenizerLoader())
                mtLoads += 1
            }
            guard let translator else { throw WorkerError.invalid("Unable to load translation model.") }
            var lines: [String] = []
            for (index, part) in parts.enumerated() {
                let line: String
                if let original = part.understoodText {
                    line = original
                } else {
                    let translated = try await translate(part.text, target: target, source: part.language,
                                                         using: translator, written: request.text != nil)
                    line = destination.display(translated)
                }
                if part.understoodText == nil || line != part.text { turns?[index].translation = line }
                lines.append(line)
            }
            response.translation = lines.joined(separator: turns == nil ? " " : "\n")
            response.speakerTurns = turns
        } catch { response.translationError = error.localizedDescription }
        return response
    }

    private func translate(_ text: String, target: String, source: String?, using translator: ModelContainer, written: Bool = false) async throws -> String {
        var remainder = text[...]
        var output = [String]()
        while !remainder.isEmpty {
            let prefix = remainder.prefix(400)
            let boundary = prefix.count < remainder.count
                ? (prefix.lastIndex(where: { ".!?。！？\n".contains($0) }).map { prefix.index(after: $0) }
                   ?? prefix.lastIndex(where: \.isWhitespace) ?? prefix.endIndex)
                : prefix.endIndex
            let end = boundary == remainder.startIndex ? prefix.endIndex : boundary
            let chunk = String(remainder[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            remainder = remainder[end...]
            guard !chunk.isEmpty else { continue }
            let result: String
            mtDecodes += 1
            if usesHYMT {
                result = try await HYMTAdapter.translate(chunk, target: target, source: source ?? LanguageDetection.dominantName(chunk), model: translator)
            } else {
                let session = ChatSession(translator, instructions: Self.translationInstructions(for: chunk, target: target, written: written),
                                          generateParameters: GenerateParameters(maxTokens: 512, temperature: 0))
                result = try await session.respond(to: chunk)
            }
            let line = result.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { throw WorkerError.invalid("Translation model produced an empty response.") }
            output.append(line)
        }
        return output.joined(separator: " ")
    }

    private static func translationInstructions(for text: String, target: String, written: Bool) -> String {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        let words = tokenizer.tokens(for: text.startIndex..<text.endIndex)
        if words.count == 1, text[words[0]].contains(where: \.isLetter) {
            return "You are a bilingual dictionary. Translate the user's word into \(target) "
                + "in its usual conversational sense. Output just the word or short phrase."
        }
        if written {
            return "Translate the following text accurately into \(target). Do not summarize. "
                + "Render negative statements as negative; retain the complete subject and all named entities. "
                + "Output only the translation."
        }
        return "Translate the following source subtitle into \(target). "
            + "Output only the translation, preserving names, numbers and meaning. "
            + "Translate every sentence in order. Keep times, locations and dates exactly as stated."
    }

}

@main
enum Worker {
    private static func write(_ response: Response, to output: FileHandle) throws {
        var data = try JSONEncoder().encode(response)
        data.append(10)
        try output.write(contentsOf: data)
    }

    static func main() async {
        // Some MLX loaders print status messages. Keep stdout exclusively for the protocol.
        let saved = dup(STDOUT_FILENO)
        guard saved >= 0, dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else { exit(1) }
        let output = FileHandle(fileDescriptor: saved, closeOnDealloc: true)
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            if arguments == ["--supports-text-config"] {
                var config = Data()
                while let chunk = try FileHandle.standardInput.read(upToCount: 16_384), !chunk.isEmpty {
                    guard config.count + chunk.count <= 1_000_000 else { throw WorkerError.invalid("Model configuration too large.") }
                    config.append(chunk)
                }
                guard let json = try JSONSerialization.jsonObject(with: config) as? [String: Any],
                      let type = json["model_type"] as? String else { throw WorkerError.invalid("Missing model architecture.") }
                exit(await LLMTypeRegistry.shared.contains(type, configuration: config) ? 0 : 3)
            }
            if arguments.first == "--validate" {
                guard arguments.count == 3 else { throw WorkerError.invalid("Usage: --validate KIND MODEL_DIRECTORY") }
                let directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
                switch arguments[1] {
                case "vad": _ = try SileroVAD.fromModelDirectory(directory)
                case "asr": _ = try await Qwen3ASRModel.fromModelDirectory(directory)
                case "diarization": _ = try SortformerModel.fromModelDirectory(directory)
                case "mt":
                    let model = try await LLMModelFactory.shared.loadContainer(from: directory, using: #huggingFaceTokenizerLoader())
                    // Also probe the tokenizer chat template expected by the translation path.
                    if HYMTAdapter.usesAdapter(in: directory) {
                        _ = try await HYMTAdapter.translate("Bonjour.", target: "English", source: "French", model: model, maxTokens: 2)
                    } else {
                        let chat = ChatSession(model, instructions: "Translate into English.", generateParameters: GenerateParameters(maxTokens: 2, temperature: 0))
                        _ = try await chat.respond(to: "Bonjour.")
                    }
                default: throw WorkerError.invalid("Unsupported model role.")
                }
                return
            }
            let runtime = Runtime(try Options(arguments: arguments))
            Memory.cacheLimit = 64 * 1024 * 1024
            while let line = readLine() {
                var id = ""
                var response: Response
                do {
                    let request = try JSONDecoder().decode(Request.self, from: Data(line.utf8))
                    id = request.id
                    response = try await runtime.process(request) { try write($0, to: output) }
                    if request.metrics == true { response.metrics = runtime.metrics() }
                } catch {
                    response = Response(id: id, error: error.localizedDescription)
                }
                try write(response, to: output)
            }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}
