import Accelerate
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
#if os(iOS)
import os
#endif

private enum WorkerError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        switch self { case .invalid(let message): return message }
    }
}

private struct Request: Decodable {
    let id: String
    let control: String?
    let pcm16Base64: String?
    let audioPath: String?
    let targetLanguage: String?
    let alternateTargetLanguage: String?
    let nativeLanguage: String?
    let allowNativeCaptions: Bool?
    let emitOriginal: Bool?
    let streamPartials: Bool?
    let text: String?
    let texts: [String]?
    let sourceLanguage: String?
    let requiresTranslation: Bool?
    let sourceID: String?
    let skipLanguages: [String]?
    let cacheScope: String?
    let isDraft: Bool?
    let metrics: Bool?
    let cohere: CohereTranscription?
    /// Encoded crops of a page, each holding one paragraph to read.
    let images: [Data]?

    /// Audio is what remains when a request carries neither text nor images.
    var isAudio: Bool { text == nil && texts == nil && images == nil }

    func loadAudio() throws -> (array: MLXArray, samples: [Float]?) {
        let maxSeconds = 30
        switch (pcm16Base64, audioPath) {
        case let (.some(encoded), nil):
            let maxBytes = 16_000 * maxSeconds * 2
            guard encoded.utf8.count <= ((maxBytes + 2) / 3) * 4,
                  let bytes = Data(base64Encoded: encoded), !bytes.isEmpty,
                  bytes.count <= maxBytes, bytes.count.isMultiple(of: 2) else {
                throw WorkerError.invalid("Invalid PCM16 payload (must be 16 kHz mono, up to 30 seconds).")
            }
            let count = bytes.count / 2
            var samples = [Float](repeating: 0, count: count)
            bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                let int16Ptr = base.assumingMemoryBound(to: Int16.self)
                // Apple Silicon is little-endian; vDSP converts Int16 -> Float32 vectorized.
                vDSP_vflt16(int16Ptr, 1, &samples, 1, vDSP_Length(count))
                var scale: Float = 32768.0
                vDSP_vsdiv(samples, 1, &scale, &samples, 1, vDSP_Length(count))
            }
            return (MLXArray(samples), samples)
        case let (nil, .some(path)):
            let url = URL(fileURLWithPath: path)
            let file = try AVAudioFile(forReading: url)
            let seconds = Double(file.length) / file.processingFormat.sampleRate
            guard seconds.isFinite, seconds > 0, seconds <= Double(maxSeconds) else {
                throw WorkerError.invalid("Provide one audio segment of at most 30 seconds.")
            }
            let array = try loadAudioArray(from: url, sampleRate: 16_000).1
            return (array, nil)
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
    var translations: [String]?
    var speakerTurns: [SpeakerTurn]?
    var languages: [String]?
    var translationError: String?
    var error: String?
    var metrics: [String: Int]?
    var words: [TimedWord]?
    var texts: [String]?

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
    let draftMT: URL?
    let diarization: URL?
    let vad: URL?
    let separator: URL?
    let separator3: URL?
    let voiceprint: URL?
    let ocr: URL?

    init(arguments: [String]) throws {
        var paths = [String: URL]()
        var index = 0
        while index < arguments.count {
            let option = arguments[index]
            guard ["--asr", "--mt", "--draft-mt", "--diarization", "--vad", "--separator", "--separator-3spk", "--voiceprint", "--ocr"].contains(option),
                  paths[option] == nil, index + 1 < arguments.count else {
                throw WorkerError.invalid("Usage: patter-mlx-worker [--asr DIRECTORY] [--mt DIRECTORY] [--draft-mt DIRECTORY] [--diarization DIRECTORY] [--vad DIRECTORY] [--separator DIRECTORY] [--separator-3spk DIRECTORY] [--voiceprint DIRECTORY] [--ocr DIRECTORY]")
            }
            paths[option] = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
            index += 2
        }
        guard paths["--asr"] != nil || paths["--mt"] != nil || paths["--ocr"] != nil else { throw WorkerError.invalid("Provide an ASR, translation or OCR model directory.") }
        vad = paths["--vad"]
        diarization = paths["--diarization"]
        separator = paths["--separator"]
        separator3 = paths["--separator-3spk"]
        voiceprint = paths["--voiceprint"]
        ocr = paths["--ocr"]
        asr = paths["--asr"]
        mt = paths["--mt"]
        draftMT = paths["--draft-mt"]
    }
}

private struct TranslationPart {
    let text: String
    let language: String?
    let understoodText: String?
    let destination: TranslationTarget
}

/// Caches parsed `Tokenizer` instances (9–16 MB `tokenizer.json` BPE merges & vocab) across
/// idle weight evictions so reloading a translation model skips JSON deserialization completely.
private actor CachingTokenizerLoader: TokenizerLoader {
    static let shared = CachingTokenizerLoader()
    private let underlying = #huggingFaceTokenizerLoader()
    private var cached: [String: (signature: String, tokenizer: any MLXLMCommon.Tokenizer)] = [:]

    private static func signature(for directory: URL) -> String {
        var parts = [String]()
        for name in ["tokenizer.json", "tokenizer_config.json", "chat_template.jinja"] {
            let url = directory.appending(path: name)
            if let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
               let sz = vals.fileSize {
                let mtime = Int64((vals.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)
                parts.append("\(name):\(sz):\(mtime)")
            }
        }
        return parts.joined(separator: "|")
    }

    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let key = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let sig = Self.signature(for: directory)
        if let entry = cached[key], entry.signature == sig {
            return entry.tokenizer
        }
        let loaded = try await underlying.load(from: directory)
        if cached.count >= 8, let firstKey = cached.keys.first {
            cached.removeValue(forKey: firstKey)
        }
        cached[key] = (sig, loaded)
        return loaded
    }

    func clear() {
        cached.removeAll()
    }
}

/// Thread-safe memory pressure flag bridged from GCD's memory pressure source into the serial worker loop.
private final class PressureMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var pendingLevel: UInt = 0
    private var source: DispatchSourceMemoryPressure?

    init() {
        let queue = DispatchQueue(label: "app.patter.worker.memory-pressure", qos: .utility)
        let monitor = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: queue)
        monitor.setEventHandler { [weak self] in
            guard let self else { return }
            let event = monitor.data.rawValue
            self.lock.withLock { self.pendingLevel |= event }
        }
        monitor.resume()
        source = monitor
    }

    deinit { source?.cancel() }

    func takePending() -> DispatchSource.MemoryPressureEvent {
        let raw = lock.withLock {
            let value = pendingLevel
            pendingLevel = 0
            return value
        }
        return DispatchSource.MemoryPressureEvent(rawValue: raw)
    }
}

