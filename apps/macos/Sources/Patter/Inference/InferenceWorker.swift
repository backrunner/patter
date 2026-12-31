import Accelerate
import Darwin
import Foundation
import NaturalLanguage
import PatterLanguageKit

/// The pipeline submits one bounded segment at a time. The child retains model weights.
final class InferenceWorker {
    let process: Process
    private let input: FileHandle
    private let output: FileHandle
    private let io = DispatchQueue(label: "app.patter.inference.pipe")
    private var buffer = Data()
    private let usesCohere: Bool

    init(asr: URL, mt: URL?, draftMT: URL? = nil, diarizer: URL? = nil, vad: URL? = nil, separator: URL? = nil,
         separator3: URL? = nil, voiceprint: URL? = nil, ocr: URL? = nil,
         executable: URL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/patter-mlx-worker")) throws {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw PatterError(l("The local inference worker is missing.", "应用内缺少本地推理组件。"))
        }
        usesCohere = CohereTranscription.isModel(asr)
        process = Process()
        // The service can be launched from a background queue, but the user is
        // waiting for the current segment, including first-use Metal compilation.
        process.qualityOfService = .userInitiated
        process.executableURL = executable
        var arguments = ["--asr", asr.path]
        if let mt { arguments += ["--mt", mt.path] }
        if let draftMT { arguments += ["--draft-mt", draftMT.path] }
        if let diarizer { arguments += ["--diarization", diarizer.path] }
        if let vad { arguments += ["--vad", vad.path] }
        if let separator { arguments += ["--separator", separator.path] }
        if let separator3 { arguments += ["--separator-3spk", separator3.path] }
        if let voiceprint { arguments += ["--voiceprint", voiceprint.path] }
        if let ocr { arguments += ["--ocr", ocr.path] }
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

    func run(samples: [Float], target: String?, alternateTarget: String? = nil, nativeLanguage: String? = nil,
             allowNativeCaptions: Bool? = nil, sourceID: String? = nil, cacheScope: String? = nil, isDraft: Bool = false,
             skipLanguages: [String] = [], original: ((InferenceResult) -> Void)? = nil,
             completion: @escaping (Result<InferenceResult, Error>) -> Void) {
        let request = LocalInferenceInput(pcm16Base64: InferencePCM.encode(samples).base64EncodedString(),
            targetLanguage: target, alternateTargetLanguage: alternateTarget, nativeLanguage: nativeLanguage,
            allowNativeCaptions: allowNativeCaptions, sourceID: sourceID, cacheScope: cacheScope,
            isDraft: isDraft, skipLanguages: skipLanguages, cohere: usesCohere ? .preferences() : nil)
        submit(request, original: original, completion: completion)
    }

    func reclaim(completion: @escaping (Result<InferenceResult, Error>) -> Void = { _ in }) {
        submit(LocalInferenceInput(control: "reclaim"), original: nil, completion: completion)
    }

    func prewarm(targetLanguage: String? = nil,
                 completion: @escaping (Result<InferenceResult, Error>) -> Void = { _ in }) {
        submit(LocalInferenceInput(control: "prewarm", targetLanguage: targetLanguage), original: nil, completion: completion)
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
                    if reply.stage == "asr_partial" || reply.stage == "original" || reply.stage == "partial" { original?(reply); continue }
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
        try? input.close()
        let child = process
        if child.isRunning {
            let pid = child.processIdentifier
            child.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                if child.isRunning {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
        }
    }
}
