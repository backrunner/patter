import Accelerate
import CryptoKit
import Foundation
import MLX
import MLXAudioSTT

final class SpeechTranscription {
    private var scopes: [String: [SHA256.Digest: ASRTranscript]] = [:]
    private var recent = [String]()
    private(set) var cacheHits = 0
    private(set) var decoderCalls = 0

    func finish(_ scope: String?) {
        guard let scope else { return }
        scopes.removeValue(forKey: scope)
        recent.removeAll { $0 == scope }
    }

    func run(_ model: Qwen3ASRModel, audio: MLXArray, scope: String?) -> ASRTranscript {
        // Longer pauses often separate speakers and languages. Decode both sides independently
        // so the first language token does not force every later sentence into that language.
        let count = audio.dim(0)
        if count < 80_000 && scope == nil { return decode(model, audio: audio) }
        let samples = audio.asType(.float32).asArray(Float.self)
        if let scope {
            recent.removeAll { $0 == scope }
            recent.append(scope)
            if recent.count > 16 { scopes.removeValue(forKey: recent.removeFirst()) }
        }
        func recognize(_ range: Range<Int>) -> ASRTranscript {
            let key = scope.map { _ in
                samples.withUnsafeBufferPointer { buffer -> SHA256.Digest in
                    let bytes = UnsafeRawBufferPointer(UnsafeBufferPointer(rebasing: buffer[range]))
                    var hash = SHA256()
                    hash.update(bufferPointer: bytes)
                    return hash.finalize()
                }
            }
            if let scope, let key, let previous = scopes[scope]?[key] {
                cacheHits += 1
                return previous
            }
            let chunk = range.count == count ? audio : audio[range]
            let result = decode(model, audio: chunk)
            if let scope, let key {
                if scopes[scope, default: [:]].count >= 32 { scopes[scope] = [:] }
                scopes[scope, default: [:]][key] = result
            }
            return result
        }
        guard count >= 80_000 else { return recognize(0..<count) }
        var cuts = [0]
        var quietStart: Int?
        let window = 320
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for offset in stride(from: 0, through: count - window, by: window) {
                var rms = Float.zero
                vDSP_rmsqv(base + offset, 1, &rms, vDSP_Length(window))
                if rms < 0.002 {
                    if quietStart == nil { quietStart = offset }
                } else if let start = quietStart {
                    if offset - start >= 7_680, start - (cuts.last ?? 0) >= 12_000, count - offset >= 6_400 {
                        cuts.append((start + offset) / 2)
                    }
                    quietStart = nil
                }
            }
        }
        guard cuts.count > 1 else { return recognize(0..<count) }
        cuts.append(count)
        let segments = zip(cuts, cuts.dropFirst()).map { recognize($0..<$1) }
        return ASRTranscript.joined(segments)
    }

    private func decode(_ model: Qwen3ASRModel, audio: MLXArray) -> ASRTranscript {
        decoderCalls += 1
        let result = model.generate(audio: audio, maxTokens: 256, temperature: 0)
        return ASRTranscript.decode(result.text, reported: result.language, supported: model.config.supportLanguages)
    }
}