enum WorkerTextChunker {
    static func splitChunks(_ text: String, maxCharacters: Int = 400) -> [String] {
        let trimmedInput = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else { return [] }
        guard trimmedInput.count > maxCharacters else { return [trimmedInput] }

        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = trimmedInput
        let ranges = tokenizer.tokens(for: trimmedInput.startIndex..<trimmedInput.endIndex)
        let closers = CharacterSet(charactersIn: "”’\"'）)]】》」』")

        func splitLongPiece(_ piece: Substring) -> [String] {
            var rem = piece
            var parts = [String]()
            while !rem.isEmpty {
                let ws = rem.prefix(while: \.isWhitespace)
                rem = rem[ws.endIndex...]
                guard !rem.isEmpty else { break }
                let window = rem.prefix(maxCharacters)
                if window.endIndex == rem.endIndex {
                    parts.append(String(rem).trimmingCharacters(in: .whitespacesAndNewlines))
                    break
                }
                let half = window.dropFirst(window.count / 2)
                func afterPunct(_ idx: String.Index) -> String.Index {
                    var next = window.index(after: idx)
                    while next < window.endIndex, window[next].unicodeScalars.allSatisfy({ closers.contains($0) }) {
                        next = window.index(after: next)
                    }
                    return next
                }
                let boundary: String.Index
                if let major = half.lastIndex(where: { ";；:：—…\n".contains($0) }) {
                    boundary = afterPunct(major)
                } else if let minor = half.lastIndex(where: { ",，、".contains($0) }) {
                    boundary = afterPunct(minor)
                } else if let term = half.lastIndex(where: { ".!?。！？".contains($0) }) {
                    boundary = afterPunct(term)
                } else if let space = half.lastIndex(where: \.isWhitespace) {
                    boundary = space
                } else {
                    boundary = window.endIndex
                }
                let end = boundary == rem.startIndex ? window.endIndex : boundary
                let sub = String(rem[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !sub.isEmpty { parts.append(sub) }
                rem = rem[end...]
            }
            return parts
        }

        guard !ranges.isEmpty else { return splitLongPiece(trimmedInput[...]) }
        var atomic = [String]()
        var cursor = trimmedInput.startIndex
        let unambiguousClosers = CharacterSet(charactersIn: "”’）)]】》」』")
        let asciiQuotes = CharacterSet(charactersIn: "\"'")
        let sentenceTerms = CharacterSet(charactersIn: ".!?。！？…")
        for idx in ranges.indices {
            let rawEnd = idx + 1 < ranges.count ? ranges[idx + 1].lowerBound : trimmedInput.endIndex
            var end = max(cursor, rawEnd)
            while end < trimmedInput.endIndex {
                let scalars = trimmedInput[end].unicodeScalars
                if scalars.allSatisfy({ unambiguousClosers.contains($0) }) {
                    end = trimmedInput.index(after: end)
                } else if scalars.allSatisfy({ asciiQuotes.contains($0) }),
                          end > cursor,
                          trimmedInput[trimmedInput.index(before: end)].unicodeScalars.allSatisfy({ sentenceTerms.contains($0) }) {
                    end = trimmedInput.index(after: end)
                } else {
                    break
                }
            }
            guard cursor < end else { continue }
            let slice = trimmedInput[cursor..<end]
            cursor = end
            let clean = slice.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            if clean.count <= maxCharacters {
                atomic.append(clean)
            } else {
                atomic.append(contentsOf: splitLongPiece(clean[...]))
            }
        }
        if cursor < trimmedInput.endIndex {
            let clean = trimmedInput[cursor...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                atomic.append(contentsOf: clean.count <= maxCharacters ? [clean] : splitLongPiece(clean[...]))
            }
        }

        var chunks = [String]()
        var current = ""
        for sentence in atomic {
            if current.isEmpty {
                current = sentence
            } else {
                let sep = (current.last.map { "。！？；，、”’）)】》」』".contains($0) } ?? false) ? "" : " "
                if current.count + sep.count + sentence.count <= maxCharacters {
                    current += sep + sentence
                } else {
                    chunks.append(current)
                    current = sentence
                }
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    private static func endsWithFullwidthCJKSentenceBoundary(_ text: String) -> Bool {
        var idx = text.endIndex
        while idx > text.startIndex {
            idx = text.index(before: idx)
            let ch = text[idx]
            if "。！？；：，、（）【】《》「」『』".contains(ch)
                || (ch.unicodeScalars.first.map { (0x3001...0x303F).contains($0.value) || (0xFF01...0xFF60).contains($0.value) } ?? false) {
                return true
            }
            if "\"'”’)]".contains(ch) { continue }
            return false
        }
        return false
    }

    static func joinTranslatedChunks(_ chunks: [String]) -> String {
        guard var result = chunks.first else { return "" }
        for piece in chunks.dropFirst() where !piece.isEmpty {
            if endsWithFullwidthCJKSentenceBoundary(result) {
                result += piece
            } else {
                result += (result.isEmpty ? "" : " ") + piece
            }
        }
        return result
    }
}

// Requests are processed sequentially by the pipe loop. Model weights load lazily on demand
// and unused models are automatically evicted on idle or memory pressure.
private final class Runtime {
    private let leases = ModelFolderLeases()
    private let pressure = PressureMonitor()
    private let memoryTuning = MLXMemoryTuning()
    private let translationEngine = TranslationEngine()
    private let draftTranslationEngine = TranslationEngine()
    let options: Options
    var recognizer: ASRModel?
    var translator: ModelContainer?
    var hymtVariant: HYMTAdapter.Variant?
    var isTranslateGemma = false
    var draftTranslator: ModelContainer?
    var draftHymtVariant: HYMTAdapter.Variant?
    var draftIsTranslateGemma = false
    var detector: SileroVAD?
    var fastDetector: FastSileroVADRunner?
    var separator: MossFormer2Separator?
    var separator3: MossFormer2Separator?
    var voiceprinter: (any VoiceprintEncoder)?
    var documentReader: DocumentTextReader?
    let identityResolver = SpeakerIdentityResolver()
    var vadRejected = 0
    let speakers = SpeakerTracker()
    let speech = SpeechTranscription()
    var asrLoads = 0
    var mtLoads = 0
    var draftMTLoads = 0
    var separatorLoads = 0
    var separatorCalls = 0
    var separator3Loads = 0
    var separator3Calls = 0
    var voiceprintLoads = 0
    var voiceprintCalls = 0
    var voiceprintSplits = 0
    var ocrLoads = 0
    var ocrImages = 0
    var nativeSuppressed = 0
    var nativeSkippedMT = 0

    // Per-model activity timestamps (monotonic seconds) for idle eviction.
    private var lastASRUse: UInt64 = 0
    private var lastMTUse: UInt64 = 0
    private var lastDraftMTUse: UInt64 = 0
    private var lastDiarUse: UInt64 = 0
    private var lastVADUse: UInt64 = 0
    private var lastSepUse: UInt64 = 0
    private var lastSep3Use: UInt64 = 0
    private var lastVoiceprintUse: UInt64 = 0
    private var lastOCRUse: UInt64 = 0
    private static let idleEvictNS: UInt64 = 60_000_000_000 // 60s for auxiliary audio/OCR models
    private static let heavyMTIdleEvictNS: UInt64 = 300_000_000_000 // 5m for >2.5 GB primary MT
    private static let lightMTIdleEvictNS: UInt64 = 900_000_000_000 // 15m for <=2.5 GB lightweight/draft MT
    private static let cacheTrimWatermark = 24 * 1024 * 1024 // 24 MiB

    private static func currentFootprintBytes() -> Int {
        #if os(iOS)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Int(info.phys_footprint) : 0
        #else
        var info = rusage_info_v2()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V2, $0)
            }
        }
        return status == 0 ? Int(info.ri_phys_footprint) : 0
        #endif
    }

    func metrics() -> [String: Int] {
        [
            "vadLoads": detector == nil ? 0 : 1,
            "vadRejected": vadRejected,
            "asrLoads": asrLoads,
            "mtLoads": mtLoads,
            "draftMTLoads": draftMTLoads,
            "mtDecodes": translationEngine.decodeCalls,
            "draftMTDecodes": draftTranslationEngine.decodeCalls,
            "mtCacheHits": translationEngine.resultCacheHits,
            "mtPrefixHits": translationEngine.prefixHits,
            "mtPrefixMisses": translationEngine.prefixMisses,
            "mtDraftPrefixReusedTokens": translationEngine.draftPrefixReusedTokens + draftTranslationEngine.draftPrefixReusedTokens,
            "mtDraftSpecVerifiedTokens": translationEngine.draftSpecVerifiedTokens + draftTranslationEngine.draftSpecVerifiedTokens,
            "mtBatchedItems": translationEngine.batchedItems,
            "cohereFastCalls": speech.cohereFastCalls,
            "asrDecodes": speech.decoderCalls,
            "asrCacheHits": speech.cacheHits,
            "asrSpecVerifiedTokens": speech.specVerifiedTokens,
            "separatorLoads": separatorLoads,
            "separatorCalls": separatorCalls,
            "separator3Loads": separator3Loads,
            "separator3Calls": separator3Calls,
            "voiceprintLoads": voiceprintLoads,
            "voiceprintCalls": voiceprintCalls,
            "voiceprintSplits": voiceprintSplits,
            "ocrLoads": ocrLoads,
            "ocrImages": ocrImages,
            "nativeSuppressed": nativeSuppressed,
            "nativeSkippedMT": nativeSkippedMT,
            "mlxActiveBytes": Memory.activeMemory,
            "mlxCacheBytes": Memory.cacheMemory,
            "mlxPeakBytes": Memory.peakMemory,
            "mlxCacheLimitBytes": Memory.cacheLimit,
            "residentBytes": Self.currentFootprintBytes(),
        ]
    }

    init(_ options: Options) { self.options = options }

    #if os(iOS)
    /// Only charge for weights that still need loading. Checking total device
    /// RAM would miss a reduced process limit and double-count warm models.
    func hasLoadHeadroom(for request: Request) -> Bool {
        var incoming: Int64 = 0
        if recognizer == nil, request.isAudio { incoming += memoryTuning.weightsBytes(in: options.asr) }
        if translator == nil, request.text != nil || request.texts != nil {
            incoming += memoryTuning.weightsBytes(in: options.mt)
        }
        let scratch: Int64 = (incoming > 0 ? 384 : 96) * 1024 * 1024
        return Int64(os_proc_available_memory()) >= incoming + scratch
    }
    #endif

    private func activeResidentWeightBytes(for request: Request) -> Int64 {
        var total: Int64 = 0
        if recognizer != nil || request.isAudio {
            total += memoryTuning.weightsBytes(in: options.asr)
        }
        if translator != nil || request.text != nil || request.texts != nil {
            total += memoryTuning.weightsBytes(in: options.mt)
        }
        if draftTranslator != nil {
            total += memoryTuning.weightsBytes(in: options.draftMT)
        }
        if speakers.isLoaded {
            total += memoryTuning.weightsBytes(in: options.diarization)
        }
        if separator != nil {
            total += memoryTuning.weightsBytes(in: options.separator)
        }
        if separator3 != nil {
            total += memoryTuning.weightsBytes(in: options.separator3)
        }
        if voiceprinter != nil {
            total += memoryTuning.weightsBytes(in: options.voiceprint)
        }
        if detector != nil {
            total += memoryTuning.weightsBytes(in: options.vad)
        }
        if documentReader != nil || request.images != nil {
            total += memoryTuning.weightsBytes(in: options.ocr)
        }
        return total
    }

    private func evictMT() {
        guard translator != nil else { return }
        translationEngine.clearAll()
        translator = nil
        hymtVariant = nil
        isTranslateGemma = false
        if let mt = options.mt { leases.release(mt) }
    }

    private func evictDraftMT() {
        guard draftTranslator != nil else { return }
        draftTranslationEngine.clearAll()
        draftTranslator = nil
        draftHymtVariant = nil
        draftIsTranslateGemma = false
        if let draft = options.draftMT { leases.release(draft) }
    }

    /// Checks whether a model folder is lightweight enough (<= 2.5 GB weights) to translate live drafts directly.
    private static func isLightweightMT(_ folder: URL) -> Bool {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]
        ) else { return true }
        let total = items.reduce(Int64(0)) { sum, url in
            guard url.pathExtension == "safetensors" else { return sum }
            let sz = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return sum + Int64(sz)
        }
        return total <= 2_500_000_000
    }

    private func evictDiarizer() {
        guard speakers.isLoaded else { return }
        speakers.evict()
        identityResolver.reset()
        if let dir = options.diarization { leases.release(dir) }
    }

    private func evictVAD() {
        guard detector != nil else { return }
        detector = nil
        fastDetector = nil
        if let vad = options.vad { leases.release(vad) }
    }

    private func evictSeparator() {
        guard separator != nil else { return }
        separator = nil
        if let sep = options.separator { leases.release(sep) }
    }

    private func evictSeparator3() {
        guard separator3 != nil else { return }
        separator3 = nil
        if let sep3 = options.separator3 { leases.release(sep3) }
    }

    private func evictVoiceprinter() {
        guard voiceprinter != nil else { return }
        voiceprinter = nil
        if let vp = options.voiceprint { leases.release(vp) }
    }

    private func evictDocumentReader() {
        guard documentReader != nil else { return }
        documentReader = nil
        if let ocr = options.ocr { leases.release(ocr) }
    }

