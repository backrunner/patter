import Foundation
import NaturalLanguage

struct SpeakerTurn: Codable {
    var start: Double
    var end: Double
    var speakers: [Int]
    var text: String
    var language: String?
    var translation: String?
    var languages: [String]?
}

struct InferenceResult: Codable {
    let id: String
    var stage: String?
    var text: String?
    var translation: String?
    var translationError: String?
    var language: String?
    var error: String?
    var speakerTurns: [SpeakerTurn]?
    var languages: [String]?
}

struct LocalInferenceInput: Codable {
    var pcm16Base64: String?
    var targetLanguage: String?
    var sourceID: String?
    var cacheScope: String?
    var isDraft: Bool?
    var skipLanguages: [String]?
    var text: String?
    var sourceLanguage: String?
    var requiresTranslation: Bool?
    var id: String?
    var emitOriginal: Bool?
}

/// Both the bundled worker and standard WAV endpoints consume this exact encoding.
enum InferencePCM {
    static func encode(_ samples: [Float]) -> Data {
        let pcm = samples.map { value -> Int16 in
            guard value.isFinite else { return 0 }
            let bounded = max(-1, min(1, value))
            let scaled = Int((bounded * 32768).rounded())
            return Int16(clamping: scaled).littleEndian
        }
        return pcm.withUnsafeBytes { Data($0) }
    }
}

/// The pipeline submits one bounded segment at a time. The child retains model weights.
final class InferenceWorker {
    let process: Process
    private let input: FileHandle
    private let output: FileHandle
    private let io = DispatchQueue(label: "app.patter.inference.pipe")
    private var buffer = Data()

    init(asr: URL, mt: URL?, diarizer: URL? = nil, vad: URL? = nil, executable: URL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/patter-mlx-worker")) throws {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw PatterError(l("The local inference worker is missing.", "应用内缺少本地推理组件。"))
        }
        process = Process()
        process.executableURL = executable
        var arguments = ["--asr", asr.path]
        if let mt { arguments += ["--mt", mt.path] }
        if let diarizer { arguments += ["--diarization", diarizer.path] }
        if let vad { arguments += ["--vad", vad.path] }
        process.arguments = arguments
        let incoming = Pipe(), outgoing = Pipe()
        process.standardInput = incoming
        process.standardOutput = outgoing
        process.standardError = FileHandle.standardError
        input = incoming.fileHandleForWriting
        output = outgoing.fileHandleForReading
        do { try process.run() }
        catch { throw PatterError("MLX worker · " + error.localizedDescription) }
    }

    func run(samples: [Float], target: String?, sourceID: String? = nil, cacheScope:String? = nil, isDraft:Bool = false,
             skipLanguages: [String] = [], original: ((InferenceResult) -> Void)? = nil,
             completion: @escaping (Result<InferenceResult, Error>) -> Void) {
        let request = LocalInferenceInput(pcm16Base64: InferencePCM.encode(samples).base64EncodedString(), targetLanguage: target,
            sourceID: sourceID, cacheScope: cacheScope, isDraft: isDraft, skipLanguages: skipLanguages)
        submit(request, original: original, completion: completion)
    }

    func translate(_ text: String, to target: String, language: String? = nil,
                   completion: @escaping (Result<InferenceResult, Error>) -> Void) {
        let message = LocalInferenceInput(targetLanguage: target, text: text, sourceLanguage: language)
        submit(message, original: nil, completion: completion)
    }

    func submit(_ message: LocalInferenceInput, original: ((InferenceResult) -> Void)?,
                        completion: @escaping (Result<InferenceResult, Error>) -> Void) {
        io.async { [self] in
            do {
                let id = UUID().uuidString
                var request = message
                request.id = id
                request.emitOriginal = original != nil
                var data = try JSONEncoder().encode(request)
                data.append(10)
                do { try input.write(contentsOf: data) }
                catch { throw PatterError("MLX input · " + error.localizedDescription) }
                while true {
                    let reply = try readReply()
                    guard reply.id == id else { throw PatterError(l("Unexpected inference reply.", "推理响应与当前片段不符。")) }
                    if let why = reply.error { throw PatterError(why) }
                    if reply.stage == "original" { original?(reply); continue }
                    completion(.success(reply))
                    break
                }
            } catch { completion(.failure(error)) }
        }
    }

    private func readReply() throws -> InferenceResult {
        while buffer.count < 1 << 20 {
            if let newline = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                return try JSONDecoder().decode(InferenceResult.self, from: line)
            }
            // Foundation's length-based pipe read may wait for all 8 KiB even
            // after the worker has flushed a complete short JSON line.
            var chunk = [UInt8](repeating: 0, count: 8192)
            let count = chunk.withUnsafeMutableBytes { Darwin.read(output.fileDescriptor, $0.baseAddress!, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                throw PatterError(l("Local inference stopped before returning captions.", "本地推理在返回字幕前退出。"))
            }
            buffer.append(contentsOf: chunk.prefix(count))
        }
        throw PatterError(l("Inference response exceeded the size limit.", "推理响应超过长度上限。"))
    }

    func stop() {
        if process.isRunning { process.terminate() }
    }
}
