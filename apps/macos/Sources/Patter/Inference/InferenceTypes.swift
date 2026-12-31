import Accelerate
import Foundation
import PatterLanguageKit

extension CohereTranscription {
    static func isModel(_ directory: URL) -> Bool {
        if directory.lastPathComponent.hasPrefix("cohere-transcribe-2-") { return true }
        guard let data = try? Data(contentsOf: directory.appending(path: "config.json")),
              let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return config["model_type"] as? String == "cohere_asr_v2"
    }

    static func preferences(_ defaults: UserDefaults = .standard) -> Self {
        let code = defaults.string(forKey: "cohereLanguage") ?? "auto"
        return Self(language: languages.contains(code) ? code : "auto",
                    clean: defaults.bool(forKey: "cohereClean"),
                    wordTimestamps: defaults.bool(forKey: "cohereWordTimestamps"))
    }
}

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
    var translations: [String]?
    var translationError: String?
    var language: String?
    var error: String?
    var speakerTurns: [SpeakerTurn]?
    var languages: [String]?
    var words: [TimedWord]?
    /// What each image of a request says, in the same order.
    var texts: [String]?
}

struct LocalInferenceInput: Codable {
    var control: String?
    var pcm16Base64: String?
    var targetLanguage: String?
    var alternateTargetLanguage: String?
    var nativeLanguage: String?
    var allowNativeCaptions: Bool?
    var sourceID: String?
    var cacheScope: String?
    var isDraft: Bool?
    var skipLanguages: [String]?
    var text: String?
    var texts: [String]?
    var sourceLanguage: String?
    var requiresTranslation: Bool?
    var id: String?
    var emitOriginal: Bool?
    var streamPartials: Bool?
    var cohere: CohereTranscription?
    /// Encoded crops of a page for the OCR model, one paragraph each.
    var images: [Data]?
}

/// Both the bundled worker and standard WAV endpoints consume this exact encoding.
enum InferencePCM {
    static func encode(_ samples: [Float]) -> Data {
        let count = samples.count
        guard count > 0 else { return Data() }
        // Fast vectorized vDSP path when all samples are finite (a single NaN/Inf poisons vDSP_sve).
        var sum: Float = 0
        samples.withUnsafeBufferPointer { ptr in
            vDSP_sve(ptr.baseAddress!, 1, &sum, vDSP_Length(count))
        }
        var out = Data(count: count * MemoryLayout<Int16>.size)
        if sum.isFinite {
            var scale: Float = 32768.0
            var low: Float = -32768.0
            var high: Float = 32767.0
            let chunkCap = min(count, 4096)
            var scratch = [Float](repeating: 0, count: chunkCap)
            out.withUnsafeMutableBytes { rawOut in
                let dstBase = rawOut.bindMemory(to: Int16.self).baseAddress!
                samples.withUnsafeBufferPointer { src in
                    let srcBase = src.baseAddress!
                    scratch.withUnsafeMutableBufferPointer { tmp in
                        let tmpBase = tmp.baseAddress!
                        var offset = 0
                        while offset < count {
                            let n = min(chunkCap, count - offset)
                            let len = vDSP_Length(n)
                            vDSP_vsmul(srcBase.advanced(by: offset), 1, &scale, tmpBase, 1, len)
                            vDSP_vclip(tmpBase, 1, &low, &high, tmpBase, 1, len)
                            vDSP_vfixr16(tmpBase, 1, dstBase.advanced(by: offset), 1, len)
                            offset += n
                        }
                    }
                }
            }
            return out
        }
        out.withUnsafeMutableBytes { rawOut in
            let dst = rawOut.bindMemory(to: Int16.self)
            for i in 0..<count {
                let value = samples[i]
                guard value.isFinite else { dst[i] = 0; continue }
                let bounded = max(-1, min(1, value))
                let scaled = Int((bounded * 32768).rounded())
                dst[i] = Int16(clamping: scaled).littleEndian
            }
        }
        return out
    }
}