    private func handleMemoryMaintenance(
        now: UInt64,
        activeAudio: Bool,
        activeMT: Bool,
        activeDraftMT: Bool,
        activeDiar: Bool,
        activeSep: Bool,
        activeSep3: Bool,
        activeVP: Bool,
        activeOCR: Bool
    ) {
        let events = pressure.takePending()
        let mtIsLight = options.mt.map(Self.isLightweightMT) ?? true
        if events.contains(.critical) {
            speech.clearTransientCaches()
            translationEngine.clearCachesForPressure()
            draftTranslationEngine.clearCachesForPressure()
            Task { await CachingTokenizerLoader.shared.clear() }
            if !activeDraftMT { evictDraftMT() }
            if !activeMT { evictMT() }
            if !activeDiar { evictDiarizer() }
            if !activeSep { evictSeparator() }
            if !activeSep3 { evictSeparator3() }
            if !activeVP { evictVoiceprinter() }
            if !activeOCR { evictDocumentReader() }
            if !activeAudio { evictVAD() }
            memoryTuning.applyIdleLimits()
            Memory.clearCache()
            return
        }
        if events.contains(.warning) {
            speech.clearTransientCaches()
            translationEngine.shrinkForPressure()
            draftTranslationEngine.shrinkForPressure()
            let mtWarnBudget: UInt64 = mtIsLight ? 60_000_000_000 : 15_000_000_000
            if !activeDraftMT && lastDraftMTUse > 0 && now &- lastDraftMTUse > 60_000_000_000 { evictDraftMT() }
            if !activeMT && lastMTUse > 0 && now &- lastMTUse > mtWarnBudget { evictMT() }
            if !activeDiar && lastDiarUse > 0 && now &- lastDiarUse > 15_000_000_000 { evictDiarizer() }
            if !activeSep && lastSepUse > 0 && now &- lastSepUse > 15_000_000_000 { evictSeparator() }
            if !activeSep3 && lastSep3Use > 0 && now &- lastSep3Use > 15_000_000_000 { evictSeparator3() }
            if !activeVP && lastVoiceprintUse > 0 && now &- lastVoiceprintUse > 15_000_000_000 { evictVoiceprinter() }
            if !activeOCR && lastOCRUse > 0 && now &- lastOCRUse > 15_000_000_000 { evictDocumentReader() }
            memoryTuning.applyIdleLimits()
            Memory.clearCache()
            return
        }
        // Evict long-idle auxiliary models when the worker stays alive for another stage
        // (e.g. ASR running in native-only mode after an earlier translation or diarization).
        let mtIdleBudget = mtIsLight ? Self.lightMTIdleEvictNS : Self.heavyMTIdleEvictNS
        var evicted = false
        if !activeDraftMT && draftTranslator != nil && lastDraftMTUse > 0 && now &- lastDraftMTUse > Self.lightMTIdleEvictNS {
            evictDraftMT(); evicted = true
        }
        if !activeMT && translator != nil && lastMTUse > 0 && now &- lastMTUse > mtIdleBudget {
            evictMT(); evicted = true
        }
        if !activeDiar && speakers.isLoaded && lastDiarUse > 0 && now &- lastDiarUse > Self.idleEvictNS {
            evictDiarizer(); evicted = true
        }
        if !activeSep && separator != nil && lastSepUse > 0 && now &- lastSepUse > Self.idleEvictNS {
            evictSeparator(); evicted = true
        }
        if !activeSep3 && separator3 != nil && lastSep3Use > 0 && now &- lastSep3Use > Self.idleEvictNS {
            evictSeparator3(); evicted = true
        }
        if !activeVP && voiceprinter != nil && lastVoiceprintUse > 0 && now &- lastVoiceprintUse > Self.idleEvictNS {
            evictVoiceprinter(); evicted = true
        }
        if !activeOCR && documentReader != nil && lastOCRUse > 0 && now &- lastOCRUse > Self.idleEvictNS {
            evictDocumentReader(); evicted = true
        }
        if !activeAudio && detector != nil && lastVADUse > 0 && now &- lastVADUse > Self.idleEvictNS {
            evictVAD(); evicted = true
        }
        if evicted {
            memoryTuning.applyIdleLimits()
            Memory.clearCache()
        } else if Memory.cacheMemory > max(Self.cacheTrimWatermark, Memory.cacheLimit) {
            Memory.clearCache()
        }
    }

    private func ensureSeparator2(now: UInt64) throws -> MossFormer2Separator? {
        guard let dir = options.separator else { return nil }
        if separator == nil {
            try leases.hold(dir)
            do {
                separator = try MossFormer2Separator(directory: dir)
                separatorLoads += 1
            } catch {
                leases.release(dir)
                throw error
            }
        }
        lastSepUse = now
        return separator
    }

    private func ensureSeparator3(now: UInt64) throws -> MossFormer2Separator? {
        guard let dir = options.separator3 else { return nil }
        if separator3 == nil {
            try leases.hold(dir)
            do {
                separator3 = try MossFormer2Separator(directory: dir)
                separator3Loads += 1
            } catch {
                leases.release(dir)
                throw error
            }
        }
        lastSep3Use = now
        return separator3
    }

    private func ensureVoiceprinter(now: UInt64) throws -> (any VoiceprintEncoder)? {
        guard let dir = options.voiceprint else { return nil }
        if voiceprinter == nil {
            try leases.hold(dir)
            do {
                let loaded = try VoiceprintFactory.load(from: dir)
                identityResolver.configure(for: loaded)
                voiceprinter = loaded
                voiceprintLoads += 1
            } catch {
                leases.release(dir)
                throw error
            }
        }
        lastVoiceprintUse = now
        return voiceprinter
    }

    private static func rmsEnergy(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSq: Float = 0
        vDSP_svesq(samples, 1, &sumSq, vDSP_Length(samples.count))
        return sqrt(sumSq / Float(samples.count))
    }

    func process(_ request: Request, emit: @escaping @Sendable (Response) throws -> Void) async throws -> Response {
        guard !request.id.isEmpty else { throw WorkerError.invalid("Missing request id.") }
        if let control = request.control {
            if control == "reclaim" {
                speech.clearTransientCaches()
                translationEngine.reclaimIdleBuffers()
                draftTranslationEngine.reclaimIdleBuffers()
                memoryTuning.applyIdleLimits()
                Memory.clearCache()
                return Response(id: request.id, stage: "reclaimed")
            }
            if control == "prewarm" {
                return try await prewarmTranslation(request)
            }
            throw WorkerError.invalid("Unsupported control command.")
        }
        return try await memoryTuning.withActiveInference(activeWeightBytes: activeResidentWeightBytes(for: request)) {
            try await self.processActive(request, emit: emit)
        }
    }

    private func prewarmTranslation(_ request: Request) async throws -> Response {
        guard let mt = options.mt else {
            return Response(id: request.id, stage: "prewarmed")
        }
        let rawTarget = request.targetLanguage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let destination = TranslationTarget((rawTarget?.isEmpty == false) ? rawTarget! : "Chinese")
        let weightBytes = memoryTuning.weightsBytes(in: mt)
        return try await memoryTuning.withActiveInference(activeWeightBytes: weightBytes) {
            let newlyLeased = translator == nil
            if newlyLeased {
                try leases.hold(mt)
                hymtVariant = HYMTAdapter.variant(in: mt)
                isTranslateGemma = hymtVariant == nil && TranslateGemmaAdapter.isTranslateGemma(in: mt)
            }
            if translator == nil {
                do {
                    translator = try await LLMModelFactory.shared.loadContainer(
                        from: mt, using: CachingTokenizerLoader.shared)
                } catch {
                    if newlyLeased { leases.release(mt) }
                    throw error
                }
                mtLoads += 1
                Memory.clearCache()
            }
            lastMTUse = DispatchTime.now().uptimeNanoseconds
            if let loaded = translator {
                let targetSupported: Bool
                if let variant = hymtVariant {
                    targetSupported = HYMTAdapter.language(destination.modelLanguage, variant: variant) != nil
                } else if isTranslateGemma {
                    targetSupported = TranslateGemmaAdapter.languageCode(for: destination.modelLanguage, script: destination.script) != nil
                } else {
                    targetSupported = true
                }
                if targetSupported {
                    try? await translationEngine.prewarm(
                        target: destination.modelLanguage,
                        targetScript: destination.script,
                        model: loaded,
                        modelKey: mt.path,
                        hymtVariant: hymtVariant
                    )
                }
            }
            return Response(id: request.id, stage: "prewarmed")
        }
    }

