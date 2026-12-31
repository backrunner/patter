import Foundation
import Observation
import PatterWorker

/// All files and hashes are pinned in the application, including folder imports.
/// Incomplete downloads remain outside the active model directory.
@MainActor @Observable final class ModelLibrary {
    nonisolated static let mt = "hy-mt3-18b-4bit"
    let presets: [ModelPreset]
    let root: URL
    private(set) var installed: Set<String> = []
    private(set) var progress: [String: Double] = [:]
    private(set) var failures: [String: String] = [:]
    private(set) var paused: Set<String> = []
    private(set) var catalogError: String?
    @ObservationIgnored private var tasks = [String: Task<Void, Never>]()

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Models")) {
        root = directory
        do {
            let all = try ["models", "mobile-models"].flatMap { name -> [ModelPreset] in
                guard let url = Bundle.main.url(forResource: name, withExtension: "json") else {
                    throw CocoaError(.fileNoSuchFile)
                }
                return try JSONDecoder().decode([ModelPreset].self, from: Data(contentsOf: url))
            }
            let ids = [Self.mt, "asr", "whisper-base", "sensevoice-small", "ppocr-v6-small"]
            let available = ids.compactMap { id in all.first { $0.id == id } }
            guard available.count == ids.count else { throw CocoaError(.fileReadCorruptFile) }
            presets = available
        } catch {
            presets = []
            catalogError = error.localizedDescription
        }
        refresh()
    }

    func refresh() {
        installed = Set(presets.filter { model in
            let folder = root.appending(path: model.id)
            guard let version = try? String(contentsOf: folder.appending(path: ".revision"), encoding: .utf8),
                  version == model.revision else { return false }
            return model.files.allSatisfy { file in
                let url = folder.appending(path: file.path)
                let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                return Int64(size ?? -1) == file.size
            }
        }.map(\.id))
        paused = Set(presets.filter { tasks[$0.id] == nil && FileManager.default.fileExists(atPath: stage($0).path) }.map(\.id))
    }

    func location(_ id: String) throws -> URL {
        guard installed.contains(id) else {
            let name = presets.first(where: { $0.id == id })?.name ?? id
            throw PatterError(l("Download \(name) in Offline Models.", "请先在「离线模型」下载 \(name)。"))
        }
        return root.appending(path: id)
    }

    private func stage(_ preset: ModelPreset) -> URL { root.appending(path: ".partial-" + preset.id) }
    func pause(_ id: String) { tasks[id]?.cancel() }

    func install(_ model: ModelPreset, folder: URL? = nil) {
        guard tasks[model.id] == nil else { return }
        failures[model.id] = nil
        progress[model.id] = 0
        let staging = stage(model)
        let final = root.appending(path: model.id)
        tasks[model.id] = Task {
            defer {
                progress[model.id] = nil
                tasks[model.id] = nil
                refresh()
            }
            do {
                let access = folder?.startAccessingSecurityScopedResource() ?? false
                defer { if access { folder?.stopAccessingSecurityScopedResource() } }
                try await Self.fetch(model, folder: folder, staging: staging) { fraction in
                    Task { @MainActor in
                        guard self.tasks[model.id] != nil else { return }
                        self.progress[model.id] = fraction
                    }
                }
                try Task.checkCancellation()
                await Self.unload(model.id, at: final)
                try Task.checkCancellation()
                if FileManager.default.fileExists(atPath: final.path) {
                    _ = try FileManager.default.replaceItemAt(final, withItemAt: staging)
                } else {
                    try FileManager.default.moveItem(at: staging, to: final)
                }
            } catch {
                if !Task.isCancelled { failures[model.id] = error.localizedDescription }
            }
        }
    }

    func remove(_ model: ModelPreset) async {
        guard tasks[model.id] == nil else { return }
        let location = root.appending(path: model.id)
        failures[model.id] = nil
        await Self.unload(model.id, at: location)
        do {
            for url in [location, stage(model)] where FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        } catch { failures[model.id] = error.localizedDescription }
        refresh()
    }

    private nonisolated static func unload(_ id: String, at url: URL) async {
        if id == "asr" || id == mt {
            await EmbeddedInference.shared.unload()
        } else {
            PatterModelsBridge.unloadModel(id, rootPath: url.path)
        }
    }

    private nonisolated static func fetch(_ model: ModelPreset, folder: URL?, staging: URL,
                                          report: @escaping @Sendable (Double) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        var root = staging.deletingLastPathComponent()
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        var completed: Int64 = 0
        for asset in model.files {
            try Task.checkCancellation()
            let destination = staging.appending(path: asset.path)
            let bundled = asset.url.absoluteString == "patter-bundle://models/" + model.id + "/" + asset.path
            guard bundled || (asset.url.scheme == "https" && asset.url.host == "huggingface.co"),
                  destination.deletingLastPathComponent().standardizedFileURL.path == staging.standardizedFileURL.path else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let previous = completed
            if bundled || folder != nil {
                let source: URL
                if bundled {
                    guard let root = Bundle.main.resourceURL else { throw CocoaError(.fileNoSuchFile) }
                    source = root.appending(path: "ModelFiles").appending(path: model.id).appending(path: asset.path)
                } else if let folder {
                    source = folder.appending(path: asset.path)
                } else { throw CocoaError(.fileNoSuchFile) }
                let metadata = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                guard metadata.isRegularFile == true, metadata.isSymbolicLink != true,
                      Int64(metadata.fileSize ?? -1) == asset.size else { throw CocoaError(.fileReadCorruptFile) }
                if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                try fm.copyItem(at: source, to: destination)
            } else {
                try await ModelTransfer.retrieve(asset, at: destination) { bytes in
                    report(Double(previous + bytes) / Double(model.size))
                }
            }
            do { try ModelTransfer.verify(destination, asset: asset) }
            catch {
                if !Task.isCancelled { try? fm.removeItem(at: destination) }
                throw error
            }
            completed += asset.size
            report(Double(completed) / Double(model.size))
        }
        if let adapter = model.adapter {
            try Data(adapter.utf8).write(to: staging.appending(path: "patter-translation-adapter"), options: .atomic)
        }
        if model.id != mt && model.id != "asr" {
            defer { PatterModelsBridge.unloadModel(model.id, rootPath: staging.path) }
            try PatterModelsBridge.validateModel(model.id, rootPath: staging.path)
        }
        try model.revision.write(to: staging.appending(path: ".revision"), atomically: true, encoding: .utf8)
    }
}

