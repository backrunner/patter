import Accelerate
import Foundation
import MLX
import MLXAudioCore
import MLXAudioSTT
import Tokenizers

enum ASRModelKind: String, Equatable {
    case cohere2 = "cohere_asr_v2"
    case qwen3ASR = "qwen3_asr"
    case voxtralRealtime = "voxtral_realtime"
    case vibeVoice = "vibevoice"

    static func detect(fromConfigData data: Data) -> ASRModelKind? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let rawType = (json["model_type"] as? String)?.lowercased() {
            switch rawType {
            case "cohere_asr_v2": return .cohere2
            case "qwen3_asr": return .qwen3ASR
            case "voxtral_realtime": return .voxtralRealtime
            case "vibevoice", "vibevoice_asr": return .vibeVoice
            default: break
            }
        }
        if let architectures = json["architectures"] as? [String] {
            for arch in architectures {
                if arch == "CohereAsrV2ForConditionalGeneration" { return .cohere2 }
                if arch.contains("VibeVoiceForASR") { return .vibeVoice }
                if arch.contains("VoxtralRealtime") { return .voxtralRealtime }
                if arch.contains("Qwen3ASR") { return .qwen3ASR }
            }
        }
        return nil
    }

    static func detect(in directory: URL) -> ASRModelKind? {
        let configURL = directory.appending(path: "config.json")
        if let data = try? Data(contentsOf: configURL), let kind = detect(fromConfigData: data) {
            return kind
        }
        if FileManager.default.fileExists(atPath: directory.appending(path: "tekken.json").path) {
            return .voxtralRealtime
        }
        return nil
    }
}

enum ASRModel {
    case cohere2(CohereRecognizer)
    case qwen3(Qwen3ASRModel)
    case voxtralRealtime(VoxtralRealtimeModel, fastRunner: FastVoxtralRunner?)
    case vibeVoice(VibeVoiceASRModel, tokenizer: Tokenizers.Tokenizer?, fastRunner: FastVibeVoiceRunner?)

    static func load(from directory: URL) async throws -> ASRModel {
        let kind = ASRModelKind.detect(in: directory) ?? .qwen3ASR
        switch kind {
        case .cohere2:
            return .cohere2(try await CohereRecognizer(directory: directory))
        case .qwen3ASR:
            return .qwen3(try await Qwen3ASRModel.fromModelDirectory(directory))
        case .voxtralRealtime:
            let model = try VoxtralRealtimeModel.fromDirectory(directory)
            let tekken = try? TekkenTokenizer(tekkenURL: directory.appending(path: "tekken.json"))
            let fast = tekken.flatMap { FastVoxtralRunner(wrapping: model, tokenizer: $0) }
            return .voxtralRealtime(model, fastRunner: fast)
        case .vibeVoice:
            let model = try await VibeVoiceASRModel.fromModelDirectory(directory)
            let tokenizer: Tokenizers.Tokenizer?
            if let extracted = extractTokenizer(from: model) {
                tokenizer = extracted
            } else {
                tokenizer = try? await AutoTokenizer.from(modelFolder: directory)
            }
            let fastRunner = tokenizer.flatMap { FastVibeVoiceRunner(wrapping: model, tokenizer: $0) }
            return .vibeVoice(model, tokenizer: tokenizer, fastRunner: fastRunner)
        }
    }

    private static func extractTokenizer(from model: VibeVoiceASRModel) -> Tokenizers.Tokenizer? {
        for child in Mirror(reflecting: model).children where child.label == "tokenizer" {
            if let tok = child.value as? Tokenizers.Tokenizer { return tok }
        }
        return nil
    }
}

// MARK: - High-Quality 16 kHz -> 24 kHz Polyphase Sinc Resampler

enum AudioResampler {
    /// 16-tap Blackman-windowed sinc kernels for exact 3:2 upsampling (16 kHz -> 24 kHz).
    /// Output sample `3k` copies `x[2k]` verbatim; `3k + 1` interpolates at `2k + 2/3`;
    /// `3k + 2` interpolates at `2k + 4/3 = (2k + 1) + 1/3`.
    private static let halfTaps = 8
    private static let phaseTwoThirds: [Float] = makePhaseKernel(fractionalOffset: 2.0 / 3.0)
    private static let phaseOneThird: [Float] = makePhaseKernel(fractionalOffset: 1.0 / 3.0)

