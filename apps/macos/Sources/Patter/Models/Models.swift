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
    var repository: String? = nil
    var license: String? = nil
    var adapter: String? = nil
    var id: String { storage ?? kind }
    var size: Int64 { files.reduce(0) { $0 + $1.size } }
    var hubRepository: String? {
        if let repository { return repository }
        guard let url = files.first?.url, url.host == "huggingface.co" else { return nil }
        let path = url.pathComponents
        guard path.count >= 5, path[3] == "resolve" else { return nil }
        return path[1] + "/" + path[2]
    }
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
    @Published private(set) var downloads: [String: String] = [:]
    @Published private(set) var paused = Set<String>()
    @Published private(set) var freeSpace: Int64?
    @Published var error: String?
    private var tasks: [String: Task<Void, Never>] = [:]
    private var discard = Set<String>()
    private var transferring = Set<String>()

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
        return values.filter { ["asr", "mt", "diarization", "separation", "separation3", "voiceprint", "vad"].contains($0.key) &&
            $0.value.range(of: "^[A-Za-z0-9_-]{1,100}$", options: .regularExpression) != nil }
    }

    nonisolated static func selectedURL(for kind: String, in root: URL = ModelLibrary.root) -> URL {
        if let saved = savedSelection(in: root)[kind] {
            return root.appending(path: saved, directoryHint: .isDirectory)
        }
        if kind == "mt" {
            let preferred = root.appending(path: "hy-mt3-18b-4bit", directoryHint: .isDirectory)
            if FileManager.default.fileExists(atPath: preferred.appending(path: "model.safetensors").path) {
                return preferred
            }
        }
        return root.appending(path: kind, directoryHint: .isDirectory)
    }

    nonisolated static func selectedDiarizer(in root: URL = ModelLibrary.root) -> URL? {
        savedSelection(in: root)["diarization"].map { root.appending(path: $0, directoryHint: .isDirectory) }
    }

    nonisolated static func selectedVAD(in root: URL = ModelLibrary.root) -> URL? {
        savedSelection(in: root)["vad"].map { root.appending(path: $0, directoryHint: .isDirectory) }
    }

    nonisolated static func selectedSeparator(in root: URL = ModelLibrary.root) -> URL? {
        savedSelection(in: root)["separation"].map { root.appending(path: $0, directoryHint: .isDirectory) }
    }

    nonisolated static func selectedSeparator3(in root: URL = ModelLibrary.root) -> URL? {
        savedSelection(in: root)["separation3"].map { root.appending(path: $0, directoryHint: .isDirectory) }
    }

    nonisolated static func selectedVoiceprint(in root: URL = ModelLibrary.root) -> URL? {
        savedSelection(in: root)["voiceprint"].map { root.appending(path: $0, directoryHint: .isDirectory) }
    }

    /// Selects a lightweight draft translator (`hy-mt3-18b-4bit`) alongside a heavy flagship MT
    /// (e.g. `hy-mt3-7b-4bit`) on >= 24 GB Macs so live drafts stream ~10 ms TTFT translations
    /// while finals refine seamlessly with the flagship model.
    nonisolated static func selectedDraftMT(in root: URL = ModelLibrary.root, primaryMT: URL? = nil) -> URL? {
        guard ProcessInfo.processInfo.physicalMemory >= 24 * 1024 * 1024 * 1024 else { return nil }
        let primary = (primaryMT ?? selectedURL(for: "mt", in: root)).standardizedFileURL
        let candidate = root.appending(path: "hy-mt3-18b-4bit", directoryHint: .isDirectory).standardizedFileURL
        guard candidate != primary,
              FileManager.default.fileExists(atPath: candidate.appending(path: "model.safetensors").path) else {
            return nil
        }
        return candidate
    }

    func refresh() {
        selection = Self.savedSelection(in: directory)
        let existingDirectory = FileManager.default.fileExists(atPath: directory.path) ? directory : FileManager.default.homeDirectoryForCurrentUser
        freeSpace = (try? existingDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        paused = Set(presets.filter { tasks[$0.id] == nil && FileManager.default.fileExists(atPath: partialFolder($0).path) }.map(\.id))
        installed = Set(presets.filter { model in
            !model.files.isEmpty && model.files.allSatisfy { asset in
                let url = directory.appending(path: model.id).appending(path: asset.path)
                return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int(exactly: asset.size)
            }
        }.map(\.id))
        ready = Set(presets.filter { installed.contains($0.id) && isSelected($0) }.map(\.kind))
    }

    func isSelected(_ model: ModelPreset) -> Bool {
        if let chosen = selection[model.kind] { return chosen == model.id }
        if model.kind == "mt", installed.contains("hy-mt3-18b-4bit") { return model.id == "hy-mt3-18b-4bit" }
        return model.kind == model.id && ["asr", "mt"].contains(model.kind)
    }

    func select(_ model: ModelPreset) {
        guard installed.contains(model.id) else { return }
        var choices = selection
        choices[model.kind] = model.id
        saveSelection(choices)
    }

    func disableOptionalModel(_ kind: String) {
        guard ["vad", "diarization", "separation", "separation3", "voiceprint"].contains(kind) else { return }
        var choices = selection
        choices.removeValue(forKey: kind)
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

    @discardableResult
    func download(_ model: ModelPreset, token: String = "") -> Task<Void, Never> {
        if let existing = tasks[model.id] { return existing }
        error = nil
        downloads[model.id] = model.name
        let task = Task {
            let fs = FileManager.default
            let staging = partialFolder(model)
            var lock: Int32 = -1
            defer {
                if discard.remove(model.id) != nil, lock >= 0 { try? fs.removeItem(at: staging) }
                if lock >= 0 { close(lock) }
                downloads.removeValue(forKey: model.id)
                tasks.removeValue(forKey: model.id)
                refresh()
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
                for asset in model.files {
                    try Task.checkCancellation()
                    downloads[model.id] = asset.path
                    try await installAsset(asset, model: model, staging: staging, token: token)
                }
                try Task.checkCancellation()
                let target = directory.appending(path: model.id)
                let adapterMarker = model.adapter ?? (HubModels.isHYMT3(model) ? "hy-mt3" : (HubModels.isHYMT(model) ? "hy-mt1.5-1.8b" : nil))
                if let adapterMarker {
                    try Data(adapterMarker.utf8).write(to: staging.appending(path: "patter-translation-adapter"), options: .atomic)
                }
                if model.repository != nil {
                    downloads[model.id] = l("Checking local inference…", "正在验证本地推理…")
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
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        tasks[model.id] = task
        return task
    }

    private func partialFolder(_ model: ModelPreset) -> URL {
        let revision = SHA256.hash(data: Data(model.revision.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: ".download-" + model.id + "-" + revision)
    }

    private nonisolated static func lockDirectory(_ url: URL) throws -> Int32 {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        var held = stat(), current = stat()
        guard flock(fd, LOCK_EX | LOCK_NB) == 0, fstat(fd, &held) == 0,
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

    private func installAsset(_ asset: ModelPreset.Asset, model: ModelPreset, staging: URL, token: String) async throws {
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
                    guard let self, self.tasks[model.id] != nil else { return }
                    self.downloads[model.id] = asset.path + " · " + String(Int(100 * Double(bytes) / Double(max(1, asset.size)))) + "%"
                }
            }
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

    func pause(_ id: String) { tasks[id]?.cancel() }
    func cancel(_ id: String) {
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
}