enum LocalModels {
    static func infer(_ input: LocalInferenceInput, asr: URL? = nil, mt: URL? = nil) async throws -> InferenceResult {
        #if targetEnvironment(simulator)
        throw PatterError(l("Use an iPhone or iPad for MLX inference.", "请在 iPhone 或 iPad 真机上使用 MLX 推理。"))
        #else
        var input = input
        input.id = UUID().uuidString
        let reply: Data
        do {
            reply = try await EmbeddedInference.shared.perform(JSONEncoder().encode(input), transcription: asr, translation: mt)
        } catch EmbeddedInference.Failure.insufficientMemory {
            throw PatterError(l("Not enough free memory for this model. Try a smaller engine or a paired Mac.",
                                "可用内存不足，请选择较小的模型或配对 Mac。"))
        }
        try Task.checkCancellation()
        let result = try JSONDecoder().decode(InferenceResult.self, from: reply)
        if let error = result.error ?? result.translationError { throw PatterError(error) }
        return result
        #endif
    }

    static func transcribe(_ samples: [Float], engine: SpeechEngine, directory: URL,
                           language: Language, scope: String, draft: Bool, mt: URL?) async throws -> String {
        if engine == .mlx {
            let request = LocalInferenceInput(pcm16Base64: InferencePCM.encode(samples).base64EncodedString(),
                                              sourceID: scope, cacheScope: scope, isDraft: draft, streamPartials: false)
            return try await infer(request, asr: directory, mt: mt).text ?? ""
        }
        guard let id = engine.modelID else { throw CocoaError(.fileReadUnknown) }
        let pcm = samples.withUnsafeBytes { Data($0) }
        let code = language.script == nil ? language.code : "zh"
        return try PatterModelsBridge.transcribeFloat32PCM(pcm, sampleRate: 16000, modelId: id,
                                                          rootPath: directory.path, language: code,
                                                          task: "transcribe", useITN: true)
    }
}
