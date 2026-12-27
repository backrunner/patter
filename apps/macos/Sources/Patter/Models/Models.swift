import AppKit
import Combine
import CryptoKit

func l(_ english: String, _ chinese: String) -> String {
    Locale.preferredLanguages.first?.hasPrefix("zh") == true ? chinese : english
}

struct PatterError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ModelPreset: Codable, Identifiable {
    struct Asset: Codable {
        let url: URL
        let path: String
        let size: Int64
        let sha256: String
        var gitBlobSHA1: String? = nil
        var digest: String { gitBlobSHA1 ?? sha256 }
    }
    let kind: String
    let name: String
    let revision: String
    let files: [Asset]
    var storage: String? = nil
    var family: String? = nil
    var familyName: String? = nil
    var quantization: String? = nil
    var repository: String? = nil
    var license: String? = nil
    var adapter: String? = nil
    var architecture: String? = nil
    var isCohere: Bool { architecture == "cohere_asr_v2" || id.hasPrefix("cohere-transcribe-2-") }
    var id: String { storage ?? kind }
    var familyKey: String { family ?? id }
    var displayTitle: String { familyName ?? name }
    var quantizationLabel: String? {
        if let quantization, !quantization.isEmpty { return quantization }
        let lower = name.lowercased()
        if lower.contains("4bit") || lower.contains("4-bit") { return "4-bit" }
        if lower.contains("5bit") || lower.contains("5-bit") { return "5-bit" }
        if lower.contains("6bit") || lower.contains("6-bit") { return "6-bit" }
        if lower.contains("8bit") || lower.contains("8-bit") { return "8-bit" }
        if lower.contains("bf16") { return "BF16" }
        if lower.contains("fp16") { return "FP16" }
        if lower.contains("fp32") { return "FP32" }
        return nil
    }
    var quantizationBits: Int? {
        guard let label = quantizationLabel?.lowercased() else { return nil }
        if label.hasPrefix("4") { return 4 }
        if label.hasPrefix("5") { return 5 }
        if label.hasPrefix("6") { return 6 }
        if label.hasPrefix("8") { return 8 }
        if label.contains("16") { return 16 }
        if label.contains("32") { return 32 }
        return nil
    }
    /// Rough steady-state unified memory footprint (weights + KV cache / runtime overhead).
    var estimatedMemoryBytes: Int64 {
        if size < 100_000_000 {
            return Int64(Double(size) * 1.5) + 16_000_000
        }
        return Int64(Double(size) * 1.25) + 300_000_000
    }
    var size: Int64 { files.reduce(0) { $0 + $1.size } }
    var hubRepository: String? {
        if let repository { return repository }
        guard let url = (files.first(where: { $0.path == "config.json" }) ?? files.first)?.url,
              url.host == "huggingface.co" else { return nil }
        let path = url.pathComponents
        guard path.count >= 5, path[3] == "resolve" else { return nil }
        return path[1] + "/" + path[2]
    }
}

struct ModelGroup: Identifiable {
    let id: String
    let kind: String
    let title: String
    let variants: [ModelPreset]
    var hasMultipleQuantizations: Bool { variants.count > 1 }
}

/// How far an installation is, across all of the model's files.
struct ModelDownload: Equatable {
    enum Phase: Equatable { case preparing, downloading, verifying, testing, converting }
    var phase = Phase.preparing
    var received: Int64 = 0
    var total: Int64 = 0
    /// Bytes per second, smoothed. Zero until it is known.
    var speed: Double = 0

    var fraction: Double { total > 0 ? min(1, Double(received) / Double(total)) : 0 }
    var secondsLeft: Double? { phase == .downloading && speed > 1 ? Double(max(0, total - received)) / speed : nil }

    /// `seconds` is the time since the last measurement. False when that is too short to say anything.
    @discardableResult
    mutating func measure(_ bytes: Int64, after seconds: Double) -> Bool {
        guard seconds >= 0.3, bytes >= 0 else { return false }
        let latest = Double(bytes) / seconds
        speed = speed == 0 ? latest : speed * 0.7 + latest * 0.3
        return true
    }
}

struct ReclaimableModel: Identifiable, Equatable {
    enum Kind: Equatable {
        case unusedInstalled(presetID: String, modelKind: String)
        case obsoleteFolder
        case stalePartial
    }
    let id: String
    let displayName: String
    let size: Int64
    let kind: Kind
}