    private static func makePhaseKernel(fractionalOffset delta: Double) -> [Float] {
        // Cutoff at 0.92 * Nyquist of the 16 kHz source avoids aliasing while keeping 0..7.3 kHz flat.
        let cutoff = 0.92
        let n = halfTaps * 2
        var weights = [Double](repeating: 0, count: n)
        var sum = 0.0
        for idx in 0..<n {
            let offset = Double(idx - (halfTaps - 1)) - delta // range [-7 - delta .. +8 - delta]
            let sinc: Double
            if abs(offset) < 1e-12 {
                sinc = cutoff
            } else {
                let x = Double.pi * cutoff * offset
                sinc = sin(x) / (Double.pi * offset)
            }
            // Symmetric Blackman window centered at offset == 0 over [-halfTaps, +halfTaps].
            let u = (offset + Double(halfTaps)) / Double(n)
            let w: Double
            if u <= 0.0 || u >= 1.0 {
                w = 0.0
            } else {
                w = 0.42 - 0.5 * cos(2.0 * Double.pi * u) + 0.08 * cos(4.0 * Double.pi * u)
            }
            let val = sinc * w
            weights[idx] = val
            sum += val
        }
        let inv = sum != 0 ? 1.0 / sum : 1.0
        return weights.map { Float($0 * inv) }
    }

    /// Upsamples 16 kHz mono Float32 PCM to 24 kHz mono Float32 PCM (exact 3:2 ratio).
    static func resample16kTo24k(_ samples: [Float]) -> [Float] {
        var output = [Float]()
        appendIncremental16kTo24k(samples: samples, previous16kCount: 0, into: &output)
        return output
    }

