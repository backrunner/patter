import Foundation
import CryptoKit
import Security
import PatterLanguageKit

struct RemoteProfile: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var baseURL: URL
    var asrModel = "patter-asr"
    var mtModel = "patter-mt"
    var pin: String?

    static func address(_ input: String) throws -> URL {
        guard var parts = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              parts.scheme == "https" || (parts.scheme == "http" && ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host.lowercased())) else {
            throw PatterError(l("Enter an HTTPS address. Localhost also accepts HTTP.", "请输入 HTTPS 地址。本机回环地址也支持 HTTP。"))
        }
        parts.path = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        parts.path = parts.path.isEmpty ? "/v1" : "/" + parts.path
        guard let url = parts.url else { throw PatterError(l("Invalid endpoint address.", "无效的端点地址。")) }
        return url
    }
}

enum RemoteCredentials {
    private static func query(_ id: UUID) -> [String:Any] {
        [kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:"app.patter.mac.inference",
         kSecAttrAccount as String:id.uuidString]
    }
    static func read(_ id: UUID) throws -> String {
        var q = query(id)
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
            throw PatterError(l("Could not read the endpoint credential from Keychain.", "无法从钥匙串读取端点凭据。"))
        }
        return value
    }
    static func set(_ token: String, id: UUID) throws {
        let q = query(id)
        if token.isEmpty {
            let result = SecItemDelete(q as CFDictionary)
            guard result == errSecSuccess || result == errSecItemNotFound else { throw PatterError("Keychain · \(result)") }
            return
        }
        let values = [kSecValueData as String:Data(token.utf8)]
        var status = SecItemUpdate(q as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(q.merging(values) { _, value in value } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw PatterError("Keychain · \(status)") }
    }
}

struct StageLocations: Codable, Equatable {
    var asr: UUID?
    var mt: UUID?
}

struct RemoteConfiguration: Codable, Equatable {
    var devices: [RemoteProfile] = []
    var stages = StageLocations()
    var overrides: [String: StageLocations] = [:]
    private static let key = "inferenceEndpoints.v1"
    static func load() throws -> Self {
        guard let data = UserDefaults.standard.data(forKey: key) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: data)
    }
    /// The service or Mac that does a task (`mt` or `asr`), or nil for this Mac.
    func device(for kind: String) -> RemoteProfile? {
        let id = kind == "mt" ? stages.mt : kind == "asr" ? stages.asr : nil
        return devices.first { $0.id == id }
    }
    mutating func use(_ id: UUID?, for kind: String) {
        if kind == "mt" { stages.mt = id } else if kind == "asr" { stages.asr = id }
    }
    /// Its work moves back to this Mac.
    mutating func remove(_ id: UUID) {
        devices.removeAll { $0.id == id }
        func clear(_ places: inout StageLocations) {
            if places.asr == id { places.asr = nil }
            if places.mt == id { places.mt = nil }
        }
        clear(&stages)
        for key in Array(overrides.keys) { clear(&overrides[key]!) }
    }
    func save() throws { UserDefaults.standard.set(try JSONEncoder().encode(self), forKey: Self.key) }
    func route(source: String? = nil) throws -> InferenceRoute {
        let places = source.flatMap { overrides[$0] } ?? stages
        func endpoint(_ id: UUID?) throws -> RemoteEndpoint? {
            guard let id else { return nil }
            guard let profile = devices.first(where: { $0.id == id }) else { throw PatterError(l("Configured device is missing.", "已配置的设备不存在。")) }
            return try RemoteEndpoint.shared(profile, token: RemoteCredentials.read(id))
        }
        return try InferenceRoute(asr: endpoint(places.asr), mt: endpoint(places.mt))
    }
}

struct InferenceRoute {
    var asr: RemoteEndpoint?
    var mt: RemoteEndpoint?
    static var local: Self { Self() }
}

private final class EndpointTrust: NSObject, URLSessionDataDelegate, URLSessionDelegate, @unchecked Sendable {
    private struct ActiveLoad {
        let limit: Int
        let device: String
        var buffer = Data()
        var failure: Error?
        let onData: ((Data) -> Void)?
        let continuation: CheckedContinuation<Data, Error>
    }
    let pin: String?
    let host: String?
    private let lock = NSLock()
    private var loads: [Int: ActiveLoad] = [:]
    private var cancelledTasks = Set<Int>()

    init(_ profile: RemoteProfile) { pin = profile.pin; host = profile.baseURL.host }