    private func processActive(_ request: Request, emit: @escaping @Sendable (Response) throws -> Void) async throws -> Response {
        let now = DispatchTime.now().uptimeNanoseconds
        let isAudioRequest = request.isAudio
        var usedMT = false
        var usedDraftMT = false
        var usedDiar = false
        var usedSep = false
        var usedSep3 = false
        var usedVP = false
        var usedOCR = false
        defer {
            handleMemoryMaintenance(now: DispatchTime.now().uptimeNanoseconds,
                                    activeAudio: isAudioRequest, activeMT: usedMT, activeDraftMT: usedDraftMT,
                                    activeDiar: usedDiar, activeSep: usedSep, activeSep3: usedSep3, activeVP: usedVP, activeOCR: usedOCR)
        }

        if let images = request.images {
            guard request.text == nil, request.texts == nil, request.audioPath == nil, request.pcm16Base64 == nil,
                  (1...DocumentTextReader.maxImages).contains(images.count) else {
                throw WorkerError.invalid("Provide 1-\(DocumentTextReader.maxImages) images and nothing else to read.")
            }
            guard let ocr = options.ocr else { throw WorkerError.invalid("OCR model is unavailable.") }
            if documentReader == nil {
                try leases.hold(ocr)
                do { documentReader = try await DocumentTextReader(directory: ocr) }
                catch { leases.release(ocr); throw error }
                ocrLoads += 1
                Memory.clearCache()
            }
            usedOCR = true
            guard let documentReader else { throw WorkerError.invalid("Unable to load the OCR model.") }
            var response = Response(id: request.id)
            response.texts = try documentReader.read(images)
            ocrImages += images.count
            lastOCRUse = DispatchTime.now().uptimeNanoseconds
            return response
        }

        if let batchInputs = request.texts {
            guard request.text == nil, request.audioPath == nil, request.pcm16Base64 == nil,
                  let requested = request.targetLanguage?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !requested.isEmpty, requested.count <= 64, !requested.contains(where: { $0.isNewline }),
                  !batchInputs.isEmpty, batchInputs.count <= 64,
                  batchInputs.reduce(0, { $0 + $1.utf8.count }) <= 65_536 else {
                throw WorkerError.invalid("Batch text translation requires a target language and 1-64 strings up to 64 KiB total.")
            }
            let destination = TranslationTarget(requested)
            let target = destination.modelLanguage
            var understood = (request.skipLanguages ?? []).prefix(32).map { TranslationTarget($0).modelLanguage } + [target]
            if let nativeSetting = request.nativeLanguage?.trimmingCharacters(in: .whitespacesAndNewlines), !nativeSetting.isEmpty {
                understood.append(TranslationTarget(nativeSetting).modelLanguage)
            }
            let required = request.requiresTranslation == true
            var outputs = [String](repeating: "", count: batchInputs.count)
            var pendingIndices = [Int]()
            var pendingItems = [(text: String, source: String?)]()

            for (index, raw) in batchInputs.enumerated() {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let source = request.sourceLanguage ?? LanguageDetection.dominantName(trimmed)
                let observed = LanguageDetection.names(in: trimmed, reported: source)
                if !required && (destination.chineseOriginal(trimmed, language: source, observed: observed) != nil
                    || LanguageDetection.canSkip(understood: understood, detected: source, text: trimmed, names: observed)) {
                    outputs[index] = destination.displayUnderstood(trimmed, language: source, observed: observed)
                } else {
                    pendingIndices.append(index)
                    pendingItems.append((text: trimmed, source: source))
                }
            }

            var batchResponse = Response(id: request.id)
            if pendingItems.isEmpty {
                batchResponse.translations = outputs
                return batchResponse
            }
            guard let mt = options.mt else {
                batchResponse.translationError = "Translation model is unavailable."
                return batchResponse
            }
            do {
                let newlyLeased = translator == nil
                if newlyLeased {
                    try leases.hold(mt)
                    hymtVariant = HYMTAdapter.variant(in: mt)
                    isTranslateGemma = hymtVariant == nil && TranslateGemmaAdapter.isTranslateGemma(in: mt)
                }
                if let variant = hymtVariant, HYMTAdapter.language(target, variant: variant) == nil {
                    if newlyLeased { leases.release(mt) }
                    throw HYMTAdapter.AdapterError.unsupportedLanguage(target, variant)
                }
                if isTranslateGemma, TranslateGemmaAdapter.languageCode(for: target, script: destination.script) == nil {
                    if newlyLeased { leases.release(mt) }
                    throw TranslateGemmaAdapter.AdapterError.unsupportedLanguage(target)
                }
                if translator == nil {
                    do {
                        translator = try await LLMModelFactory.shared.loadContainer(
                            from: mt, using: CachingTokenizerLoader.shared)
                    } catch {
                        if newlyLeased { leases.release(mt) }
                        throw error
                    }
                    mtLoads += 1
                    Memory.clearCache()
                }
                usedMT = true
                lastMTUse = DispatchTime.now().uptimeNanoseconds
                guard let loaded = translator else { throw WorkerError.invalid("Unable to load translation model.") }
                let translated = try await translateBatchItems(
                    pendingItems,
                    target: target,
                    targetScript: destination.script,
                    using: loaded,
                    engine: translationEngine,
                    hymtVariant: hymtVariant,
                    modelKey: mt.path,
                    written: true
                )
                for (slot, result) in zip(pendingIndices, translated) {
                    outputs[slot] = destination.display(result)
                }
                batchResponse.translations = outputs
            } catch {
                batchResponse.translationError = error.localizedDescription
            }
            return batchResponse
        }

        let nativeSetting = request.nativeLanguage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let native = (nativeSetting?.isEmpty == false) ? nativeSetting : nil
        let allowNativeCaptions = request.allowNativeCaptions ?? true

        let requestedRaw = request.targetLanguage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let alternateRaw = request.alternateTargetLanguage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validPrimaryDestination: TranslationTarget? = {
            guard let requestedRaw, !requestedRaw.isEmpty, requestedRaw.count <= 64,
                  !requestedRaw.contains(where: { $0.isNewline }) else { return nil }
            return TranslationTarget(requestedRaw)
        }()
        let altDestination: TranslationTarget? = {
            guard let primary = validPrimaryDestination, let alternateRaw, !alternateRaw.isEmpty,
                  alternateRaw.count <= 64, !alternateRaw.contains(where: { $0.isNewline }) else { return nil }
            let candidate = TranslationTarget(alternateRaw)
            guard LanguageDetection.languageName(candidate.modelLanguage) != LanguageDetection.languageName(primary.modelLanguage) else {
                return nil
            }
            return candidate
        }()
        let bidirectionalLanguages: Set<String> = {
            guard let primary = validPrimaryDestination, let alt = altDestination else { return [] }
            return [LanguageDetection.languageName(primary.modelLanguage), LanguageDetection.languageName(alt.modelLanguage)]
        }()
        let nativeCoveredByBidirectional = native.map { bidirectionalLanguages.contains(LanguageDetection.languageName($0)) } ?? false

        let scope = request.cacheScope.flatMap { !$0.isEmpty && $0.utf8.count <= 256 ? $0 : nil }
        defer { if request.isDraft != true { speech.finish(scope) } }
        let text: String
        let language: String?
        var turns: [SpeakerTurn]?
        var asrLanguages = Set<String>()
        var timedWords: [TimedWord]?
        if let input = request.text {
            guard request.audioPath == nil, request.pcm16Base64 == nil,
                  request.targetLanguage?.isEmpty == false, input.utf8.count <= 65_536 else {
                throw WorkerError.invalid("Text translation requires a target language and up to 64 KiB of text.")
            }
            text = input.trimmingCharacters(in: .whitespacesAndNewlines)
            language = request.sourceLanguage ?? LanguageDetection.dominantName(text)
        } else {
            let loaded = try autoreleasepool { try request.loadAudio() }
            let audio = loaded.array
            let samples = loaded.samples
            var vadSpans: [(start: Int, end: Int)]? = nil
            if let path = options.vad {
                if detector == nil {
                    try leases.hold(path)
                    do {
                        let loadedVAD = try SileroVAD.fromModelDirectory(path)
                        detector = loadedVAD
                        fastDetector = FastSileroVADRunner(wrapping: loadedVAD)
                    } catch {
                        leases.release(path)
                        throw error
                    }
                }
                lastVADUse = now
                if let detector {
                    let timestamps: [SileroVADTimestamp]
                    if let fastDetector {
                        timestamps = try fastDetector.getSpeechTimestamps(
                            audio, samples: samples, threshold: 0.45, minSpeechDurationMs: 80
                        )
                    } else {
                        timestamps = try detector.getSpeechTimestamps(audio, threshold: 0.45, minSpeechDurationMs: 80)
                    }
                    if timestamps.isEmpty {
                        vadRejected += 1
                        return Response(id: request.id, text: "")
                    }
                    vadSpans = timestamps.map { (start: $0.start, end: $0.end) }
                }
            }
            let allowShortPauseSplit = scope != nil
            func sliceVAD(_ begin: Int, _ end: Int) -> [(start: Int, end: Int)]? {
                guard let vadSpans, !vadSpans.isEmpty else { return nil }
                let clipped: [(start: Int, end: Int)] = vadSpans.compactMap { span in
                    let s = max(begin, span.start) - begin
                    let e = min(end, span.end) - begin
                    return e > s ? (start: s, end: e) : nil
                }
                return clipped.isEmpty ? nil : clipped
            }
            guard let asr = options.asr else { throw WorkerError.invalid("Transcription model is unavailable.") }
            if recognizer == nil {
                try leases.hold(asr)
                do {
                    recognizer = try await ASRModel.load(from: asr)
                } catch {
                    leases.release(asr)
                    throw error
                }
                speech.resetModelState()
                asrLoads += 1
                Memory.clearCache()
            }
            lastASRUse = now
            guard let recognizer else { throw WorkerError.invalid("Unable to load ASR model.") }
            if let directory = options.diarization, let source = request.sourceID, !source.isEmpty {
                let newlyLeasedDiar = !speakers.isLoaded
                if newlyLeasedDiar { try leases.hold(directory) }
                usedDiar = true
                lastDiarUse = now
                // Speaker turns already have independent sub-segment offsets.
                let speakerOptions = request.cohere.map { CohereTranscription(language: $0.language, clean: $0.clean) }
                let spans: [SpeakerTracker.Region]
                do {
                    spans = try await speakers.regions(audio: audio, source: source, directory: directory)
                } catch {
                    if newlyLeasedDiar && !speakers.isLoaded {
                        usedDiar = false
                        leases.release(directory)
                    }
                    throw error
                }
                let overlapSeconds = spans.reduce(0.0) { $0 + ($1.speakers.count > 1 ? max(0, $1.end - $1.start) : 0) }
                let hasAnySeparator = options.separator != nil || options.separator3 != nil
                var recognized = [SpeakerTurn]()

                let embedHelper: (([Float]) -> [Float]?)? = {
                    guard options.voiceprint != nil else { return nil }
                    return { [self] clip in
                        guard let vp = try? self.ensureVoiceprinter(now: now) else { return nil }
                        usedVP = true
                        self.voiceprintCalls += 1
                        return vp.embed(clip)
                    }
                }()
                let embedBatchHelper: (([[Float]]) -> [[Float]?])? = {
                    guard options.voiceprint != nil else { return nil }
                    return { [self] clips in
                        guard !clips.isEmpty, let vp = try? self.ensureVoiceprinter(now: now) else {
                            return Array(repeating: nil, count: clips.count)
                        }
                        usedVP = true
                        self.voiceprintCalls += clips.count
                        return vp.embedBatch(clips)
                    }
                }()

                if overlapSeconds >= 0.32, hasAnySeparator {
                    let monoSamples = samples ?? audio.asType(.float32).asArray(Float.self)
                    let separateWindow: ([Float], Int) throws -> [[Float]] = { [self] windowSamples, speakerCount in
                        let windowArray = MLXArray(windowSamples)
                        if speakerCount <= 2 {
                            if let sep2 = try self.ensureSeparator2(now: now) {
                                usedSep = true
                                self.separatorCalls += 1
                                return try sep2.separateAll(windowArray, samples: windowSamples)
                            }
                            if let sep3 = try self.ensureSeparator3(now: now) {
                                usedSep3 = true
                                self.separator3Calls += 1
                                return try sep3.separateAll(windowArray, samples: windowSamples)
                            }
                            return []
                        } else if speakerCount == 3 {
                            if let sep3 = try self.ensureSeparator3(now: now) {
                                usedSep3 = true
                                self.separator3Calls += 1
                                return try sep3.separateAll(windowArray, samples: windowSamples)
                            }
                            // Graceful recursive 2-speaker fallback when 3-speaker weights are not installed.
                            if let sep2 = try self.ensureSeparator2(now: now) {
                                usedSep = true
                                self.separatorCalls += 1
                                let first = try sep2.separateAll(windowArray, samples: windowSamples)
                                guard first.count == 2 else { return first }
                                let splitIdx = Self.rmsEnergy(first[0]) >= Self.rmsEnergy(first[1]) ? 0 : 1
                                self.separatorCalls += 1
                                let second = try sep2.separateAll(MLXArray(first[splitIdx]), samples: first[splitIdx])
                                return [first[1 - splitIdx]] + second
                            }
                            return []
                        } else {
                            // 4+ simultaneous speakers: prefer 3spk-8k + 2spk-16k cascade on the highest-energy residual stem.
                            if let sep3 = try self.ensureSeparator3(now: now) {
                                usedSep3 = true
                                self.separator3Calls += 1
                                let stems3 = try sep3.separateAll(windowArray, samples: windowSamples)
                                if let sep2 = try self.ensureSeparator2(now: now), stems3.count == 3 {
                                    usedSep = true
                                    let resIdx = (0..<3).max(by: { Self.rmsEnergy(stems3[$0]) < Self.rmsEnergy(stems3[$1]) }) ?? 0
                                    self.separatorCalls += 1
                                    let sub2 = try sep2.separateAll(MLXArray(stems3[resIdx]), samples: stems3[resIdx])
                                    return (0..<3).filter { $0 != resIdx }.map { stems3[$0] } + sub2
                                }
                                return stems3
                            }
                            if let sep2 = try self.ensureSeparator2(now: now) {
                                usedSep = true
                                self.separatorCalls += 1
                                let first = try sep2.separateAll(windowArray, samples: windowSamples)
                                guard first.count == 2 else { return first }
                                self.separatorCalls += 2
                                let left = try sep2.separateAll(MLXArray(first[0]), samples: first[0])
                                let right = try sep2.separateAll(MLXArray(first[1]), samples: first[1])
                                return left + right
                            }
                            return []
                        }
                    }

                    let alignByVoiceprint: (([[Float]], [Int]) -> [Int]?)? = embedHelper.map { embed in
                        { [self] stems, candidates in
                            self.identityResolver.alignStems(
                                source: source,
                                stems: stems,
                                candidateSpeakers: candidates,
                                embed: embed,
                                embedBatch: embedBatchHelper
                            )
                        }
                    }

                    let rawTracks = try MossFormer2Separator.reconstructMultiSpeakerTracks(
                        mono: monoSamples,
                        regions: spans,
                        separateWindow: separateWindow,
                        voiceprintAlign: alignByVoiceprint
                    )

                    let soloDur = spans.reduce(0.0) { $0 + ($1.speakers.count == 1 ? max(0, $1.end - $1.start) : 0) }
                    let isHeavyOverlap = soloDur < 0.35

                    var refinedTracks = [MossFormer2Separator.SeparatedTrack]()
                    for track in rawTracks {
                        if let embed = embedHelper {
                            let split = identityResolver.splitCollapsedTrack(track, embed: embed, embedBatch: embedBatchHelper)
                            if split.count > 1 { voiceprintSplits += split.count - 1 }
                            let subEmbeddings: [[Float]?]
                            if split.count >= 2, let batchFn = embedBatchHelper {
                                subEmbeddings = batchFn(split.map(\.samples))
                            } else {
                                subEmbeddings = split.map { embed($0.samples) }
                            }
                            var prevSplitSpeaker: Int?
                            for (subIndex, sub) in split.enumerated() {
                                // Two tracks overlapping simultaneously in time cannot be the same speaker,
                                // nor can consecutive sub-tracks just separated by a voiceprint change.
                                var excluded = Set<Int>()
                                for existing in refinedTracks {
                                    let ov = min(existing.end, sub.end) - max(existing.start, sub.start)
                                    if ov >= 0.25 { excluded.insert(existing.speaker) }
                                }
                                if let prev = prevSplitSpeaker { excluded.insert(prev) }

                                let resolvedSpeaker: Int
                                if let emb = subEmbeddings[subIndex] {
                                    resolvedSpeaker = identityResolver.resolveSpeaker(
                                        source: source,
                                        embedding: emb,
                                        hintSpeaker: sub.speaker > 0 ? sub.speaker : nil,
                                        updateCentroid: !isHeavyOverlap,
                                        excluding: excluded
                                    )
                                } else {
                                    resolvedSpeaker = sub.speaker > 0 ? sub.speaker : track.speaker
                                }
                                prevSplitSpeaker = resolvedSpeaker
                                refinedTracks.append(MossFormer2Separator.SeparatedTrack(
                                    speaker: resolvedSpeaker, start: sub.start, end: sub.end,
                                    audio: sub.audio, samples: sub.samples
                                ))
                            }
                        } else {
                            refinedTracks.append(track)
                        }
                    }
                    refinedTracks.sort { ($0.start, $0.speaker) < ($1.start, $1.speaker) }

                    for track in refinedTracks {
                        let result = try speech.run(
                            recognizer,
                            audio: track.audio,
                            samples: track.samples,
                            scope: nil,
                            allowShortPauseSplit: allowShortPauseSplit,
                            isDraft: request.isDraft == true,
                            cohere: speakerOptions
                        )
                        let words = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !words.isEmpty {
                            recognized.append(SpeakerTurn(start: track.start, end: track.end, speakers: [track.speaker],
                                                          text: words, language: result.language, languages: result.languages.sorted()))
                        }
                    }
                } else {
                    let monoSamples = embedHelper != nil ? (samples ?? audio.asType(.float32).asArray(Float.self)) : nil
                    for span in spans {
                        let begin = max(0, Int(span.start * 16_000))
                        let end = min(audio.dim(0), Int(span.end * 16_000))
                        guard end > begin else { continue }
                        if let embed = embedHelper, let mono = monoSamples, span.speakers.count == 1 {
                            let segSamples = Array(mono[begin..<end])
                            let segAudio = (begin == 0 && end == audio.dim(0)) ? audio : audio[begin..<end]
                            let baseTrack = MossFormer2Separator.SeparatedTrack(
                                speaker: span.speakers[0], start: span.start, end: span.end,
                                audio: segAudio, samples: segSamples
                            )
                            let split = identityResolver.splitCollapsedTrack(baseTrack, embed: embed, embedBatch: embedBatchHelper)
                            if split.count > 1 { voiceprintSplits += split.count - 1 }
                            let subEmbeddings: [[Float]?]
                            if split.count >= 2, let batchFn = embedBatchHelper {
                                subEmbeddings = batchFn(split.map(\.samples))
                            } else {
                                subEmbeddings = split.map { embed($0.samples) }
                            }
                            var prevSplitSpeaker: Int?
                            for (subIndex, sub) in split.enumerated() {
                                let resolvedSpeaker: Int
                                if let emb = subEmbeddings[subIndex] {
                                    resolvedSpeaker = identityResolver.resolveSpeaker(
                                        source: source,
                                        embedding: emb,
                                        hintSpeaker: sub.speaker > 0 ? sub.speaker : nil,
                                        updateCentroid: true,
                                        excluding: prevSplitSpeaker.map { [$0] } ?? []
                                    )
                                } else {
                                    resolvedSpeaker = sub.speaker > 0 ? sub.speaker : span.speakers[0]
                                }
                                prevSplitSpeaker = resolvedSpeaker
                                let subScope = (spans.count == 1 && split.count == 1) ? scope : nil
                                let subBegin = max(0, Int(sub.start * 16_000))
                                let subEnd = min(audio.dim(0), Int(sub.end * 16_000))
                                let subVAD = (spans.count == 1 && split.count == 1) ? vadSpans : sliceVAD(subBegin, subEnd)
                                let result = try speech.run(
                                    recognizer,
                                    audio: sub.audio,
                                    samples: sub.samples,
                                    scope: subScope,
                                    vadSpans: subVAD,
                                    allowShortPauseSplit: allowShortPauseSplit,
                                    isDraft: request.isDraft == true,
                                    cohere: speakerOptions
                                )
                                let words = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !words.isEmpty {
                                    recognized.append(SpeakerTurn(start: sub.start, end: sub.end, speakers: [resolvedSpeaker],
                                                                  text: words, language: result.language, languages: result.languages.sorted()))
                                }
                            }
                            continue
                        }
                        // A single speaker attribution covers the full segment, including quiet onsets.
                        let slice = spans.count == 1 ? audio : audio[begin..<end]
                        let sliceSamples = spans.count == 1 ? samples : samples.map { Array($0[begin..<end]) }
                        let sliceVADSpans = spans.count == 1 ? vadSpans : sliceVAD(begin, end)
                        let result = try speech.run(
                            recognizer,
                            audio: slice,
                            samples: sliceSamples,
                            scope: spans.count == 1 ? scope : nil,
                            vadSpans: sliceVADSpans,
                            allowShortPauseSplit: allowShortPauseSplit,
                            isDraft: request.isDraft == true,
                            cohere: speakerOptions
                        )
                        let words = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !words.isEmpty {
                            recognized.append(SpeakerTurn(start: span.start, end: span.end, speakers: span.speakers,
                                                          text: words, language: result.language, languages: result.languages.sorted()))
                        }
                    }
                }
                if !recognized.isEmpty { turns = recognized }
            }
            if let turns {
                text = turns.map(\.text).joined(separator: "\n")
                asrLanguages = Set(turns.flatMap { $0.languages ?? [] })
                language = turns.allSatisfy { $0.language != nil } && asrLanguages.count == 1 ? asrLanguages.first : nil
            } else {
                let reqID = request.id
                // Unlabelled tokens may belong to a language the user has hidden.
                // Wait for the draft's language decision before publishing any of them.
                let streamASR = request.emitOriginal == true
                    && request.streamPartials != false
                    && (allowNativeCaptions || native == nil || nativeCoveredByBidirectional)
                let asrPartialHandler: ((String) -> Void)? = streamASR ? { partial in
                    try? emit(Response(id: reqID, stage: "asr_partial", text: partial))
                } : nil
                let result = try speech.run(
                    recognizer,
                    audio: audio,
                    samples: samples,
                    scope: scope,
                    vadSpans: vadSpans,
                    allowShortPauseSplit: allowShortPauseSplit,
                    isDraft: request.isDraft == true,
                    onPartialText: asrPartialHandler,
                    cohere: request.cohere
                )
                text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                language = result.language
                timedWords = result.words
                asrLanguages = result.languages
            }
        }

        // Apply native-language policy before emitting captions or loading MT (unless bidirectional mode explicitly translates native speech).
        if isAudioRequest, let native, !nativeCoveredByBidirectional, !text.isEmpty {
            if var activeTurns = turns, !activeTurns.isEmpty {
                if !allowNativeCaptions {
                    activeTurns.removeAll { turn in
                        let names = Set(turn.languages ?? []).union(LanguageDetection.names(in: turn.text, reported: turn.language)).sorted()
                        return LanguageDetection.isPurelyLanguage(native, detected: turn.language, text: turn.text, names: names)
                    }
                    if activeTurns.isEmpty {
                        nativeSuppressed += 1
                        return Response(id: request.id, text: "")
                    }
                    turns = activeTurns
                }
            } else {
                let observed = asrLanguages.union(LanguageDetection.names(in: text, reported: language)).sorted()
                if LanguageDetection.isPurelyLanguage(native, detected: language, text: text, names: observed) {
                    if !allowNativeCaptions {
                        nativeSuppressed += 1
                        return Response(id: request.id, text: "")
                    }
                    // User allows native-language captions: emit original subtitles and skip translation completely.
                    if request.targetLanguage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                        nativeSkippedMT += 1
                    }
                    var response = Response(id: request.id, text: text, language: language, speakerTurns: turns,
                                            languages: observed.isEmpty ? nil : observed, words: timedWords)
                    let displayTarget = TranslationTarget(request.targetLanguage?.isEmpty == false ? request.targetLanguage! : native)
                    if displayTarget.script != nil {
                        response.displayUnderstood(in: displayTarget)
                    } else {
                        response.displayUnderstood(in: TranslationTarget(native))
                    }
                    return response
                }
            }
        }