@MainActor
final class ModelLibrary: ObservableObject {
    nonisolated static let root = URL.applicationSupportDirectory.appending(path: "Patter/Models", directoryHint: .isDirectory)
    typealias Fetch = (URL) async throws -> (URL, URLResponse)
    private let directory: URL
    private let fetch: Fetch?
    private let validationWorker: URL
    @Published private(set) var presets: [ModelPreset] = []
    @Published private(set) var installed = Set<String>()
    @Published private(set) var selection = [String: String]()
    @Published private(set) var ready = Set<String>()
    @Published private(set) var downloads: [String: ModelDownload] = [:]
    @Published private(set) var paused = Set<String>()
    /// Bytes already on disk for each paused download.
    @Published private(set) var partials: [String: Int64] = [:]
    /// Why the last attempt for a model stopped, until it is retried or dismissed.
    @Published private(set) var failures: [String: String] = [:]
    /// Models to use as soon as they can be, by kind. The current one stays in use until then.
    @Published private(set) var switching: [String: String] = [:]
    @Published private(set) var freeSpace: Int64?
    @Published private(set) var totalDiskUsage: Int64 = 0
    @Published private(set) var reclaimable: [ReclaimableModel] = []
    @Published var error: String?
    private var tasks: [String: Task<Void, Never>] = [:]
    private var discard = Set<String>()
    private var transferring = Set<String>()
    private var meters: [String: (date: Date, bytes: Int64)] = [:]
    /// Set while captions run. They keep the models they started with, so a new choice waits.
    /// Called with the kind once a chosen model is in place, so a task done online can come back to this Mac.
    var onUse: ((String) -> Void)?
    var sessionActive = false { didSet { if oldValue, !sessionActive { applySwitches() } } }

    var reclaimableBytes: Int64 { reclaimable.reduce(0) { $0 + $1.size } }

    init(directory: URL = ModelLibrary.root, catalog: [ModelPreset]? = nil,
         validationWorker: URL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/patter-mlx-worker"),
         fetch: Fetch? = nil) {
        self.directory = directory
        self.fetch = fetch
        self.validationWorker = validationWorker
        do {
            if let catalog {
                presets = catalog
            } else {
                guard let url = Bundle.main.url(forResource: "models", withExtension: "json") else {
                    throw PatterError(l("The model catalog is missing from the app.", "应用内缺少模型目录。"))
                }
                presets = try JSONDecoder().decode([ModelPreset].self, from: Data(contentsOf: url))
            }
            let imported = directory.appending(path: "imports.json")
            if FileManager.default.fileExists(atPath: imported.path) {
                presets += try JSONDecoder().decode([ModelPreset].self, from: Data(contentsOf: imported))
            }
            refresh()
        } catch { self.error = error.localizedDescription }
    }