    func load(_ request: URLRequest, in session: URLSession, device: String, limit: Int,
              onData: ((Data) -> Void)? = nil) async throws -> Data {
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let shouldResume = lock.withLock { () -> Bool in
                    if cancelledTasks.remove(task.taskIdentifier) != nil || Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return false
                    }
                    loads[task.taskIdentifier] = ActiveLoad(limit: limit, device: device, onData: onData, continuation: continuation)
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
            guard let http = response as? HTTPURLResponse else {
                entry.failure = PatterError(l("Invalid inference response.", "推理端点返回无效响应。"))
                loads[dataTask.taskIdentifier] = entry
                return false
            }
            guard (200..<300).contains(http.statusCode) else {
                entry.failure = EndpointStatus(device: entry.device, status: http.statusCode,
                                               retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init))
                loads[dataTask.taskIdentifier] = entry
                return false
            }
            if response.expectedContentLength > Int64(entry.limit) {
                entry.failure = PatterError(l("Response is too large.", "端点响应过大。"))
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
        var onData: ((Data) -> Void)?
        let exceeded: Bool = lock.withLock {
            guard var entry = loads[dataTask.taskIdentifier], entry.failure == nil else { return false }
            guard entry.buffer.count + data.count <= entry.limit else {
                entry.failure = PatterError(l("Response is too large.", "端点响应过大。"))
                loads[dataTask.taskIdentifier] = entry
                return true
            }
            entry.buffer.append(data)
            loads[dataTask.taskIdentifier] = entry
            onData = entry.onData
            return false
        }
        if exceeded { dataTask.cancel() } else { onData?(data) }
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

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        authenticate(challenge, reply:completionHandler)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        authenticate(challenge, reply:completionHandler)
    }
    private func authenticate(_ challenge:URLAuthenticationChallenge, reply completionHandler:@escaping(URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let pin else { completionHandler(.performDefaultHandling, nil); return }
        guard challenge.protectionSpace.host.caseInsensitiveCompare(host ?? "") == .orderedSame,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let first = chain.first,
              SHA256.hash(data: SecCertificateCopyData(first) as Data).map({ String(format:"%02x",$0) }).joined() == pin,
              SecTrustSetAnchorCertificates(trust,[first] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust,true) == errSecSuccess,
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true,nil)) == errSecSuccess,
              SecTrustEvaluateWithError(trust,nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil); return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

private struct EndpointStatus: LocalizedError {
    let device: String
    let status: Int
    var retryAfter: Double?
    var errorDescription: String? {
        let hint: String? = switch status {
        case 401, 403: l("The API key was not accepted.", "API 密钥未被接受。")
        case 402: l("The account has no remaining credit.", "账户余额不足。")
        case 404: l("Check the address and model.", "请检查地址与模型。")
        case 429: l("Too many requests. Try again shortly.", "请求过于频繁，请稍后重试。")
        default: nil
        }
        return ["\(device) · HTTP \(status)", hint].compactMap { $0 }.joined(separator: " · ")
    }
}

private struct IncompleteTranslation: LocalizedError {
    var errorDescription: String? { l("The endpoint returned an incomplete translation.", "端点返回的译文不完整。") }
}

private final class StreamBox {
    var parser = ChatStreamParser()
    /// The same shape as a reply that was not streamed.
    func completion() throws -> [String: Any] {
        parser.finish()
        if let failure = parser.failure { throw PatterError(failure) }
        var choice: [String: Any] = ["message": ["content": parser.text]]
        choice["finish_reason"] = parser.finishReason
        var reply: [String: Any] = ["choices": [choice]]
        reply["usage"] = parser.usage
        return reply
    }
}

private extension RemoteProfile {
    // A paired Mac runs one decode at a time; a second request only fills the gap between two.
    var parallelRequests: Int { pin != nil || exposure == .thisMac ? 2 : 6 }
}

/// One ephemeral session per saved route. No cookies, redirect forwarding or disk cache.
final class RemoteEndpoint {
    // A new URLSession repeats the TCP and TLS handshakes, which can take longer than translating
    // a sentence. Routes to the same device and credential therefore share one.
    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cached: [RemoteEndpoint] = []
    static func shared(_ profile: RemoteProfile, token: String) throws -> RemoteEndpoint {
        try cacheLock.withLock {
            if let index = cached.firstIndex(where: { $0.profile == profile && $0.token == token }) {
                let endpoint = cached.remove(at: index)
                cached.append(endpoint)
                return endpoint
            }
            let endpoint = try RemoteEndpoint(profile, token: token)
            cached.append(endpoint)
            if cached.count > 8 { cached.removeFirst() }
            return endpoint
        }
    }
    static func forget(_ id: UUID) { cacheLock.withLock { cached.removeAll { $0.profile.id == id } } }