        let finalText = turns.map { $0.map(\.text).joined(separator: "\n") } ?? text
        let finalASRLanguages = turns.map { Set($0.flatMap { $0.languages ?? [] }) } ?? asrLanguages
        let finalLanguage: String? = turns.map { $0.allSatisfy { $0.language != nil } && finalASRLanguages.count == 1 ? finalASRLanguages.first : nil } ?? language
        let detected = finalASRLanguages.union(LanguageDetection.names(in: finalText, reported: finalLanguage)).sorted()
        var response = Response(id: request.id, text: finalText, language: finalLanguage, speakerTurns: turns,
                                languages: detected.isEmpty ? nil : detected, words: timedWords)
        guard let requested = requestedRaw,
              !requested.isEmpty, !finalText.isEmpty else { return response }
        guard let destination = validPrimaryDestination else {
            response.translationError = "Invalid target language."
            return response
        }
        let target = destination.modelLanguage
        var understood = (request.skipLanguages ?? []).prefix(32).map { TranslationTarget($0).modelLanguage }
        if altDestination == nil {
            understood.append(target)
        }
        if let native { understood.append(TranslationTarget(native).modelLanguage) }
        if !bidirectionalLanguages.isEmpty {
            understood.removeAll { bidirectionalLanguages.contains(LanguageDetection.languageName($0)) }
        }
        let required = request.text != nil && request.requiresTranslation == true
        let nativeMatch = (!nativeCoveredByBidirectional)
            && (native.map { LanguageDetection.isPurelyLanguage($0, detected: finalLanguage, text: finalText, names: detected) } ?? false)
        if !required {
            if altDestination == nil {
                if nativeMatch
                    || destination.chineseOriginal(finalText, language: finalLanguage, observed: detected) != nil
                    || LanguageDetection.canSkip(understood: understood, detected: finalLanguage, text: finalText, names: detected) {
                    if nativeMatch { nativeSkippedMT += 1 }
                    response.displayUnderstood(in: destination)
                    return response
                }
            } else if nativeMatch
                || (!understood.isEmpty && LanguageDetection.canSkip(understood: understood, detected: finalLanguage, text: finalText, names: detected)) {
                if nativeMatch { nativeSkippedMT += 1 }
                response.displayUnderstood(in: destination)
                return response
            }
        }
        // A mixed segment may be understood (or switch translation direction) sentence by sentence
        // even when the full utterance has no confident dominant language. Check before loading MT.
        func part(_ value: String, language: String?, names: [String]) -> TranslationPart {
            if let alt = altDestination {
                if LanguageDetection.isPurelyLanguage(target, detected: language, text: value, names: names)
                    || destination.chineseOriginal(value, language: language, observed: names) != nil {
                    return TranslationPart(text: value, language: language, understoodText: nil, destination: alt)
                }
                let isNativePart = (!nativeCoveredByBidirectional)
                    && (native.map { LanguageDetection.isPurelyLanguage($0, detected: language, text: value, names: names) } ?? false)
                if isNativePart
                    || (!understood.isEmpty && LanguageDetection.canSkip(understood: understood, detected: language, text: value, names: names)) {
                    let display = destination.displayUnderstood(value, language: language, observed: names)
                    return TranslationPart(text: value, language: language, understoodText: display, destination: destination)
                }
                return TranslationPart(text: value, language: language, understoodText: nil, destination: destination)
            }
            let isNativePart = native.map { LanguageDetection.isPurelyLanguage($0, detected: language, text: value, names: names) } ?? false
            let understoodText: String?
            if isNativePart
                || destination.chineseOriginal(value, language: language, observed: names) != nil
                || LanguageDetection.canSkip(understood: understood, detected: language, text: value, names: names) {
                understoodText = destination.displayUnderstood(value, language: language, observed: names)
            } else {
                understoodText = nil
            }
            return TranslationPart(text: value, language: language, understoodText: understoodText, destination: destination)
        }
        let parts: [TranslationPart]
        if required {
            // A separate ASR stage heard a language the user does not understand.
            // The target-looking transcript alone cannot invalidate that evidence.
            parts = [TranslationPart(text: finalText, language: finalLanguage, understoodText: nil, destination: destination)]
        } else if let turns {
            parts = turns.map { turn in
                let names = Set(turn.languages ?? []).union(LanguageDetection.names(in: turn.text, reported: turn.language))
                return part(turn.text, language: turn.language, names: names.sorted())
            }
        } else if detected.count > 1 {
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = finalText
            let knownASRLangs = Set(finalASRLanguages.map(LanguageDetection.languageName))
            var located = Set<String>()
            let sentences = tokenizer.tokens(for: finalText.startIndex..<finalText.endIndex).map { range in
                let line = String(finalText[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                var source = LanguageDetection.dominantName(line)
                if source == nil, let softer = LanguageDetection.dominantName(line, threshold: 0.70),
                   knownASRLangs.contains(LanguageDetection.languageName(softer)) {
                    source = softer
                }
                if source == nil,
                   knownASRLangs.contains("chinese"),
                   TranslationTarget("zh-Hans").chineseOriginal(line, language: "Chinese") != nil {
                    source = "Chinese"
                }
                let names = LanguageDetection.names(in: line, reported: source)
                let sentence = part(line, language: source, names: names)
                if sentence.understoodText == nil { located.formUnion(names) }
                return sentence
            }
            parts = LanguageDetection.needsWholeTranslation(audioLanguages: finalASRLanguages, understood: understood, located: located)
                ? [TranslationPart(text: finalText, language: finalLanguage, understoodText: nil, destination: destination)] : sentences
        } else {
            parts = [part(finalText, language: finalLanguage, names: detected)]
        }
        guard parts.contains(where: { $0.understoodText == nil }) else {
            if let native, !nativeCoveredByBidirectional,
               parts.allSatisfy({ LanguageDetection.isPurelyLanguage(native, detected: $0.language, text: $0.text, names: LanguageDetection.names(in: $0.text, reported: $0.language)) }) {
                nativeSkippedMT += 1
            }
            response.displayUnderstood(in: destination)
            return response
        }
        let pendingPartIndices = parts.indices.filter { parts[$0].understoodText == nil }
        let neededTargets = Array(Set(pendingPartIndices.map { parts[$0].destination.modelLanguage })).sorted()
        // Dual-tier live draft translation: use dedicated lightweight `--draft-mt` (e.g. Hy-MT3-1.8B-4bit,
        // ~10 ms TTFT) for in-progress drafts while reserving the flagship primary MT (e.g. Hy-MT3-7B-4bit)
        // for finals. If no draft MT is configured and the primary MT is heavy (>2.5 GB), skip draft MT so
        // heavy translation never blocks incoming finals.
        let useDraftModel: Bool
        let activeMTFolder: URL
        if request.isDraft == true {
            if let draftFolder = options.draftMT,
               draftFolder.standardizedFileURL != options.mt?.standardizedFileURL {
                useDraftModel = true
                activeMTFolder = draftFolder
            } else if let primaryMT = options.mt, Self.isLightweightMT(primaryMT) {
                useDraftModel = false
                activeMTFolder = primaryMT
            } else {
                return response
            }
        } else {
            guard let mt = options.mt else {
                response.translationError = "Translation model is unavailable."
                return response
            }
            useDraftModel = false
            activeMTFolder = mt
        }
        if request.emitOriginal == true {
            var original = response
            original.stage = "original"
            try emit(original)
        }
        do {
            let activeTranslator: ModelContainer
            let activeVariant: HYMTAdapter.Variant?
            let activeEngine: TranslationEngine
            if useDraftModel {
                let newlyLeased = draftTranslator == nil
                if newlyLeased {
                    try leases.hold(activeMTFolder)
                    draftHymtVariant = HYMTAdapter.variant(in: activeMTFolder)
                    draftIsTranslateGemma = draftHymtVariant == nil && TranslateGemmaAdapter.isTranslateGemma(in: activeMTFolder)
                }
                if let variant = draftHymtVariant,
                   neededTargets.contains(where: { HYMTAdapter.language($0, variant: variant) == nil }) {
                    if newlyLeased { leases.release(activeMTFolder) }
                    return response
                }
                if draftIsTranslateGemma,
                   neededTargets.contains(where: { TranslateGemmaAdapter.languageCode(for: $0) == nil }) {
                    if newlyLeased { leases.release(activeMTFolder) }
                    return response
                }
                if draftTranslator == nil {
                    do {
                        draftTranslator = try await LLMModelFactory.shared.loadContainer(
                            from: activeMTFolder, using: CachingTokenizerLoader.shared)
                    } catch {
                        if newlyLeased { leases.release(activeMTFolder) }
                        throw error
                    }
                    draftMTLoads += 1
                    Memory.clearCache()
                }
                usedDraftMT = true
                lastDraftMTUse = DispatchTime.now().uptimeNanoseconds
                guard let loaded = draftTranslator else { return response }
                activeTranslator = loaded
                activeVariant = draftHymtVariant
                activeEngine = draftTranslationEngine
            } else {
                // Tiered cold-start preview: if a heavy primary MT (e.g. 7B) was evicted on idle while the
                // lightweight draft MT (1.8B) is already resident, stream an instant ~25 ms draft preview
                // before loading the multi-GB primary weights for final refinement.
                let canPreviewWithWarmDraft = translator == nil
                    && request.text != nil
                    && request.emitOriginal == true
                    && request.streamPartials != false
                    && parts.count == 1
                    && parts[0].understoodText == nil
                if canPreviewWithWarmDraft,
                   let warmDraft = draftTranslator,
                   let draftFolder = options.draftMT {
                    let part = parts[0]
                    let draftSupported: Bool
                    if let dVar = draftHymtVariant {
                        draftSupported = HYMTAdapter.language(part.destination.modelLanguage, variant: dVar) != nil
                    } else if draftIsTranslateGemma {
                        draftSupported = TranslateGemmaAdapter.languageCode(for: part.destination.modelLanguage, script: part.destination.script) != nil
                    } else {
                        draftSupported = true
                    }
                    if draftSupported {
                        usedDraftMT = true
                        lastDraftMTUse = DispatchTime.now().uptimeNanoseconds
                        let baseResponse = response
                        let dest = part.destination
                        if let quickDraft = try? await translate(
                            part.text,
                            target: dest.modelLanguage,
                            targetScript: dest.script,
                            source: part.language,
                            using: warmDraft,
                            engine: draftTranslationEngine,
                            hymtVariant: draftHymtVariant,
                            modelKey: draftFolder.path,
                            written: true,
                            isDraft: false,
                            onPartial: { @Sendable partialText in
                                var update = baseResponse
                                update.stage = "partial"
                                update.translation = dest.display(partialText)
                                try? emit(update)
                            }
                        ) {
                            var update = baseResponse
                            update.stage = "partial"
                            update.translation = dest.display(quickDraft)
                            try? emit(update)
                        }
                    }
                }

                let newlyLeased = translator == nil
                if newlyLeased {
                    try leases.hold(activeMTFolder)
                    hymtVariant = HYMTAdapter.variant(in: activeMTFolder)
                    isTranslateGemma = hymtVariant == nil && TranslateGemmaAdapter.isTranslateGemma(in: activeMTFolder)
                }
                if let variant = hymtVariant,
                   let unsupported = neededTargets.first(where: { HYMTAdapter.language($0, variant: variant) == nil }) {
                    if newlyLeased { leases.release(activeMTFolder) }
                    throw HYMTAdapter.AdapterError.unsupportedLanguage(unsupported, variant)
                }
                if isTranslateGemma,
                   let unsupported = neededTargets.first(where: { TranslateGemmaAdapter.languageCode(for: $0) == nil }) {
                    if newlyLeased { leases.release(activeMTFolder) }
                    throw TranslateGemmaAdapter.AdapterError.unsupportedLanguage(unsupported)
                }
                if translator == nil {
                    do {
                        translator = try await LLMModelFactory.shared.loadContainer(
                            from: activeMTFolder, using: CachingTokenizerLoader.shared)
                    } catch {
                        if newlyLeased { leases.release(activeMTFolder) }
                        throw error
                    }
                    mtLoads += 1
                    Memory.clearCache()
                }
                usedMT = true
                lastMTUse = DispatchTime.now().uptimeNanoseconds
                guard let loaded = translator else { throw WorkerError.invalid("Unable to load translation model.") }
                activeTranslator = loaded
                activeVariant = hymtVariant
                activeEngine = translationEngine
            }
            var lines = [String](repeating: "", count: parts.count)
            let streamPartials = request.emitOriginal == true && request.streamPartials != false
            if !streamPartials && pendingPartIndices.count >= 2 {
                for index in parts.indices where parts[index].understoodText != nil {
                    let original = parts[index].understoodText!
                    if original != parts[index].text { turns?[index].translation = original }
                    lines[index] = original
                }
                var groupsByTarget = [String: [Int]]()
                var scriptByTarget = [String: TranslationTarget.ChineseScript]()
                var targetOrder = [String]()
                for index in pendingPartIndices {
                    let dest = parts[index].destination
                    let groupKey = dest.script?.rawValue ?? dest.modelLanguage
                    if groupsByTarget[groupKey] == nil {
                        targetOrder.append(groupKey)
                        scriptByTarget[groupKey] = dest.script
                    }
                    groupsByTarget[groupKey, default: []].append(index)
                }
                for groupKey in targetOrder {
                    guard let indices = groupsByTarget[groupKey], !indices.isEmpty else { continue }
                    let partTarget = parts[indices[0]].destination.modelLanguage
                    let pendingItems = indices.map { (text: parts[$0].text, source: parts[$0].language) }
                    let translatedBatch = try await translateBatchItems(
                        pendingItems,
                        target: partTarget,
                        targetScript: scriptByTarget[groupKey],
                        using: activeTranslator,
                        engine: activeEngine,
                        hymtVariant: activeVariant,
                        modelKey: activeMTFolder.path,
                        written: request.text != nil
                    )
                    for (index, translated) in zip(indices, translatedBatch) {
                        let line = parts[index].destination.display(translated)
                        turns?[index].translation = line
                        lines[index] = line
                    }
                }
            } else {
                var streamedLines = [String]()
                for (index, part) in parts.enumerated() {
                    let line: String
                    if let original = part.understoodText {
                        line = original
                    } else {
                        let existingLines = streamedLines
                        let existingTurns = turns
                        let baseResponse = response
                        let partDestination = part.destination
                        let partialHandler: (@Sendable (String) -> Void)?
                        if streamPartials {
                            partialHandler = { @Sendable partialText in
                                let formatted = partDestination.display(partialText)
                                var update = baseResponse
                                update.stage = "partial"
                                var partialTurns = existingTurns
                                if partialTurns != nil { partialTurns?[index].translation = formatted }
                                update.speakerTurns = partialTurns
                                update.translation = (existingLines + [formatted]).joined(separator: existingTurns == nil ? " " : "\n")
                                try? emit(update)
                            }
                        } else {
                            partialHandler = nil
                        }
                        let translated = try await translate(part.text, target: part.destination.modelLanguage,
                                                             targetScript: part.destination.script, source: part.language,
                                                             using: activeTranslator, engine: activeEngine,
                                                             hymtVariant: activeVariant, modelKey: activeMTFolder.path,
                                                             written: request.text != nil,
                                                             isDraft: request.isDraft == true,
                                                             onPartial: partialHandler)
                        line = part.destination.display(translated)
                    }
                    if part.understoodText == nil || line != part.text { turns?[index].translation = line }
                    lines[index] = line
                    streamedLines.append(line)
                    if streamPartials && index + 1 < parts.count {
                        var stepUpdate = response
                        stepUpdate.stage = "partial"
                        stepUpdate.translation = streamedLines.joined(separator: turns == nil ? " " : "\n")
                        stepUpdate.speakerTurns = turns
                        try? emit(stepUpdate)
                    }
                }
            }
            response.translation = lines.joined(separator: turns == nil ? " " : "\n")
            response.speakerTurns = turns
        } catch { response.translationError = error.localizedDescription }
        return response
    }

    static func splitChunks(_ text: String, maxCharacters: Int = 400) -> [String] {
        WorkerTextChunker.splitChunks(text, maxCharacters: maxCharacters)
    }

    static func joinTranslatedChunks(_ chunks: [String]) -> String {
        WorkerTextChunker.joinTranslatedChunks(chunks)
    }

    private func translateBatchItems(
        _ items: [(text: String, source: String?)],
        target: String,
        targetScript: TranslationTarget.ChineseScript? = nil,
        using translator: ModelContainer,
        engine: TranslationEngine,
        hymtVariant: HYMTAdapter.Variant?,
        modelKey: String,
        written: Bool
    ) async throws -> [String] {
        var flatChunks = [(text: String, source: String?)]()
        var chunkCounts = [Int]()
        chunkCounts.reserveCapacity(items.count)
        for item in items {
            let chunks = Self.splitChunks(item.text)
            chunkCounts.append(chunks.count)
            for chunk in chunks {
                flatChunks.append((text: chunk, source: item.source))
            }
        }
        guard !flatChunks.isEmpty else { return [String](repeating: "", count: items.count) }
        let rawResults = try await engine.translateBatch(
            flatChunks,
            target: target,
            targetScript: targetScript,
            model: translator,
            modelKey: modelKey,
            hymtVariant: hymtVariant,
            written: written
        )
        var outputs = [String]()
        outputs.reserveCapacity(items.count)
        var cursor = 0
        for count in chunkCounts {
            if count == 0 {
                outputs.append("")
                continue
            }
            var joined = [String]()
            joined.reserveCapacity(count)
            for j in 0..<count {
                let line = rawResults[cursor + j].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty else { throw WorkerError.invalid("Translation model produced an empty response.") }
                joined.append(line)
            }
            cursor += count
            outputs.append(Self.joinTranslatedChunks(joined))
        }
        return outputs
    }

    /// Splits a multi-sentence live draft into already-completed leading sentences (which hit
    /// `TranslationEngine`'s 0 ms LRU cache on every subsequent draft update) plus an optional
    /// trailing in-progress clause (which uses longest-common-prefix KV reuse).
    private static func splitDraftSentences(_ text: String) -> (completed: [String], trailing: String?)? {
        guard text.count <= 400 else { return nil }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var pieces = [String]()
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let s = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { pieces.append(s) }
            return true
        }
        guard pieces.count >= 2 else { return nil }
        let terminalChars = CharacterSet(charactersIn: ".!?。！？\n")
        let closingWrappers = CharacterSet(charactersIn: "\"'”’）)]】》」』")
        func endsSentence(_ s: String) -> Bool {
            var idx = s.endIndex
            while idx > s.startIndex {
                idx = s.index(before: idx)
                let scalars = s[idx].unicodeScalars
                if scalars.allSatisfy({ closingWrappers.contains($0) }) { continue }
                return scalars.allSatisfy({ terminalChars.contains($0) })
            }
            return false
        }
        var completed = [String]()
        var splitAt = 0
        while splitAt < pieces.count && endsSentence(pieces[splitAt]) {
            completed.append(pieces[splitAt])
            splitAt += 1
        }
        guard !completed.isEmpty else { return nil }
        let remainder = pieces[splitAt...].joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return (completed: completed, trailing: remainder.isEmpty ? nil : remainder)
    }