    private nonisolated static func savedSelection(in root: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: root.appending(path: "selection.json")),
              let values = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return values.filter { ["asr", "mt", "diarization", "separation", "separation3", "voiceprint", "vad", "ocr", draftKey].contains($0.key) &&
            $0.value.range(of: "^[A-Za-z0-9_-]{1,100}$", options: .regularExpression) != nil }
    }

    /// In the saved choices, says whether a small model may draft captions. Absent means it may.
    private nonisolated static let draftKey = "draft"

    nonisolated static let preferredASRStorage = [
        "qwen3-asr-17b",
        "qwen3-asr-17b-8bit",
        "asr",
        "qwen3-asr-06b-8bit",
        "voxtral-mini-4b-realtime-4bit",
        "voxtral-mini-4b-realtime-fp16",
        "vibevoice-asr-streaming-7b-4bit",
        "vibevoice-asr-streaming-7b-bf16",
        "vibevoice-asr-4bit",
        "vibevoice-asr-8bit",
        "vibevoice-asr-bf16",
        "cohere-transcribe-2-6bit",
        "cohere-transcribe-2-nano-8bit",
    ]

    nonisolated static let preferredMTStorage = [
        "hy-mt3-18b-4bit",
        "hy-mt3-18b-8bit",
        "hy-mt3-7b-4bit",
        "hy-mt3-7b-8bit",
        "translategemma-4b-it-4bit",
        "translategemma-4b-it-8bit",
        "qwen3-17b-4bit",
        "qwen3-17b-8bit",
        "qwen3-4b-instruct-2507-4bit",
        "qwen3-4b-instruct-2507-8bit",
    ]

    /// Returns true if `directory` contains single-file or sharded MLX safetensors weights.
    nonisolated static func hasWeights(in directory: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: directory.appending(path: "model.safetensors").path)
            || fm.fileExists(atPath: directory.appending(path: "model.safetensors.index.json").path)
        {
            return true
        }
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return false }
        return names.contains { $0.hasSuffix(".safetensors") }
    }

    private nonisolated static func importedStorageIDs(for kind: String, in root: URL) -> [String] {
        guard let data = try? Data(contentsOf: root.appending(path: "imports.json")),
              let imported = try? JSONDecoder().decode([ModelPreset].self, from: data) else { return [] }
        return imported.filter { $0.kind == kind }.map(\.id)
    }

    nonisolated static func selectedURL(for kind: String, in root: URL = ModelLibrary.root) -> URL {
        if let saved = savedSelection(in: root)[kind] {
            let url = root.appending(path: saved, directoryHint: .isDirectory)
            if hasWeights(in: url) || FileManager.default.fileExists(atPath: url.appending(path: "config.json").path) {
                return url
            }
        }
        if kind == "mt" {
            for candidate in preferredMTStorage {
                let url = root.appending(path: candidate, directoryHint: .isDirectory)
                if hasWeights(in: url) { return url }
            }
            let legacyMT = root.appending(path: "mt", directoryHint: .isDirectory)
            if hasWeights(in: legacyMT) { return legacyMT }
            for candidate in importedStorageIDs(for: "mt", in: root) {
                let url = root.appending(path: candidate, directoryHint: .isDirectory)
                if hasWeights(in: url) { return url }
            }
        }
        if kind == "asr" {
            let defaultASR = root.appending(path: "asr", directoryHint: .isDirectory)
            if hasWeights(in: defaultASR) || FileManager.default.fileExists(atPath: defaultASR.appending(path: "config.json").path) {
                return defaultASR
            }
            for candidate in preferredASRStorage {
                let url = root.appending(path: candidate, directoryHint: .isDirectory)
                if hasWeights(in: url) { return url }
            }
            for candidate in importedStorageIDs(for: "asr", in: root) {
                let url = root.appending(path: candidate, directoryHint: .isDirectory)
                if hasWeights(in: url) { return url }
            }
        }
        return root.appending(path: kind, directoryHint: .isDirectory)
    }

    private nonisolated static func selectedOptional(_ kind: String, in root: URL) -> URL? {
        guard let saved = savedSelection(in: root)[kind] else { return nil }
        let url = root.appending(path: saved, directoryHint: .isDirectory)
        return (hasWeights(in: url) || FileManager.default.fileExists(atPath: url.appending(path: "config.json").path)) ? url : nil
    }

    nonisolated static func selectedDiarizer(in root: URL = ModelLibrary.root) -> URL? {
        selectedOptional("diarization", in: root)
    }

    nonisolated static func selectedVAD(in root: URL = ModelLibrary.root) -> URL? {
        selectedOptional("vad", in: root)
    }

    nonisolated static func selectedSeparator(in root: URL = ModelLibrary.root) -> URL? {
        selectedOptional("separation", in: root)
    }

    nonisolated static func selectedSeparator3(in root: URL = ModelLibrary.root) -> URL? {
        selectedOptional("separation3", in: root)
    }

    nonisolated static func selectedVoiceprint(in root: URL = ModelLibrary.root) -> URL? {
        selectedOptional("voiceprint", in: root)
    }

    nonisolated static func selectedOCR(in root: URL = ModelLibrary.root) -> URL? {
        selectedOptional("ocr", in: root)
    }

    nonisolated static let draftModelID = "hy-mt3-18b-4bit"
    nonisolated static let draftsFitThisMac = ProcessInfo.processInfo.physicalMemory >= 24 * 1024 * 1024 * 1024
    /// Fast enough to translate captions live without a second model.
    nonisolated static let lightweightTranslators: Set<String> = [
        "hy-mt3-18b-4bit", "hy-mt3-18b-8bit", "qwen3-17b-4bit", "qwen3-17b-8bit",
    ]

    /// Selects a lightweight draft translator (`hy-mt3-18b-4bit`) alongside a heavy flagship MT
    /// (e.g. `hy-mt3-7b-*`, `translategemma-*`, `qwen3-4b-*`) on >= 24 GB Macs so live drafts stream
    /// ~10 ms TTFT translations while finals refine seamlessly with the heavier primary model.
    nonisolated static func selectedDraftMT(in root: URL = ModelLibrary.root, primaryMT: URL? = nil) -> URL? {
        guard draftsFitThisMac, savedSelection(in: root)[draftKey] != "off" else { return nil }
        let primary = (primaryMT ?? selectedURL(for: "mt", in: root)).standardizedFileURL
        let primaryID = primary.lastPathComponent.lowercased()
        guard !lightweightTranslators.contains(primaryID) else { return nil }
        let candidate = root.appending(path: draftModelID, directoryHint: .isDirectory).standardizedFileURL
        guard candidate != primary, hasWeights(in: candidate) else {
            return nil
        }
        return candidate
    }

    func groups(for kind: String) -> [ModelGroup] {
        var order: [String] = []
        var grouped: [String: [ModelPreset]] = [:]
        for preset in presets where preset.kind == kind {
            let key = preset.familyKey
            if grouped[key] == nil { order.append(key) }
            grouped[key, default: []].append(preset)
        }
        return order.compactMap { key in
            guard let items = grouped[key], let first = items.first else { return nil }
            let sorted = items.sorted { lhs, rhs in
                let lb = lhs.quantizationBits ?? Int.max
                let rb = rhs.quantizationBits ?? Int.max
                if lb != rb { return lb < rb }
                return lhs.size < rhs.size
            }
            return ModelGroup(id: key, kind: kind, title: first.displayTitle, variants: sorted)
        }
    }

    /// True when `model` (`hy-mt3-18b-4bit`) is actively paired as the fast live draft translator
    /// alongside a heavier primary translation model on Macs with >= 24 GB unified memory.
    func isActiveDraftMT(_ model: ModelPreset) -> Bool {
        guard model.id == Self.draftModelID,
              installed.contains(model.id),
              !isSelected(model) else { return false }
        guard let activePrimary = presets.first(where: { $0.kind == "mt" && installed.contains($0.id) && isSelected($0) }) else {
            return false
        }
        let primaryURL = directory.appending(path: activePrimary.id, directoryHint: .isDirectory)
        return Self.selectedDraftMT(in: directory, primaryMT: primaryURL)?.lastPathComponent == model.id
    }

    func refresh() {
        selection = Self.savedSelection(in: directory)
        let existingDirectory = FileManager.default.fileExists(atPath: directory.path) ? directory : FileManager.default.homeDirectoryForCurrentUser
        freeSpace = (try? existingDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        paused = Set(presets.filter { tasks[$0.id] == nil && FileManager.default.fileExists(atPath: partialFolder($0).path) }.map(\.id))
        partials = Dictionary(uniqueKeysWithValues: presets.filter { paused.contains($0.id) }.map { ($0.id, bytesOnDisk($0)) })
        installed = Set(presets.filter { model in
            !model.files.isEmpty && model.files.allSatisfy { asset in
                let url = directory.appending(path: model.id).appending(path: asset.path)
                return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int(exactly: asset.size)
            }
        }.map(\.id))
        ready = Set(presets.filter { installed.contains($0.id) && isSelected($0) }.map(\.kind))
        refreshStorageMetrics()
    }

    private func refreshStorageMetrics() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .totalFileAllocatedSizeKey],
            options: []
        ) else {
            totalDiskUsage = 0
            reclaimable = []
            return
        }
        let knownIDs = Set(presets.map(\.id))
        let validPartials = Set(presets.map { partialFolder($0).lastPathComponent })
        let metadataFiles: Set<String> = ["selection.json", "imports.json", ".DS_Store"]

        var totalBytes: Int64 = 0
        var sizeByFolder: [String: Int64] = [:]
        var items: [ReclaimableModel] = []

        for entry in entries {
            let name = entry.lastPathComponent
            if metadataFiles.contains(name) { continue }
            let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let bytes = isDir ? Self.directorySize(entry) : Self.fileSize(entry)
            totalBytes += bytes
            if isDir { sizeByFolder[name] = bytes }

            if name.hasPrefix(".download-") || name.hasPrefix(".staging-") {
                if !validPartials.contains(name) {
                    items.append(ReclaimableModel(
                        id: name,
                        displayName: name,
                        size: bytes,
                        kind: .stalePartial
                    ))
                }
            } else if isDir && !name.hasPrefix(".") && !knownIDs.contains(name) {
                items.append(ReclaimableModel(
                    id: name,
                    displayName: name,
                    size: bytes,
                    kind: .obsoleteFolder
                ))
            }
        }

        for preset in presets where installed.contains(preset.id) && tasks[preset.id] == nil {
            if !isSelected(preset) && !isActiveDraftMT(preset) {
                let bytes = sizeByFolder[preset.id] ?? preset.size
                items.append(ReclaimableModel(
                    id: preset.id,
                    displayName: preset.name,
                    size: bytes,
                    kind: .unusedInstalled(presetID: preset.id, modelKind: preset.kind)
                ))
            }
        }

        totalDiskUsage = totalBytes
        reclaimable = items.sorted { lhs, rhs in
            let lPriority = lhs.kind == .obsoleteFolder || lhs.kind == .stalePartial ? 0 : 1
            let rPriority = rhs.kind == .obsoleteFolder || rhs.kind == .stalePartial ? 0 : 1
            if lPriority != rPriority { return lPriority < rPriority }
            return lhs.size > rhs.size
        }
    }

    private nonisolated static func fileSize(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    private nonisolated static func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }

    func isSelected(_ model: ModelPreset) -> Bool {
        if let chosen = selection[model.kind],
           installed.contains(chosen),
           presets.contains(where: { $0.id == chosen }) {
            return chosen == model.id
        }
        if model.kind == "mt" {
            for candidate in Self.preferredMTStorage where installed.contains(candidate) {
                return model.id == candidate
            }
            if installed.contains("mt") { return model.id == "mt" }
            if let firstInstalled = presets.first(where: { $0.kind == "mt" && installed.contains($0.id) }) {
                return model.id == firstInstalled.id
            }
        }
        if model.kind == "asr", !installed.contains("asr") {
            for candidate in Self.preferredASRStorage where installed.contains(candidate) {
                return model.id == candidate
            }
            if let firstInstalled = presets.first(where: { $0.kind == "asr" && installed.contains($0.id) }) {
                return model.id == firstInstalled.id
            }
        }
        return model.kind == model.id && ["asr", "mt"].contains(model.kind)
    }

    func select(_ model: ModelPreset) {
        guard installed.contains(model.id) else { return }
        let changed = selection[model.kind] != model.id
        var choices = selection
        choices[model.kind] = model.id
        // The latest choice wins over a download that was going to take this place.
        switching.removeValue(forKey: model.kind)
        saveSelection(choices)
        if changed, !sessionActive, directory.standardizedFileURL == Self.root.standardizedFileURL {
            let isMT = (model.kind == "mt")
            Task.detached(priority: .utility) {
                _ = LocalInferencePool.shared.unloadIfIdle()
                if isMT { TextTranslationService.prewarm() }
            }
        }
    }

    /// Makes `model` the one in use: now, after its download, or when captions stop.
    func use(_ model: ModelPreset, token: String = "") {
        if installed.contains(model.id), !sessionActive { select(model); onUse?(model.kind); return }
        switching[model.kind] = model.id
        if !installed.contains(model.id) { download(model, token: token) }
    }

    /// Something else was chosen for the task, so a model still on its way won't take over when it arrives.
    func keepCurrent(_ kind: String) { if switching[kind] != nil { switching.removeValue(forKey: kind) } }

    private func applySwitches() {
        guard !sessionActive else { return }
        for (_, id) in switching where tasks[id] == nil && installed.contains(id) {
            if let model = presets.first(where: { $0.id == id }) { select(model); onUse?(model.kind) }
        }
    }

    func model(inUseFor kind: String) -> ModelPreset? {
        presets.first { $0.kind == kind && installed.contains($0.id) && isSelected($0) }
    }

    var draftsEnabled: Bool { selection[Self.draftKey] != "off" }
    func setDraftsEnabled(_ enabled: Bool) {
        var choices = selection
        choices[Self.draftKey] = enabled ? nil : "off"
        saveSelection(choices)
    }

    func disableOptionalModel(_ kind: String) {
        guard ["vad", "diarization", "separation", "separation3", "voiceprint", "ocr"].contains(kind) else { return }
        var choices = selection
        choices.removeValue(forKey: kind)
        switching.removeValue(forKey: kind)
        saveSelection(choices)
    }

    private func saveSelection(_ choices: [String: String]) {
        do {
            try JSONEncoder().encode(choices).write(to: directory.appending(path: "selection.json"), options: .atomic)
            refresh()
        } catch { self.error = error.localizedDescription }
    }

    func addRepository(_ input: String, token: String = "") async throws -> ModelPreset {
        let model = try await HubModels.inspect(input, token: token, worker: validationWorker)
        if let existing = presets.first(where: { $0.revision == model.revision && $0.hubRepository == model.repository }) {
            return existing
        }
        let updated = presets + [model]
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(updated.filter { $0.repository != nil }).write(to: directory.appending(path: "imports.json"), options: .atomic)
        presets = updated
        refresh()
        return model
    }

    /// Runs `patter-mlx-worker --quantize` to convert an installed unquantized (BF16/FP16) ASR or MT
    /// model into a compact local 4-bit or 8-bit MLX variant registered under the same model family.
    @discardableResult
    func quantizeInstalled(_ model: ModelPreset, bits: Int = 4, groupSize: Int = 64) -> Task<Void, Never>? {
        guard ["asr", "mt"].contains(model.kind), !model.isCohere,
              installed.contains(model.id),
              bits == 4 || bits == 8,
              model.quantizationBits == nil || (model.quantizationBits ?? 16) > bits else { return nil }
        if let existing = tasks[model.id] { return existing }
        let baseID = model.id
            .replacingOccurrences(of: "-bf16", with: "")
            .replacingOccurrences(of: "-fp16", with: "")
            .replacingOccurrences(of: "-fp32", with: "")
        let rawTarget = "\(baseID)-\(bits)bit-local"
        let sanitizedTarget = String(rawTarget.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }.prefix(100))
        guard !sanitizedTarget.isEmpty, tasks[sanitizedTarget] == nil else { return nil }
        if installed.contains(sanitizedTarget) { return nil }

        error = nil
        downloads[model.id] = ModelDownload(phase: .converting)
        let sourceDir = directory.appending(path: model.id, directoryHint: .isDirectory)
        let staging = directory.appending(path: ".staging-quantize-\(sanitizedTarget)", directoryHint: .isDirectory)
        let target = directory.appending(path: sanitizedTarget, directoryHint: .isDirectory)
        let worker = validationWorker
        let repoLabel = model.hubRepository ?? "local/quantized"

        let task = Task {
            let fs = FileManager.default
            var lock: Int32 = -1
            defer {
                if lock >= 0 { try? fs.removeItem(at: staging); close(lock) }
                // Cancelling a conversion must not discard a later download of the same model.
                discard.remove(model.id)
                downloads.removeValue(forKey: model.id)
                tasks.removeValue(forKey: model.id)
                refresh()
            }
            do {
                if fs.fileExists(atPath: staging.path) {
                    let stale = try Self.lockDirectory(staging)
                    defer { close(stale) }
                    try fs.removeItem(at: staging)
                }
                try fs.createDirectory(at: staging, withIntermediateDirectories: true)
                lock = try Self.lockDirectory(staging)
                try await Self.runQuantizeProcess(
                    worker: worker,
                    kind: model.kind,
                    input: sourceDir,
                    output: staging,
                    bits: bits,
                    groupSize: groupSize
                )
                try Task.checkCancellation()
                downloads[model.id]?.phase = .testing
                try await Self.verifyRuntime(staging, kind: model.kind, worker: worker)
                try Task.checkCancellation()
                downloads[model.id]?.phase = .verifying
                let assets = try await Task.detached {
                    try Self.buildLocalAssets(in: staging, repository: repoLabel)
                }.value
                guard !assets.isEmpty else {
                    throw PatterError(l("Quantization produced no model files.", "量化未生成任何模型文件。"))
                }
                if fs.fileExists(atPath: target.path) {
                    let old = try Self.lockDirectory(target)
                    defer { close(old) }
                    _ = try fs.replaceItemAt(target, withItemAt: staging)
                } else {
                    try fs.moveItem(at: staging, to: target)
                }
                let quantizedPreset = ModelPreset(
                    kind: model.kind,
                    name: "\(model.displayTitle) (\(bits)-bit MLX)",
                    revision: "local-\(bits)bit-\(model.revision.prefix(8))",
                    files: assets,
                    storage: sanitizedTarget,
                    family: model.familyKey,
                    familyName: model.displayTitle,
                    quantization: "\(bits)-bit",
                    repository: repoLabel,
                    license: model.license,
                    adapter: model.adapter,
                    architecture: model.architecture
                )
                let updated = presets.filter { $0.id != sanitizedTarget } + [quantizedPreset]
                try fs.createDirectory(at: directory, withIntermediateDirectories: true)
                try JSONEncoder().encode(updated.filter { $0.repository != nil })
                    .write(to: directory.appending(path: "imports.json"), options: .atomic)
                presets = updated
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        tasks[model.id] = task
        return task
    }

    private nonisolated static func runQuantizeProcess(
        worker: URL,
        kind: String,
        input: URL,
        output: URL,
        bits: Int,
        groupSize: Int
    ) async throws {
        let proc = Process()
        proc.executableURL = worker
        proc.arguments = ["--quantize", kind, input.path, output.path, String(bits), String(groupSize)]
        let stderrPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = stderrPipe
        try Task.checkCancellation()
        try proc.run()
        try await withTaskCancellationHandler {
            let errData = await Task.detached { () -> Data in
                let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                return data
            }.value
            try Task.checkCancellation()
            guard proc.terminationStatus == 0 else {
                let detail = String(data: errData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw PatterError(detail.isEmpty
                    ? l("Local MLX quantization failed.", "本地 MLX 量化失败。")
                    : detail)
            }
        } onCancel: { if proc.isRunning { proc.terminate() } }
    }

    private nonisolated static func buildLocalAssets(in directory: URL, repository: String) throws -> [ModelPreset.Asset] {
        let fs = FileManager.default
        let entries = try fs.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }
        var assets: [ModelPreset.Asset] = []
        for fileURL in entries {
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else { continue }
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            var hasher = SHA256()
            var size: Int64 = 0
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                try Task.checkCancellation()
                size += Int64(chunk.count)
                hasher.update(data: chunk)
            }
            let sha = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            let rel = fileURL.lastPathComponent
            let url = URL(string: "https://huggingface.co/\(repository)/resolve/main/\(rel)")
                ?? URL(fileURLWithPath: rel)
            assets.append(ModelPreset.Asset(url: url, path: rel, size: size, sha256: sha))
        }
        return assets
    }

    @discardableResult
    func download(_ model: ModelPreset, token: String = "") -> Task<Void, Never> {
        if let existing = tasks[model.id] { return existing }
        error = nil
        failures.removeValue(forKey: model.id)
        downloads[model.id] = ModelDownload(received: partials[model.id] ?? 0, total: model.size)
        let task = Task {
            let fs = FileManager.default
            let staging = partialFolder(model)
            var lock: Int32 = -1
            defer {
                if discard.remove(model.id) != nil, lock >= 0 { try? fs.removeItem(at: staging) }
                if lock >= 0 { close(lock) }
                downloads.removeValue(forKey: model.id)
                meters.removeValue(forKey: model.id)
                tasks.removeValue(forKey: model.id)
                refresh()
                applySwitches()
            }
            do {
                try fs.createDirectory(at: staging, withIntermediateDirectories: true)
                lock = try Self.lockDirectory(staging)
                let missing = model.files.reduce(Int64(0)) { total, asset in
                    let existing = staging.appending(path: asset.path)
                    if fs.fileExists(atPath: existing.path) || !reusableFiles(asset, for: model).isEmpty { return total }
                    let partial = staging.appending(path: "." + asset.digest + ".partial")
                    let bytes = (try? partial.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    return total + max(0, asset.size - Int64(bytes))
                }
                let space = try staging.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
                if let space, missing > space {
                    throw PatterError(l("There isn’t enough space for this model.", "剩余磁盘空间不足以安装此模型。"))
                }
                var finished: Int64 = 0
                for asset in model.files {
                    try Task.checkCancellation()
                    try await installAsset(asset, model: model, staging: staging, token: token, finished: finished)
                    finished += asset.size
                    // A resumed download already counts the part of a later file that is on disk.
                    downloads[model.id]?.received = max(finished, downloads[model.id]?.received ?? 0)
                }
                try Task.checkCancellation()
                let target = directory.appending(path: model.id)
                let adapterMarker = model.adapter
                    ?? (HubModels.isHYMT3(model) ? "hy-mt3"
                        : (HubModels.isHYMT(model) ? "hy-mt1.5-1.8b"
                            : (HubModels.isTranslateGemma(model) ? "translategemma" : nil)))
                if let adapterMarker {
                    try Data(adapterMarker.utf8).write(to: staging.appending(path: "patter-translation-adapter"), options: .atomic)
                }
                if model.repository != nil {
                    downloads[model.id]?.phase = .testing
                    try await Self.verifyRuntime(staging, kind: model.kind, worker: validationWorker)
                }
                try Task.checkCancellation()
                if fs.fileExists(atPath: target.path) {
                    guard installed.contains(model.id) else {
                        throw PatterError(l("Another installation already occupies this folder.", "此目录中已有其他模型。"))
                    }
                    let old = try Self.lockDirectory(target)
                    defer { close(old) }
                    _ = try fs.replaceItemAt(target, withItemAt: staging)
                } else { try fs.moveItem(at: staging, to: target) }
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                    failures[model.id] = error.localizedDescription
                }
            }
        }
        tasks[model.id] = task
        return task
    }

    /// Progress within one file, added to the files before it.
    private func report(_ bytes: Int64, of model: ModelPreset, finished: Int64) {
        guard var state = downloads[model.id], state.phase != .testing else { return }
        let now = Date(), received = finished + bytes
        if let last = meters[model.id], received >= last.bytes {
            if state.measure(received - last.bytes, after: now.timeIntervalSince(last.date)) { meters[model.id] = (now, received) }
        } else { meters[model.id] = (now, received) }
        state.phase = .downloading
        state.received = received
        downloads[model.id] = state
    }

    private func bytesOnDisk(_ model: ModelPreset) -> Int64 {
        let folder = partialFolder(model)
        return model.files.reduce(0) { total, asset in
            if FileManager.default.fileExists(atPath: folder.appending(path: asset.path).path) { return total + asset.size }
            return total + Self.fileSize(folder.appending(path: "." + asset.digest + ".partial"))
        }
    }

    private func partialFolder(_ model: ModelPreset) -> URL {
        let revision = SHA256.hash(data: Data(model.revision.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: ".download-" + model.id + "-" + revision)
    }

    private nonisolated static func lockDirectory(_ url: URL) throws -> Int32 {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        var locked = (flock(fd, LOCK_EX | LOCK_NB) == 0)
        if !locked, errno == EWOULDBLOCK, LocalInferencePool.shared.unloadIfIdle() {
            // Give the terminated idle worker a brief moment to close its `LOCK_SH` descriptors.
            for _ in 0..<25 where !locked {
                Thread.sleep(forTimeInterval: 0.01)
                locked = (flock(fd, LOCK_EX | LOCK_NB) == 0)
            }
        }
        var held = stat(), current = stat()
        guard locked, fstat(fd, &held) == 0,
              stat(url.path, &current) == 0, held.st_dev == current.st_dev, held.st_ino == current.st_ino else {
            close(fd)
            throw PatterError(l("This model is in use. Stop its session or download and try again.", "模型正在使用中。请停止相关会话或下载后重试。"))
        }
        return fd
    }

    private func reusableFiles(_ asset: ModelPreset.Asset, for model: ModelPreset) -> [URL] {
        var urls: [URL] = []
        for other in presets where other.id != model.id {
            for file in other.files where file.digest == asset.digest && file.size == asset.size {
                for folder in [directory.appending(path: other.id), partialFolder(other)] {
                    let path = folder.appending(path: file.path)
                    if FileManager.default.fileExists(atPath: path.path) { urls.append(path) }
                }
            }
        }
        return urls
    }

    private static func check(_ url: URL, _ asset: ModelPreset.Asset) async throws {
        let verification = Task.detached { try Self.verify(url, asset: asset) }
        try await withTaskCancellationHandler { try await verification.value } onCancel: { verification.cancel() }
    }

    private func installAsset(_ asset: ModelPreset.Asset, model: ModelPreset, staging: URL, token: String, finished: Int64) async throws {
        let fs = FileManager.default
        let target = staging.appending(path: asset.path)
        try fs.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fs.fileExists(atPath: target.path) {
            do { try await Self.check(target, asset); return }
            catch { try Task.checkCancellation(); try fs.removeItem(at: target) }
        }
        while transferring.contains(asset.digest) { try await Task.sleep(for: .milliseconds(150)) }
        transferring.insert(asset.digest)
        defer { transferring.remove(asset.digest) }
        for url in reusableFiles(asset, for: model) {
            guard (try? fs.linkItem(at: url, to: target)) != nil else { continue }
            do { try await Self.check(target, asset); return }
            catch { try Task.checkCancellation(); try fs.removeItem(at: target) }
        }
        let partial = staging.appending(path: "." + asset.digest + ".partial")
        if let fetch {
            let (temp, response) = try await fetch(asset.url)
            defer { try? fs.removeItem(at: temp) }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw PatterError(l("Download failed", "下载失败") + " · " + asset.path)
            }
            try await Self.check(temp, asset)
            try fs.moveItem(at: temp, to: target)
        } else {
            try await ModelTransfer.retrieve(asset, at: partial, token: token) { [weak self] bytes in
                Task { @MainActor in
                    // A report can arrive after its file is done.
                    guard let self, self.tasks[model.id] != nil, self.downloads[model.id]?.received ?? 0 < finished + asset.size else { return }
                    self.report(bytes, of: model, finished: finished)
                }
            }
            // The next file isn't measured against the time this check takes.
            meters.removeValue(forKey: model.id)
            if asset.size > 100_000_000 { downloads[model.id]?.phase = .verifying }
            do { try await Self.check(partial, asset) }
            catch { try Task.checkCancellation(); try? fs.removeItem(at: partial); throw error }
            try fs.moveItem(at: partial, to: target)
        }
    }

    private nonisolated static func verifyRuntime(_ url: URL, kind: String, worker: URL) async throws {
        let check = Process()
        check.executableURL = worker
        check.arguments = ["--validate", kind, url.path]
        check.standardOutput = FileHandle.nullDevice
        check.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try check.run()
        try await withTaskCancellationHandler {
            await Task.detached { check.waitUntilExit() }.value
            try Task.checkCancellation()
            guard check.terminationStatus == 0 else {
                throw PatterError(l("The local engine could not load these weights and tokenizer.", "本地推理引擎无法载入此权重或分词器。"))
            }
        } onCancel: { if check.isRunning { check.terminate() } }
    }

    nonisolated private static func verify(_ url: URL, asset: ModelPreset.Asset) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        var blobHash = Insecure.SHA1()
        if asset.gitBlobSHA1 != nil { blobHash.update(data: Data("blob \(asset.size)\0".utf8)) }
        var size: Int64 = 0
        while let data = try file.read(upToCount: 1 << 20), !data.isEmpty {
            try Task.checkCancellation()
            size += Int64(data.count)
            if asset.gitBlobSHA1 != nil { blobHash.update(data: data) } else { hash.update(data: data) }
        }
        let bytes = asset.gitBlobSHA1 == nil ? Array(hash.finalize()) : Array(blobHash.finalize())
        let digest = bytes.map { String(format: "%02x", $0) }.joined()
        guard size == asset.size, digest == (asset.gitBlobSHA1 ?? asset.sha256) else {
            throw PatterError(l("File verification failed", "模型文件校验失败") + " · " + asset.path)
        }
    }

    func forget(_ model: ModelPreset) {
        guard model.repository != nil, !installed.contains(model.id), tasks[model.id] == nil else { return }
        do {
            let remaining = presets.filter { $0.id != model.id }
            try JSONEncoder().encode(remaining.filter { $0.repository != nil }).write(to: directory.appending(path: "imports.json"), options: .atomic)
            presets = remaining
        } catch { self.error = error.localizedDescription }
    }

    func dismissFailure(_ id: String) {
        if error == failures[id] { error = nil }
        failures.removeValue(forKey: id)
    }

    func pause(_ id: String) { tasks[id]?.cancel() }
    func cancel(_ id: String) {
        switching = switching.filter { $0.value != id }
        dismissFailure(id)
        if let task = tasks[id] { discard.insert(id); task.cancel(); return }
        guard let model = presets.first(where: { $0.id == id }) else { return }
        let folder = partialFolder(model)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        do {
            let lock = try Self.lockDirectory(folder)
            defer { close(lock) }
            try FileManager.default.removeItem(at: folder)
            refresh()
        } catch { self.error = error.localizedDescription }
    }
    func remove(_ kind: String) {
        guard tasks[kind] == nil, installed.contains(kind), let model = presets.first(where: { $0.id == kind }) else { return }
        error = nil
        do {
            let folder = directory.appending(path: kind)
            let lock = try Self.lockDirectory(folder)
            defer { close(lock) }
            try FileManager.default.removeItem(at: folder)
            if selection[model.kind] == kind {
                var choices = selection
                choices.removeValue(forKey: model.kind)
                saveSelection(choices)
            }
            refresh()
        } catch { self.error = error.localizedDescription }
    }

    /// Removes a list of unused installed models, obsolete folders, or stale download staging folders.
    /// Uses the same per-folder exclusive lock as `remove(_:)` so actively loaded weights are never deleted.
    func removeReclaimable(_ items: [ReclaimableModel]) {
        guard !items.isEmpty else { return }
        error = nil
        var choices = selection
        var selectionChanged = false
        var firstError: String?
        let fm = FileManager.default

        for item in items {
            let folder = directory.appending(path: item.id)
            guard fm.fileExists(atPath: folder.path) else { continue }
            if case .unusedInstalled(let presetID, _) = item.kind, tasks[presetID] != nil {
                continue
            }
            do {
                let lock = try Self.lockDirectory(folder)
                defer { close(lock) }
                try fm.removeItem(at: folder)
                for (kind, savedID) in choices where savedID == item.id {
                    choices.removeValue(forKey: kind)
                    selectionChanged = true
                }
            } catch {
                if firstError == nil { firstError = error.localizedDescription }
            }
        }
        if selectionChanged {
            saveSelection(choices)
        } else {
            refresh()
        }
        if let firstError { self.error = firstError }
    }

    func removeUnusedModels() {
        removeReclaimable(reclaimable)
    }
}

extension ModelLibrary {
    /// Fixed states for InterfacePreview, which draws the page without downloading anything.
    func showForPreview(installed: Set<String>, selection: [String: String], downloads: [String: ModelDownload] = [:],
                        partials: [String: Int64] = [:], failures: [String: String] = [:], switching: [String: String] = [:]) {
        (self.installed, self.selection, self.downloads, self.partials) = (installed, selection, downloads, partials)
        (self.failures, self.switching, paused) = (failures, switching, Set(partials.keys))
        ready = Set(presets.filter { installed.contains($0.id) && isSelected($0) }.map(\.kind))
    }
}