    let profile: RemoteProfile
    // Captions skip this queue. Pages and selections share it.
    let gate: RequestGate
    private let token: String
    // Identity changes after pairing or token rotation without retaining credentials in a document cache.
    var credentialFingerprint: Data { Data(SHA256.hash(data: Data(token.utf8))) }
    private let session: URLSession
    private let trust: EndpointTrust
    init(_ profile: RemoteProfile, token: String) throws {
        _ = try RemoteProfile.address(profile.baseURL.absoluteString)
        self.profile = profile
        self.token = token
        gate = RequestGate(limit: profile.parallelRequests)
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 115
        config.timeoutIntervalForResource = 118
        trust = EndpointTrust(profile)
        session = URLSession(configuration: config, delegate: trust, delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }
    private func request(_ url: URL, method: String, body: Data? = nil, contentType: String? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        if !token.isEmpty { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        return req
    }
    private func send(_ req: URLRequest) async throws -> [String:Any] {
        try Self.object(await trust.load(req, in: session, device: profile.name, limit: 1_048_576))
    }
    private static func object(_ body: Data) throws -> [String:Any] {
        guard let result = try JSONSerialization.jsonObject(with: body) as? [String:Any] else { throw PatterError(l("Invalid response.", "无效的响应。")) }
        return result
    }
    func models() async throws -> [String] {
        let data = try await send(request(profile.baseURL.appending(path:"models"), method:"GET"))
        guard let models = data["data"] as? [[String:Any]] else { throw PatterError(l("Invalid model list.", "无效的模型清单。")) }
        return models.compactMap { $0["id"] as? String }
    }
    func pair(code: String) async throws -> String {
        #if os(macOS)
        let name = Host.current().localizedName ?? "Patter"
        #else
        let name = "Patter iOS"
        #endif
        let body = try JSONSerialization.data(withJSONObject: ["code":code,"name":name])
        let result = try await send(request(profile.baseURL.deletingLastPathComponent().appending(path:"patter/v1/pair"),
                                            method:"POST", body:body, contentType:"application/json"))
        guard let value = result["token"] as? String, !value.isEmpty else { throw PatterError(l("Pairing failed.", "配对失败。")) }
        return value
    }
    private func inference(_ req: URLRequest, onData: ((Data) -> Void)? = nil) async throws -> Data {
        var req = req
        let id = UUID().uuidString
        req.setValue(id, forHTTPHeaderField:"X-Patter-Request-ID")
        let outbound = req
        return try await withTaskCancellationHandler {
            for retry in 0..<3 {
                try Task.checkCancellation()
                do {
                    let reply = try await trust.load(outbound, in: session, device: profile.name, limit: 1_048_576, onData: onData)
                    await gate.succeeded()
                    return reply
                } catch {
                    let offline = (error as? URLError).map { [.cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet].contains($0.code) } ?? false
                    let busy = (error as? EndpointStatus)?.status == 429
                    if busy { await gate.throttled() }
                    // Retry only failures that did not start inference. Keep the
                    // same device, certificate and request ID on every attempt.
                    guard retry < 2, offline || busy else { throw error }
                    let pause = (error as? EndpointStatus)?.retryAfter.map { min(max($0, 0.25), 8) } ?? (retry == 0 ? 0.25 : 0.75)
                    try await Task.sleep(for: .seconds(pause))
                }
            }
            throw CancellationError()
        } onCancel: {
            guard self.profile.pin != nil else { return }
            let url = self.profile.baseURL.deletingLastPathComponent().appending(path:"patter/v1/requests/\(id)")
            var cancel = self.request(url, method:"DELETE")
            cancel.timeoutInterval = 3
            self.session.dataTask(with: cancel) { _,_,_ in }.resume()
        }
    }
    func transcribe(_ samples: [Float], sourceID:String? = nil) async throws -> InferenceResult {
        guard !samples.isEmpty, samples.count <= 480_000 else { throw PatterError(l("Invalid audio duration.", "无效的音频时长。")) }
        let boundary = "Patter-" + UUID().uuidString
        var body = Data()
        func append(_ string: String) { body.append(Data(string.utf8)) }
        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n\(profile.asrModel)\r\n")
        if profile.pin != nil, let sourceID {
            let opaque = SHA256.hash(data: Data(sourceID.utf8)).map { String(format:"%02x",$0) }.joined()
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"source_id\"\r\n\r\n\(opaque)\r\n")
        }
        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"segment.wav\"\r\nContent-Type: audio/wav\r\n\r\n")
        body.append(Self.wav(samples)); append("\r\n--\(boundary)--\r\n")
        let reply = try Self.object(await inference(request(profile.baseURL.appending(path:"audio/transcriptions"), method:"POST", body:body,
                                                contentType:"multipart/form-data; boundary=\(boundary)")))
        guard let text = reply["text"] as? String else { throw PatterError(l("Missing transcription.", "端点未返回转写。")) }
        UsageLedger.shared.record(provider: profile.name, model: profile.asrModel,
                                  usage: TokenUsage(reported: reply["usage"] as? [String: Any]) ?? TokenUsage(),
                                  audioSeconds: Double(samples.count) / 16_000)
        var result = InferenceResult(id:UUID().uuidString, text:text, language:reply["language"] as? String)
        let observed = reply["languages"] as? [String] ?? []
        result.languages = observed.isEmpty ? result.language.map { [$0] } : observed
        if let turns = reply["speakerTurns"] as? [[String:Any]] {
            result.speakerTurns = try JSONDecoder().decode([SpeakerTurn].self, from:JSONSerialization.data(withJSONObject:turns))
        }
        return result
    }
    /// `queued` waits for a parallel slot; captions go straight out. `onPartial` receives the
    /// translation so far on a background queue when the endpoint can stream.
    func translate(_ text: String, to target: String, from language: String? = nil, requiresTranslation: Bool = false, queued: Bool = false,
                   onPartial: ((String) -> Void)? = nil) async throws -> String {
        guard !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              target.count <= 64, !target.contains(where: \.isNewline) else { throw PatterError(l("Invalid target language.", "无效的目标语言。")) }
        try Task.checkCancellation()
        let destination = TranslationTarget(target)
        if !requiresTranslation, let display = destination.chineseOriginal(text) { return display }
        let target = destination.modelLanguage
        let reply = try await chat(system: "Translate all \(language.map { TranslationTarget($0).modelLanguage + " " } ?? "")source text into \(target). Return only the translation, preserving names, numbers and formatting.",
                                   user: text, target: target, requiresTranslation: requiresTranslation, queued: queued,
                                   onPartial: onPartial.map { report in { report(destination.display($0)) } })
        return destination.display(reply)
    }