    /// O(delta) bit-exact incremental 16 kHz -> 24 kHz upsampler for growing live audio buffers:
    /// preserves all interior 24 kHz samples whose 16-tap sinc support did not touch the previous
    /// right-edge clamp (`basePair + 10 <= previous16kCount`) and recomputes only the ~10-sample
    /// right-boundary overlap plus newly appended samples.
    static func appendIncremental16kTo24k(
        samples: [Float],
        previous16kCount: Int,
        into output: inout [Float]
    ) {
        let n = samples.count
        guard n > 0 else {
            output.removeAll(keepingCapacity: true)
            return
        }
        let outCount = (n * 3 + 1) / 2
        let taps = halfTaps * 2
        let centerOffset = halfTaps - 1

        let safePairs: Int
        if previous16kCount >= 12,
           previous16kCount <= n,
           output.count == (previous16kCount * 3 + 1) / 2 {
            safePairs = max(0, (previous16kCount - (taps - centerOffset + 1)) / 2)
        } else {
            safePairs = 0
        }
        let keepOut = min(output.count, safePairs * 3)
        if output.count < outCount {
            output.append(contentsOf: repeatElement(Float(0), count: outCount - output.count))
        } else if output.count > outCount {
            output.removeSubrange(outCount..<output.count)
        }

        let k23 = phaseTwoThirds
        let k13 = phaseOneThird

        samples.withUnsafeBufferPointer { src in
            guard let sPtr = src.baseAddress else { return }
            k23.withUnsafeBufferPointer { p23 in
                k13.withUnsafeBufferPointer { p13 in
                    output.withUnsafeMutableBufferPointer { dst in
                        guard let dPtr = dst.baseAddress else { return }
                        let k23Ptr = p23.baseAddress!
                        let k13Ptr = p13.baseAddress!

                        @inline(__always)
                        func convolve(anchor: Int, kernel: UnsafePointer<Float>) -> Float {
                            let start = anchor - centerOffset
                            if start >= 0 && start + taps <= n {
                                var acc: Float = 0
                                vDSP_dotpr(sPtr + start, 1, kernel, 1, &acc, vDSP_Length(taps))
                                return acc
                            }
                            var acc: Float = 0
                            for j in 0..<taps {
                                let clamped = max(0, min(n - 1, start + j))
                                acc += sPtr[clamped] * kernel[j]
                            }
                            return acc
                        }

                        var outIdx = keepOut
                        var basePair = (keepOut / 3) * 2
                        while outIdx + 2 < outCount {
                            dPtr[outIdx] = sPtr[min(basePair, n - 1)]
                            dPtr[outIdx + 1] = convolve(anchor: basePair, kernel: k23Ptr)
                            dPtr[outIdx + 2] = convolve(anchor: basePair + 1, kernel: k13Ptr)
                            outIdx += 3
                            basePair += 2
                        }
                        if outIdx < outCount {
                            dPtr[outIdx] = sPtr[min(basePair, n - 1)]
                            if outIdx + 1 < outCount {
                                dPtr[outIdx + 1] = convolve(anchor: basePair, kernel: k23Ptr)
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - VibeVoice Structured & Streaming Transcript Parser

enum VibeVoiceTranscriptParser {
    private static let specialMarkers = [
        "<|text_chunk_end|>",
        "<|object_ref_start|>",
        "<|object_ref_end|>",
        "<|box_start|>",
        "<|speech_start|>",
        "<|speech_end|>",
        "<|speech_pad|>",
        "<|im_start|>",
        "<|im_end|>",
        "<|endoftext|>",
    ]

    private static let nonSpeechTags: Set<String> = [
        "[silence]", "[music]", "[noise]", "[background noise]", "[background music]",
        "[environmental sounds]", "[applause]", "[laughter]", "[singing]", "[sigh]",
        "[cough]", "[breath]", "[unintelligible]", "(silence)", "(music)", "(noise)",
    ]

    struct Segment: Equatable {
        let speaker: String?
        let content: String
        let start: Double?
        let end: Double?
    }

    /// Extracts clean caption text from either VibeVoice long-form JSON output or VibeVoice streaming output,
    /// gracefully handling partial/in-progress JSON chunks during live decoding.
    static func extractText(from raw: String) -> String {
        let cleaned = stripSpecialMarkers(raw)
        guard !cleaned.isEmpty else { return "" }

        let segments = parseSegments(cleaned)
        if !segments.isEmpty {
            let texts = segments
                .map { cleanContent($0.content) }
                .filter { !$0.isEmpty }
            return texts.joined(separator: " ")
        }

        // Handle partial/in-progress JSON (common while streaming partial captions before closing `}`).
        if looksLikeJSON(cleaned) {
            let partial = extractPartialJSONContents(cleaned)
                .map { cleanContent($0) }
                .filter { !$0.isEmpty }
            return partial.joined(separator: " ")
        }

        // Handle plain or speaker-prefixed streaming lines (`Speaker 0: ...`, `[Speaker 1]: ...`).
        let lines = cleaned
            .components(separatedBy: .newlines)
            .map { stripSpeakerPrefix($0) }
            .map { cleanContent($0) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: " ")
    }

    static func parseSegments(_ raw: String) -> [Segment] {
        let cleaned = stripSpecialMarkers(raw)
        guard !cleaned.isEmpty else { return [] }

        // Strip markdown ```json ... ``` fences if present.
        let body = stripCodeFences(cleaned)

        // 1. Standard single JSON array or object (VibeVoice long-form / complete streaming JSON).
        if let data = body.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) {
            let parsed = segments(fromJSONObject: json)
            if !parsed.isEmpty { return parsed }
        }

        // 2. Embedded JSON array or object surrounded by prose.
        if let firstOpen = body.firstIndex(where: { $0 == "[" || $0 == "{" }),
           let lastClose = body.lastIndex(where: { $0 == "]" || $0 == "}" }),
           lastClose > firstOpen {
            let slice = String(body[firstOpen...lastClose])
            if let data = slice.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) {
                let parsed = segments(fromJSONObject: json)
                if !parsed.isEmpty { return parsed }
            }
        }

        // 3. Concatenated JSON objects / JSONL emitted across streaming windows (`{...}\n{...}`).
        var streamed = [Segment]()
        var depth = 0
        var inString = false
        var escaped = false
        var startIdx: String.Index?

        for idx in body.indices {
            let ch = body[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
                continue
            }
            if ch == "\"" {
                inString = true
            } else if ch == "{" {
                if depth == 0 { startIdx = idx }
                depth += 1
            } else if ch == "}" {
                depth -= 1
                if depth == 0, let begin = startIdx {
                    let objSlice = String(body[begin...idx])
                    if let data = objSlice.data(using: .utf8),
                       let json = try? JSONSerialization.jsonObject(with: data) {
                        streamed.append(contentsOf: segments(fromJSONObject: json))
                    }
                    startIdx = nil
                } else if depth < 0 {
                    depth = 0
                    startIdx = nil
                }
            }
        }
        return streamed
    }

    private static func segments(fromJSONObject json: Any) -> [Segment] {
        let items: [[String: Any]]
        if let arr = json as? [[String: Any]] {
            items = arr
        } else if let dict = json as? [String: Any] {
            items = [dict]
        } else {
            return []
        }
        return items.compactMap { item in
            let lowered = Dictionary(uniqueKeysWithValues: item.map { ($0.key.lowercased(), $0.value) })
            guard let rawContent = (lowered["content"] ?? lowered["text"]) as? String else { return nil }
            let speakerVal = lowered["speaker"] ?? lowered["speaker id"] ?? lowered["speaker_id"]
            let speaker: String?
            if let s = speakerVal as? String {
                speaker = s
            } else if let n = speakerVal as? NSNumber {
                speaker = n.stringValue
            } else {
                speaker = nil
            }
            let start = (lowered["start time"] ?? lowered["start"]) as? Double
                ?? ((lowered["start time"] ?? lowered["start"]) as? NSNumber)?.doubleValue
            let end = (lowered["end time"] ?? lowered["end"]) as? Double
                ?? ((lowered["end time"] ?? lowered["end"]) as? NSNumber)?.doubleValue
            return Segment(speaker: speaker, content: rawContent, start: start, end: end)
        }
    }

    private static func looksLikeJSON(_ text: String) -> Bool {
        let trimmed = stripCodeFences(text).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("{") || trimmed.hasPrefix("[")
            || trimmed.contains("\"Content\"") || trimmed.contains("\"content\"")
    }

    /// Scans partial JSON for `"Content": "..."` / `"content": "..."` string values,
    /// including a trailing unclosed string while tokens are still arriving.
    private static func extractPartialJSONContents(_ text: String) -> [String] {
        let pattern = #""(?:[Cc]ontent|text)"\s*:\s*""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var results = [String]()
        for match in matches {
            let valueStart = match.range.location + match.range.length
            guard valueStart < ns.length else { continue }
            guard let swiftStart = Range(NSRange(location: valueStart, length: 0), in: text)?.lowerBound else {
                continue
            }
            var buffer = ""
            var escaped = false
            var idx = swiftStart
            while idx < text.endIndex {
                let ch = text[idx]
                if escaped {
                    switch ch {
                    case "n": buffer.append("\n")
                    case "t": buffer.append("\t")
                    case "\"": buffer.append("\"")
                    case "\\": buffer.append("\\")
                    case "/": buffer.append("/")
                    default: buffer.append(ch)
                    }
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    break
                } else {
                    buffer.append(ch)
                }
                idx = text.index(after: idx)
            }
            if !buffer.isEmpty { results.append(buffer) }
        }
        return results
    }

    private static func stripSpecialMarkers(_ raw: String) -> String {
        var text = raw
        for marker in specialMarkers {
            text = text.replacingOccurrences(of: marker, with: "")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripCodeFences(_ text: String) -> String {
        var out = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if out.hasPrefix("```") {
            if let nl = out.firstIndex(of: "\n") {
                out = String(out[out.index(after: nl)...])
            }
            if out.hasSuffix("```") {
                out = String(out.dropLast(3))
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripSpeakerPrefix(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let stripped = trimmed.replacing(
            /^(?:\[?\s*(?:Speaker|SPEAKER|spk|说话人)\s*[A-Za-z0-9_-]*\s*\]?\s*[:：]\s*)+/,
            with: ""
        )
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanContent(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if nonSpeechTags.contains(trimmed.lowercased()) { return "" }
        return trimmed
    }
}