    private func translate(_ text: String, target: String, targetScript: TranslationTarget.ChineseScript? = nil,
                           source: String?, using translator: ModelContainer,
                           engine: TranslationEngine, hymtVariant: HYMTAdapter.Variant?,
                           modelKey: String, written: Bool = false, isDraft: Bool = false,
                           onPartial: (@Sendable (String) -> Void)? = nil) async throws -> String {
        if isDraft, let split = Self.splitDraftSentences(text) {
            var output = [String]()
            output.reserveCapacity(split.completed.count + (split.trailing == nil ? 0 : 1))
            for sentence in split.completed {
                let result = try await engine.translate(
                    sentence,
                    target: target,
                    targetScript: targetScript,
                    source: source,
                    model: translator,
                    modelKey: modelKey,
                    hymtVariant: hymtVariant,
                    written: written,
                    isDraft: false
                )
                let line = result.trimmingCharacters(in: .whitespacesAndNewlines)
                if !line.isEmpty { output.append(line) }
            }
            if let trailing = split.trailing {
                let prefixOut = output
                let trailPartial: (@Sendable (String) -> Void)? = onPartial.map { handler in
                    { @Sendable partial in
                        handler(Self.joinTranslatedChunks(prefixOut + [partial]))
                    }
                }
                let result = try await engine.translate(
                    trailing,
                    target: target,
                    targetScript: targetScript,
                    source: source,
                    model: translator,
                    modelKey: modelKey,
                    hymtVariant: hymtVariant,
                    written: written,
                    isDraft: true,
                    onPartial: trailPartial
                )
                let line = result.trimmingCharacters(in: .whitespacesAndNewlines)
                if !line.isEmpty { output.append(line) }
            }
            let joined = Self.joinTranslatedChunks(output)
            guard !joined.isEmpty else { throw WorkerError.invalid("Translation model produced an empty response.") }
            return joined
        }
        let chunks = Self.splitChunks(text)
        guard !chunks.isEmpty else { return "" }
        if chunks.count >= 2 && onPartial == nil {
            let rawResults = try await engine.translateBatch(
                chunks.map { (text: $0, source: source) },
                target: target,
                targetScript: targetScript,
                model: translator,
                modelKey: modelKey,
                hymtVariant: hymtVariant,
                written: written
            )
            var output = [String]()
            output.reserveCapacity(rawResults.count)
            for result in rawResults {
                let line = result.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty else { throw WorkerError.invalid("Translation model produced an empty response.") }
                output.append(line)
            }
            return Self.joinTranslatedChunks(output)
        }
        var output = [String]()
        for (chunkIndex, chunk) in chunks.enumerated() {
            let prefixOut = output
            let chunkPartial: (@Sendable (String) -> Void)?
            if let onPartial {
                chunkPartial = { @Sendable partial in
                    onPartial(Self.joinTranslatedChunks(prefixOut + [partial]))
                }
            } else {
                chunkPartial = nil
            }
            let result = try await engine.translate(
                chunk,
                target: target,
                targetScript: targetScript,
                source: source,
                model: translator,
                modelKey: modelKey,
                hymtVariant: hymtVariant,
                written: written,
                isDraft: isDraft && chunkIndex == chunks.count - 1,
                onPartial: chunkPartial
            )
            let line = result.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { throw WorkerError.invalid("Translation model produced an empty response.") }
            output.append(line)
        }
        return Self.joinTranslatedChunks(output)
    }
}