    /// Sends short passages together. A paired Mac accepts one passage per request, so those run in parallel instead.
    func translateBatch(_ texts: [String], to target: String, from language: String? = nil,
                        requiresTranslation: Bool = false) async throws -> [String] {
        let destination = TranslationTarget(target)
        var results = [String?](repeating: nil, count: texts.count)
        var pending: [Int] = []
        for (index, text) in texts.enumerated() {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { results[index] = text }
            else if !requiresTranslation, language == nil, let written = destination.chineseOriginal(text) { results[index] = written }
            else { pending.append(index) }
        }
        let sources = pending.map { texts[$0].trimmingCharacters(in: .whitespacesAndNewlines) }
        let groups = profile.pin == nil ? TranslationBatch.groups(sources) : sources.indices.map { $0..<$0 + 1 }
        let translated = try await withThrowingTaskGroup(of: (Range<Int>, [String]).self) { tasks in
            for group in groups {
                tasks.addTask {
                    (group, try await self.translateGroup(Array(sources[group]), to: target, from: language, requiresTranslation: requiresTranslation))
                }
            }
            var output = [String](repeating: "", count: sources.count)
            for try await (group, values) in tasks { output.replaceSubrange(group, with: values) }
            return output
        }
        // Models trim their replies. Put back the spacing that separates blocks.
        for (index, value) in zip(pending, translated) {
            let source = texts[index]
            let leading = source.prefix(while: \.isWhitespace), trailing = source.reversed().prefix(while: \.isWhitespace).reversed()
            results[index] = leading + value.trimmingCharacters(in: .whitespacesAndNewlines) + String(trailing)
        }
        return results.map { $0 ?? "" }
    }
    private func translateGroup(_ texts: [String], to target: String, from language: String? = nil,
                                requiresTranslation: Bool = false) async throws -> [String] {
        if texts.count > 1 {
            let destination = TranslationTarget(target)
            let sourceName = language.map { TranslationTarget($0).modelLanguage }
            let user = String(decoding: try JSONSerialization.data(withJSONObject: texts, options: [.withoutEscapingSlashes]), as: UTF8.self)
            do {
                let reply = try await chat(system: TranslationBatch.instructions(target: destination.modelLanguage, from: sourceName, count: texts.count),
                                           user: user, target: destination.modelLanguage, requiresTranslation: requiresTranslation, queued: true)
                if let values = TranslationBatch.decode(reply, count: texts.count) { return values.map(destination.display) }
            } catch is IncompleteTranslation {}
        }
        var results: [String] = []
        for text in texts {
            results.append(try await translate(text, to: target, from: language, requiresTranslation: requiresTranslation, queued: true))
        }
        return results
    }

