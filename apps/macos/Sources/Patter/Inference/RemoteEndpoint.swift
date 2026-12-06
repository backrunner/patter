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
    func save() throws { UserDefaults.standard.set(try JSONEncoder().encode(self), forKey: Self.key) }
    func route(source: String? = nil) throws -> InferenceRoute {
        let places = source.flatMap { overrides[$0] } ?? stages
        func endpoint(_ id: UUID?) throws -> RemoteEndpoint? {
            guard let id else { return nil }
            guard let profile = devices.first(where: { $0.id == id }) else { throw PatterError(l("Configured device is missing.", "已配置的设备不存在。")) }
            return try RemoteEndpoint(profile, token: RemoteCredentials.read(id))
        }
        return try InferenceRoute(asr: endpoint(places.asr), mt: endpoint(places.mt))
    }
}

struct InferenceRoute {
    var asr: RemoteEndpoint?
    var mt: RemoteEndpoint?
    static var local: Self { Self() }
}

private final class EndpointTrust: NSObject, URLSessionTaskDelegate, URLSessionDelegate {
    let pin: String?
    let host: String?
    init(_ profile: RemoteProfile) { pin = profile.pin; host = profile.baseURL.host }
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
    var errorDescription: String? { "\(device) · HTTP \(status)" }
}

/// One ephemeral session per saved route. No cookies, redirect forwarding or disk cache.
final class RemoteEndpoint {
    let profile: RemoteProfile
    private let token: String
    // Identity changes after pairing or token rotation without retaining credentials in a document cache.
    var credentialFingerprint: Data { Data(SHA256.hash(data: Data(token.utf8))) }
    private let session: URLSession
    private let trust: EndpointTrust
    init(_ profile: RemoteProfile, token: String) throws {
        _ = try RemoteProfile.address(profile.baseURL.absoluteString)
        self.profile = profile
        self.token = token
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
        let (bytes, response) = try await session.bytes(for: req, delegate: trust)
        guard let http = response as? HTTPURLResponse else { throw PatterError(l("Invalid inference response.", "推理端点返回无效响应。")) }
        guard (200..<300).contains(http.statusCode) else { throw EndpointStatus(device: profile.name, status: http.statusCode) }
        var body = Data()
        for try await byte in bytes {
            guard body.count < 1_048_576 else { throw PatterError(l("Response is too large.", "端点响应过大。")) }
            body.append(byte)
        }
        guard let result = try JSONSerialization.jsonObject(with: body) as? [String:Any] else { throw PatterError(l("Invalid response.", "无效的响应。")) }
        return result
    }
    func models() async throws -> [String] {
        let data = try await send(request(profile.baseURL.appending(path:"models"), method:"GET"))
        guard let models = data["data"] as? [[String:Any]] else { throw PatterError(l("Invalid model list.", "无效的模型清单。")) }
        return models.compactMap { $0["id"] as? String }
    }
    func pair(code: String) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: ["code":code,"name":Host.current().localizedName ?? "Patter"])
        let result = try await send(request(profile.baseURL.deletingLastPathComponent().appending(path:"patter/v1/pair"),
                                            method:"POST", body:body, contentType:"application/json"))
        guard let value = result["token"] as? String, !value.isEmpty else { throw PatterError(l("Pairing failed.", "配对失败。")) }
        return value
    }
    private func inference(_ req: URLRequest) async throws -> [String:Any] {
        var req = req
        let id = UUID().uuidString
        req.setValue(id, forHTTPHeaderField:"X-Patter-Request-ID")
        let outbound = req
        return try await withTaskCancellationHandler {
            for retry in 0..<3 {
                try Task.checkCancellation()
                do { return try await send(outbound) }
                catch {
                    let offline = (error as? URLError).map { [.cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet].contains($0.code) } ?? false
                    let busy = (error as? EndpointStatus)?.status == 429
                    // Retry only failures that did not start inference. Keep the
                    // same device, certificate and request ID on every attempt.
                    guard retry < 2, offline || busy else { throw error }
                    try await Task.sleep(nanoseconds: retry == 0 ? 250_000_000 : 750_000_000)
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
        let reply = try await inference(request(profile.baseURL.appending(path:"audio/transcriptions"), method:"POST", body:body,
                                                contentType:"multipart/form-data; boundary=\(boundary)"))
        guard let text = reply["text"] as? String else { throw PatterError(l("Missing transcription.", "端点未返回转写。")) }
        var result = InferenceResult(id:UUID().uuidString, text:text, language:reply["language"] as? String)
        result.languages = reply["languages"] as? [String]
        if let turns = reply["speakerTurns"] as? [[String:Any]] {
            result.speakerTurns = try JSONDecoder().decode([SpeakerTurn].self, from:JSONSerialization.data(withJSONObject:turns))
        }
        return result
    }
    func translate(_ text: String, to target: String, requiresTranslation: Bool = false) async throws -> String {
        guard !target.isEmpty, target.count <= 64, !target.contains(where: \.isNewline) else { throw PatterError(l("Invalid target language.", "无效的目标语言。")) }
        try Task.checkCancellation()
        let destination = TranslationTarget(target)
        if !requiresTranslation, let display = destination.chineseOriginal(text) { return display }
        let target = destination.modelLanguage
        let messages = [["role":"system","content":"Translate all source text into \(target). Return only the translation, preserving names, numbers and formatting."],
                        ["role":"user","content":text]]
        let body = try JSONSerialization.data(withJSONObject: ["model":profile.mtModel,"messages":messages])
        var req = request(profile.baseURL.appending(path:"chat/completions"), method:"POST", body:body, contentType:"application/json")
        if profile.pin != nil && target.utf8.allSatisfy({ $0 >= 32 && $0 <= 126 }) {
            req.setValue(target, forHTTPHeaderField:"X-Patter-Target-Language")
        }
        if profile.pin != nil && requiresTranslation {
            req.setValue("1", forHTTPHeaderField: "X-Patter-Requires-Translation")
        }
        let data = try await inference(req)
        guard let choice = (data["choices"] as? [[String:Any]])?.first,
              let translation = (choice["message"] as? [String:Any])?["content"] as? String,
              !translation.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { throw PatterError(l("Missing translation.", "端点未返回译文。")) }
        return destination.display(translation)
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