#if os(macOS)
package enum Worker {
    private static func write(_ response: Response, to output: FileHandle) throws {
        var data = try JSONEncoder().encode(response)
        data.append(10)
        try output.write(contentsOf: data)
    }

    static func asrDirectory(_ arguments: [String]) -> URL? {
        if arguments.count == 3, arguments.prefix(2).elementsEqual(["--validate", "asr"]) {
            return URL(fileURLWithPath: arguments[2], isDirectory: true)
        }
        for i in stride(from: 0, to: arguments.count - 1, by: 2) where arguments[i] == "--asr" {
            return URL(fileURLWithPath: arguments[i + 1], isDirectory: true)
        }
        return nil
    }

    package static func main() async {
        // Some MLX loaders print status messages. Keep stdout exclusively for the protocol.
        let saved = dup(STDOUT_FILENO)
        guard saved >= 0, dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else { exit(1) }
        let output = FileHandle(fileDescriptor: saved, closeOnDealloc: true)
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            // MLX selects its default library once, before the first GPU operation.
            // Keep the existing library for all non-Cohere workers.
            if let path = asrDirectory(arguments), ASRModelKind.detect(in: path) == .cohere2,
               let executable = Bundle.main.executableURL {
                let precise = executable.deletingLastPathComponent().appending(path: "cohere.metallib")
                if FileManager.default.fileExists(atPath: precise.path) { GPU.metallib = precise }
            }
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
            if arguments.first == "--quantize" {
                guard arguments.count == 5 || arguments.count == 6 else {
                    throw WorkerError.invalid("Usage: --quantize KIND INPUT_DIR OUTPUT_DIR BITS [GROUP_SIZE]")
                }
                let kind = arguments[1]
                let inputDir = URL(fileURLWithPath: arguments[2], isDirectory: true)
                let outputDir = URL(fileURLWithPath: arguments[3], isDirectory: true)
                guard let bits = Int(arguments[4]) else {
                    throw WorkerError.invalid("Invalid quantization bit width.")
                }
                let groupSize: Int
                if arguments.count == 6 {
                    guard let parsed = Int(arguments[5]) else {
                        throw WorkerError.invalid("Invalid quantization group size.")
                    }
                    groupSize = parsed
                } else {
                    groupSize = 64
                }
                try await ModelQuantizer.quantize(
                    kind: kind,
                    inputDirectory: inputDir,
                    outputDirectory: outputDir,
                    bits: bits,
                    groupSize: groupSize
                )
                return
            }
            if arguments.first == "--validate" {
                guard arguments.count == 3 else { throw WorkerError.invalid("Usage: --validate KIND MODEL_DIRECTORY") }
                let directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
                switch arguments[1] {
                case "vad": _ = try SileroVAD.fromModelDirectory(directory)
                case "asr": _ = try await ASRModel.load(from: directory)
                case "diarization": _ = try SortformerModel.fromModelDirectory(directory)
                case "separation", "separation3": _ = try MossFormer2Separator(directory: directory)
                case "voiceprint": _ = try VoiceprintFactory.load(from: directory)
                case "ocr": _ = try await DocumentTextReader(directory: directory).read([DocumentTextReader.probe])
                case "mt":
                    let model = try await LLMModelFactory.shared.loadContainer(from: directory, using: CachingTokenizerLoader.shared)
                    let variant = HYMTAdapter.variant(in: directory)
                    if variant == nil && TranslateGemmaAdapter.isTranslateGemma(in: directory) {
                        try await TranslateGemmaAdapter.validateProbe(model: model)
                    }
                    // Warm & verify the exact fused FastTextTranslationRunner + custom Metal kernels
                    // (both scalar prefill/decode and masked batched prefill/decode) + template boundary cache
                    // so first real translation never stalls on runtime Metal shader compilation.
                    let engine = TranslationEngine()
                    _ = try await engine.translate(
                        "Bonjour.",
                        target: "English",
                        source: "French",
                        model: model,
                        modelKey: directory.path,
                        hymtVariant: variant,
                        written: true,
                        maxTokens: 6
                    )
                    try? await engine.prewarm(
                        target: "Chinese",
                        targetScript: .simplified,
                        model: model,
                        modelKey: directory.path,
                        hymtVariant: variant
                    )
                    _ = try? await engine.translateBatch(
                        [("Bonjour.", "French"), ("The library opens on Friday.", "English")],
                        target: "Chinese",
                        targetScript: .simplified,
                        model: model,
                        modelKey: directory.path,
                        hymtVariant: variant,
                        written: true,
                        maxTokens: 6
                    )
                default: throw WorkerError.invalid("Unsupported model role.")
                }
                return
            }
            let runtime = Runtime(try Options(arguments: arguments))
            // Keep MLX's Metal recycle pool lean (32 MiB) so steady-state RSS stays minimal
            // while still reusing hot intermediate tensors across consecutive decode steps.
            Memory.cacheLimit = 32 * 1024 * 1024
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
#endif

#if os(iOS)
/// The same single-consumer contract as the worker pipe. Actor reentrancy alone
/// would allow a second request into MLX when the first awaits a tokenizer.
public final class EmbeddedInference: @unchecked Sendable {
    public static let shared = EmbeddedInference()
    public enum Failure: Error { case insufficientMemory }

    private actor Gate {
        var occupied = false
        var waiting: [CheckedContinuation<Void, Never>] = []
        func acquire() async {
            if !occupied { occupied = true; return }
            await withCheckedContinuation { waiting.append($0) }
        }
        func release() {
            if waiting.isEmpty { occupied = false } else { waiting.removeFirst().resume() }
        }
    }

    private let gate = Gate()
    private var runtime: Runtime?
    private var configuration: [String] = []
    private init() {}

    public func unload() async {
        await gate.acquire()
        if runtime != nil {
            runtime = nil
            configuration = []
            await CachingTokenizerLoader.shared.clear()
            Memory.clearCache()
        }
        await gate.release()
    }

    /// Uses the worker's existing request and response schema without spawning
    /// a helper or granting a separate process access to the app container.
    public func perform(_ data: Data, transcription: URL?, translation: URL?,
                        emit: @escaping @Sendable (Data) -> Void = { _ in }) async throws -> Data {
        await gate.acquire()
        do {
            try Task.checkCancellation()
            var arguments = [String]()
            if let transcription { arguments += ["--asr", transcription.path] }
            if let translation { arguments += ["--mt", translation.path] }
            let request = try JSONDecoder().decode(Request.self, from: data)
            // Drop the idle engine before declining to load another model.
            if arguments != configuration || runtime?.hasLoadHeadroom(for: request) != true {
                runtime = nil
                await CachingTokenizerLoader.shared.clear()
                Memory.clearCache()
                try Task.checkCancellation()
                runtime = Runtime(try Options(arguments: arguments))
                configuration = arguments
            }
            guard let runtime else { throw WorkerError.invalid("No model loaded.") }
            guard runtime.hasLoadHeadroom(for: request) else { throw Failure.insufficientMemory }
            let response = try await runtime.process(request) { partial in
                emit(try JSONEncoder().encode(partial))
            }
            let result = try JSONEncoder().encode(response)
            await gate.release()
            return result
        } catch {
            await gate.release()
            throw error
        }
    }
}
#endif