    private func chat(system: String, user: String, target: String, requiresTranslation: Bool, queued: Bool,
                      onPartial: ((String) -> Void)? = nil) async throws -> String {
        guard queued else {
            return try await send(system: system, user: user, target: target, requiresTranslation: requiresTranslation, onPartial: onPartial)
        }
        try await gate.enter()
        do {
            let reply = try await send(system: system, user: user, target: target, requiresTranslation: requiresTranslation, onPartial: onPartial)
            await gate.leave()
            return reply
        } catch { await gate.leave(); throw error }
    }

    private func send(system: String, user: String, target: String, requiresTranslation: Bool,
                      onPartial: ((String) -> Void)?) async throws -> String {
        let ladder = RequestTuning.ladder(for: profile)
        let known = RequestTuning.step(for: profile)
        var step = known
        var streaming = onPartial != nil && profile.pin == nil
        while true {
            var fields: [String: Any] = ["model": profile.mtModel,
                                         "messages": [["role": "system", "content": system], ["role": "user", "content": user]]]
            fields.merge(ladder[step]) { _, tuned in tuned }
            if streaming { fields["stream"] = true; fields["stream_options"] = ["include_usage": true] }
            var req = request(profile.baseURL.appending(path:"chat/completions"), method:"POST",
                              body: try JSONSerialization.data(withJSONObject: fields), contentType:"application/json")
            if profile.pin != nil && target.utf8.allSatisfy({ $0 >= 32 && $0 <= 126 }) {
                req.setValue(target, forHTTPHeaderField:"X-Patter-Target-Language")
            }
            if profile.pin != nil && requiresTranslation {
                req.setValue("1", forHTTPHeaderField: "X-Patter-Requires-Translation")
            }
            do {
                let data: [String: Any]
                if streaming, let onPartial {
                    let parser = NSLock(), box = StreamBox()
                    _ = try await inference(req) { chunk in
                        let text = parser.withLock { box.parser.append(chunk) ? box.parser.text : nil }
                        if let text { onPartial(text) }
                    }
                    data = try parser.withLock { try box.completion() }
                } else {
                    data = try Self.object(await inference(req))
                }
                let translation = try Self.translationContent(data)
                if step != known { RequestTuning.remember(step, for: profile) }
                UsageLedger.shared.record(provider: profile.name, model: profile.mtModel,
                                          usage: TokenUsage(reported: data["usage"] as? [String: Any])
                                            ?? TokenUsage(source: [system, user], output: [translation]))
                return translation
            } catch let error as EndpointStatus where [400, 422].contains(error.status) && (step + 1 < ladder.count || streaming) {
                try Task.checkCancellation()
                if step + 1 < ladder.count { step += 1 } else { streaming = false; step = known }
            }
        }
    }

    static func translationContent(_ data: [String: Any]) throws -> String {
        let choice = (data["choices"] as? [[String: Any]])?.first
        // Some compatible endpoints omit finish_reason. An explicit truncation
        // must never enter the document cache or transcript as a complete line.
        if let reason = choice?["finish_reason"] as? String, ["length", "content_filter"].contains(reason) {
            throw IncompleteTranslation()
        }
        guard let translation = (choice?["message"] as? [String:Any])?["content"] as? String,
              !translation.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { throw PatterError(l("Missing translation.", "端点未返回译文。")) }
        return translation
    }
    static func wav(_ samples:[Float]) -> Data {
        var data = Data()
        func put<T:FixedWidthInteger>(_ number:T) {
            var value = number.littleEndian
            withUnsafeBytes(of:&value) { data.append(contentsOf:$0) }
        }
        let size = UInt32(samples.count * 2)
        data.append(Data("RIFF".utf8)); put(size + 36); data.append(Data("WAVEfmt ".utf8))
        put(UInt32(16)); put(UInt16(1)); put(UInt16(1)); put(UInt32(16000)); put(UInt32(32000)); put(UInt16(2)); put(UInt16(16))
        data.append(Data("data".utf8)); put(size)
        data.append(InferencePCM.encode(samples))
        return data
    }
}
