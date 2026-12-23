import CryptoKit
import Foundation

final class HubAuthorization: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct ActiveFetch {
        let limit: Int
        var buffer = Data()
        var failure: Error?
        let continuation: CheckedContinuation<Data, Error>
    }
    private let token: String
    private let lock = NSLock()
    private var loads: [Int: ActiveFetch] = [:]
    private var cancelledTasks = Set<Int>()
    init(_ token: String) { self.token = token.trimmingCharacters(in: .whitespacesAndNewlines) }

    func load(_ url: URL, in session: URLSession, limit: Int) async throws -> Data {
        let task = session.dataTask(with: authorize(URLRequest(url: url)))
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let shouldResume = lock.withLock { () -> Bool in
                    if cancelledTasks.remove(task.taskIdentifier) != nil || Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return false
                    }
                    loads[task.taskIdentifier] = ActiveFetch(limit: limit, continuation: continuation)
                    return true
                }
                if shouldResume { task.resume() } else { task.cancel() }
            }
        } onCancel: {
            lock.withLock {
                if loads[task.taskIdentifier] == nil {
                    cancelledTasks.insert(task.taskIdentifier)
                }
            }
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let allowed: Bool = lock.withLock {
            guard var entry = loads[dataTask.taskIdentifier] else { return false }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                entry.failure = PatterError(l("The Hugging Face repository is unavailable or requires authentication.", "无法访问该 Hugging Face 仓库，或仓库需要登录。"))
                loads[dataTask.taskIdentifier] = entry
                return false
            }
            if response.expectedContentLength > Int64(entry.limit) {
                entry.failure = PatterError(l("Model metadata is too large.", "模型元数据过大。"))
                loads[dataTask.taskIdentifier] = entry
                return false
            }
            if response.expectedContentLength > 0 {
                entry.buffer.reserveCapacity(Int(response.expectedContentLength))
                loads[dataTask.taskIdentifier] = entry
            }
            return true
        }
        completionHandler(allowed ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceeded: Bool = lock.withLock {
            guard var entry = loads[dataTask.taskIdentifier], entry.failure == nil else { return false }
            guard entry.buffer.count + data.count <= entry.limit else {
                entry.failure = PatterError(l("Model metadata is too large.", "模型元数据过大。"))
                loads[dataTask.taskIdentifier] = entry
                return true
            }
            entry.buffer.append(data)
            loads[dataTask.taskIdentifier] = entry
            return false
        }
        if exceeded { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let entry = lock.withLock({ loads.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let failure = entry.failure {
            entry.continuation.resume(throwing: failure)
        } else if let error {
            entry.continuation.resume(throwing: error)
        } else {
            entry.continuation.resume(returning: entry.buffer)
        }
    }

    func authorize(_ incoming: URLRequest) -> URLRequest {
        var request = incoming
        let url = request.url
        let permitted = url?.scheme == "https" && url?.host?.lowercased() == "huggingface.co" &&
            (url?.port == nil || url?.port == 443) && url?.user == nil && url?.password == nil
        let value = permitted && !token.isEmpty && !token.contains(where: \.isWhitespace) ? "Bearer " + token : nil
        request.setValue(value, forHTTPHeaderField: "Authorization")
        return request
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme == "https" ? authorize(request) : nil)
    }
}

enum HubModels {
    // The conversion has no license tag. Its base model has a separate upstream license.
    static let hyMTRepository = "mlx-community/HY-MT1.5-1.8B-4bit"
    static let hyMTRevision = "f6911967a04cfbeb2246a164fe1af5da2cc093ad"
    static let hyMTLicense = URL(string: "https://huggingface.co/tencent/HY-MT1.5-1.8B/blob/dbad03788f49709801014c95d481a514c272ca52/License.txt")!
    static var hyMTTerms: String {
        l("The Tencent HY Community License excludes the European Union, United Kingdom and South Korea.",
          "腾讯 HY 社区许可的授权地域不含欧盟、英国和韩国。")
    }
    static var hyMTLanguageNote: String {
        l("For Danish, Finnish, Greek, Hungarian, Romanian or Swedish, choose another translation model.",
          "翻译为丹麦语、芬兰语、希腊语、匈牙利语、罗马尼亚语或瑞典语时，请选择其他翻译模型。")
    }
    static func isHYMT(_ model: ModelPreset) -> Bool {
        model.hubRepository == hyMTRepository && model.revision == hyMTRevision
    }
    static let gemmaTermsURL = URL(string: "https://ai.google.dev/gemma/terms")!
    static func isHYMT3(_ model: ModelPreset) -> Bool {
        if model.adapter == "hy-mt3" { return true }
        guard model.kind == "mt", let repo = model.hubRepository?.lowercased() else { return false }
        return repo.contains("hy-mt3") || repo.contains("hymt3")
    }
    static func isTranslateGemma(_ model: ModelPreset) -> Bool {
        if model.adapter == "translategemma" { return true }
        guard model.kind == "mt", let repo = model.hubRepository?.lowercased() else { return false }
        return repo.contains("translategemma")
    }

    struct Metadata: Decodable {
        let sha: String
        let siblings: [File]
        var tags: [String]? = nil
        struct File: Decodable {
            let rfilename: String
            let size: Int64?
            let blobId: String?
            let lfs: LFS?
            struct LFS: Decodable { let sha256: String? }
        }
    }

    static func repositoryID(_ value: String) throws -> String {
        var input = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if input.hasPrefix("https://huggingface.co/") {
            input = String(input.dropFirst("https://huggingface.co/".count))
            if input.hasSuffix("/") { input.removeLast() }
        }
        guard input.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,95}/[A-Za-z0-9][A-Za-z0-9._-]{0,95}$"#, options: .regularExpression) != nil,
              !input.contains(".."), !input.contains("--"), !input.hasSuffix(".git") else {
            throw PatterError(l("Enter a Hugging Face repository as owner/model.", "请输入 Hugging Face 仓库名，格式为 owner/model。"))
        }
        return input
    }

    static func inspect(_ input: String, token: String = "",
                        worker: URL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/patter-mlx-worker")) async throws -> ModelPreset {
        let (repo, revision) = try reference(input)
        var endpoint = "https://huggingface.co/api/models/" + repo
        if let revision {
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
            guard let encoded = revision.addingPercentEncoding(withAllowedCharacters: allowed) else { throw PatterError(l("Invalid revision.", "版本标识无效。")) }
            endpoint += "/revision/" + encoded
        }
        let access = HubAuthorization(token)
        let data = try await fetch(URL(string: endpoint + "?blobs=true")!, limit: 4_000_000, access: access)
        let metadata = try JSONDecoder().decode(Metadata.self, from: data)
        guard metadata.sha.range(of: #"^[0-9a-f]{40}$"#, options: .regularExpression) != nil,
              let config = metadata.siblings.first(where: { $0.rfilename == "config.json" }),
              let size = config.size, size > 0, size <= 1_000_000 else {
            throw PatterError(l("This repository has no supported model configuration.", "此仓库缺少支持的模型配置。"))
        }
        let base = URL(string: "https://huggingface.co/\(repo)/resolve/\(metadata.sha)/")!
        let configData = try await fetch(base.appending(path: "config.json"), limit: 1_000_000, access: access)
        return try await Task.detached(priority: .userInitiated) {
            try manifest(repo: repo, metadata: metadata, config: configData, base: base) {
                try registeredTextModel($0, worker: worker)
            }
        }.value
    }

    static func reference(_ value: String) throws -> (String, String?) {
        let input = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let separator = input.hasPrefix("https://huggingface.co/") ? "/tree/" : "@"
        guard let split = input.range(of: separator) else { return (try repositoryID(input), nil) }
        let repo = try repositoryID(String(input[..<split.lowerBound]))
        let revision = String(input[split.upperBound...]).removingPercentEncoding ?? ""
        guard !revision.isEmpty, revision.count <= 180,
              revision.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9._/-]*$"#, options: .regularExpression) != nil,
              !revision.contains(".."), !revision.hasSuffix("/"), !revision.contains("//") else {
            throw PatterError(l("Enter a branch, tag or commit.", "请输入分支、标签或提交版本。"))
        }
        return (repo, revision)
    }

    private static func fetch(_ url: URL, limit: Int, access: HubAuthorization) async throws -> Data {
        let session = URLSession(configuration: .ephemeral, delegate: access, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await access.load(url, in: session, limit: limit)
    }

    /// Ask the same registry used for loading, without instantiating weights or a GPU graph.
    static func registeredTextModel(_ config: Data, worker: URL) throws -> Bool {
        let child = Process(), input = Pipe()
        child.executableURL = worker
        child.arguments = ["--supports-text-config"]
        child.standardInput = input
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        do {
            try input.fileHandleForWriting.write(contentsOf: config)
            try input.fileHandleForWriting.close()
        } catch {
            try? input.fileHandleForWriting.close()
            throw error
        }
        child.waitUntilExit()
        if child.terminationReason == .exit {
            if child.terminationStatus == 0 { return true }
            if child.terminationStatus == 3 { return false }
        }
        throw PatterError(l("Could not check this architecture with the local runtime.", "无法用本机推理组件检查此架构。"))
    }

    static func manifest(repo: String, metadata: Metadata, config: Data, base: URL,
                         registeredText: (Data) throws -> Bool = { _ in false }) throws -> ModelPreset {
        guard let json = try JSONSerialization.jsonObject(with: config) as? [String: Any],
              let architecture = json["model_type"] as? String else {
            throw PatterError(l("Missing model architecture.", "缺少模型架构。"))
        }
        let kind: String
        switch architecture {
        case "cohere_asr_v2", "qwen3_asr", "voxtral_realtime", "vibevoice", "vibevoice_asr": kind = "asr"
        case "sortformer": kind = "diarization"
        case "silero_vad": kind = "vad"
        case "wespeaker-resnet34-lm", "wespeaker", "campplus": kind = "voiceprint"
        case "hunyuan_v1_dense", "qwen2", "qwen3", "llama", "mistral", "gemma", "gemma2", "gemma3", "gemma3_text", "gemma3n": kind = "mt"
        default:
            guard try registeredText(config) else {
                throw PatterError(l("Unsupported architecture", "暂不支持此架构") + " · " + architecture)
            }
            kind = "mt"
        }
        if kind == "mt", let declared = json["architectures"] as? [String],
           declared.contains(where: { $0.contains("ForRanking") || $0.contains("ForSequenceClassification") || $0.contains("ForTokenClassification") }) {
            throw PatterError(l("This checkpoint scores text and cannot generate translations.", "该模型用于文本评分，无法生成译文。"))
        }
        if let quant = json["quantization_config"] as? [String: Any], quant["quant_method"] != nil,
           json["quantization"] == nil {
            throw PatterError(l("This weight quantization is unsupported. Choose an MLX conversion.", "不支持此权重量化格式，请选择 MLX 转换版本。"))
        }
        let names = Set(metadata.siblings.map(\.rfilename))
        let weights = names.filter { $0.range(of: #"^model(?:-[0-9]{5}-of-[0-9]{5})?\.safetensors$"#, options: .regularExpression) != nil }
        let validWeights: Bool
        if weights == ["model.safetensors"] {
            validWeights = true
        } else {
            let total = weights.count
            let expected = Set((0..<total).map { String(format: "model-%05d-of-%05d.safetensors", $0 + 1, total) })
            validWeights = total > 0 && weights == expected && names.contains("model.safetensors.index.json")
        }
        guard validWeights else { throw PatterError(l("Missing or incomplete safetensors weights.", "缺少 safetensors 权重或分片不完整。")) }
        if ["asr", "mt"].contains(kind) {
            if architecture == "voxtral_realtime" {
                guard names.contains("tekken.json") else {
                    throw PatterError(l("A compatible tokenizer is missing.", "缺少兼容的分词器。"))
                }
            } else {
                let tokenizer = names.contains("tokenizer.json") || (kind == "asr" && architecture != "cohere_asr_v2" && names.isSuperset(of: ["merges.txt", "vocab.json"]))
                guard tokenizer, names.contains("tokenizer_config.json") else {
                    throw PatterError(l("A compatible tokenizer is missing.", "缺少兼容的分词器。"))
                }
            }
        }
        var allowed: Set<String> = ["config.json", "model.safetensors.index.json"]
        if ["asr", "mt"].contains(kind) {
            allowed.formUnion(["tokenizer.json", "tokenizer_config.json", "preprocessor_config.json", "generation_config.json",
                               "merges.txt", "vocab.json", "added_tokens.json", "special_tokens_map.json", "chat_template.jinja", "chat_template.json",
                               "tekken.json"])
        }
        if architecture == "cohere_asr_v2" { allowed.insert("processor_config.json") }
        let files = try metadata.siblings.filter { weights.contains($0.rfilename) || allowed.contains($0.rfilename) }.map { file -> ModelPreset.Asset in
            guard let size = file.size, size > 0, size <= 512_000_000_000 else {
                throw PatterError(l("Invalid model file size.", "模型文件大小无效。"))
            }
            let sha = file.lfs?.sha256
            let git = sha == nil ? file.blobId : nil
            guard sha?.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil ||
                    git?.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil else {
                throw PatterError(l("Missing file integrity metadata.", "缺少文件校验信息。"))
            }
            return ModelPreset.Asset(url: base.appending(path: file.rfilename), path: file.rfilename, size: size,
                                     sha256: sha ?? "", gitBlobSHA1: git)
        }
        let id = SHA256.hash(data: Data((repo + "@" + metadata.sha).utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        let license = repo == hyMTRepository && metadata.sha == hyMTRevision ? "Tencent HY Community License Agreement" : metadata.tags?.filter { $0.hasPrefix("license:") }.map { String($0.dropFirst(8)) }.joined(separator: ", ")
        let adapter = repo.lowercased().contains("translategemma") ? "translategemma" : nil
        return ModelPreset(kind: kind, name: String(repo.split(separator: "/").last!), revision: metadata.sha,
                           files: files, storage: "hub-" + id, repository: repo, license: license, adapter: adapter, architecture: architecture)
    }
}
