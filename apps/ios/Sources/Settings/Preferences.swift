import Foundation
import Security
import Observation

enum ServiceFormat: String, Codable, CaseIterable, Identifiable {
    case chat = "openai-chat"
    case responses = "openai-responses"
    case anthropic
    var id: Self { self }
    var title: String {
        switch self {
        case .chat: "Chat Completions"
        case .responses: "Responses"
        case .anthropic: "Anthropic"
        }
    }
}

struct Connection: Codable, Equatable, Sendable {
    var endpoint = ""
    var model = ""
    var key = ""
    var format = ServiceFormat.chat

    static let jina = Self(endpoint: "https://api.jina.ai/v1", model: "jina-ocr-v1")
    static let qwen = Self(endpoint: "https://dashscope-intl.aliyuncs.com/api/v1/services/aigc/multimodal-generation/generation", model: "qwen3.5-ocr")
    var configured: Bool { !model.trimmed.isEmpty && (try? base()) != nil }
    var host: String { URLComponents(string: endpoint.trimmed)?.host ?? "" }

    func base() throws -> URL {
        let url = try RemoteProfile.address(endpoint)
        guard model.count < 512, !model.contains(where: \.isNewline),
              !key.contains(where: \.isNewline) else { throw PatterError(l("Check this connection.", "请检查连接信息。")) }
        return url
    }

    /// Never move a credential to a newly entered host (including a changed port).
    mutating func editAddress(_ address: String) {
        if URL(string: address.trimmed)?.origin != URL(string: endpoint.trimmed)?.origin { key = "" }
        endpoint = address
    }
}

extension URL {
    var origin: String {
        guard let components = URLComponents(url: self, resolvingAgainstBaseURL: false),
              let host = components.host, let scheme = components.scheme else { return "" }
        return scheme.lowercased() + "://" + host.lowercased() + (components.port.map { ":\($0)" } ?? "")
    }
}

struct PairedMac: Codable, Equatable {
    let profile: RemoteProfile
    let token: String

    static func invitation(_ value: String) throws -> (RemoteProfile, String) {
        let bad = PatterError(l("Use a new pairing link from Patter on Mac.", "请使用 Mac 上 Patter 生成的新配对链接。"))
        guard var parts = URLComponents(string: value.trimmed),
              parts.scheme == "patter-pair", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              let pin = parts.queryItems?.first(where: { $0.name == "pin" })?.value,
              pin.count == 64, pin.allSatisfy(\.isHexDigit),
              let code = parts.queryItems?.first(where: { $0.name == "code" })?.value,
              code.count == 64, code.allSatisfy(\.isHexDigit) else { throw bad }
        parts.scheme = "https"
        parts.path = "/v1"
        parts.query = nil
        guard let url = parts.url else { throw bad }
        return (RemoteProfile(name: host, baseURL: url, pin: pin.lowercased()), code)
    }

    static func connect(_ link: String) async throws -> Self {
        var (profile, code) = try invitation(link)
        let token = try await RemoteEndpoint(profile, token: "").pair(code: code)
        let models = try await RemoteEndpoint(profile, token: token).models()
        if !models.contains("patter-asr") { profile.asrModel = "" }
        if !models.contains("patter-mt") { profile.mtModel = "" }
        guard !profile.asrModel.isEmpty || !profile.mtModel.isEmpty else {
            throw PatterError(l("Enable transcription or translation on your Mac.", "请在 Mac 上启用听写或翻译。"))
        }
        return Self(profile: profile, token: token)
    }
    func client() throws -> RemoteEndpoint { try RemoteEndpoint.shared(profile, token: token) }
}

protocol EngineChoice: Identifiable, CaseIterable, Hashable, Codable {
    var title: String { get }
}
extension EngineChoice { var id: Self { self } }

enum TextEngine: String, EngineChoice {
    case apple, mlx, mac, general, custom
    var title: String {
        switch self {
        case .apple: l("Apple Translate", "Apple 翻译")
        case .mlx: "Hy-MT3 · MLX"
        case .mac: l("Paired Mac", "配对的 Mac")
        case .general: l("Shared model", "共用模型")
        case .custom: l("Custom model", "独立翻译模型")
        }
    }
}

enum SpeechEngine: String, EngineChoice {
    case apple, mlx, whisper, senseVoice, mac, custom
    var title: String {
        switch self {
        case .apple: l("Apple Speech", "Apple 语音识别")
        case .mlx: "Qwen3-ASR · MLX"
        case .whisper: "Whisper Base"
        case .senseVoice: "SenseVoice Small"
        case .mac: l("Paired Mac", "配对的 Mac")
        case .custom: l("Transcription API", "听写 API")
        }
    }
    var modelID: String? {
        switch self {
        case .mlx: "asr"
        case .whisper: "whisper-base"
        case .senseVoice: "sensevoice-small"
        default: nil
        }
    }
}

enum OCREngine: String, EngineChoice {
    case vision, paddle, qwen, jina, general, custom
    var title: String {
        switch self {
        case .vision: "Apple Vision"
        case .paddle: "PP-OCR v6 Small"
        case .qwen: "Qwen-OCR"
        case .jina: "Jina OCR"
        case .general: l("Shared model", "共用模型")
        case .custom: l("Custom vision", "自定义视觉模型")
        }
    }
    var hasBoxes: Bool { [.vision, .paddle, .qwen].contains(self) }
}

enum VisionEngine: String, EngineChoice {
    case general, custom
    var title: String { self == .general ? l("Shared model", "共用模型") : l("Custom model", "独立视觉模型") }
}

struct Preferences: Codable, Equatable {
    var text = TextEngine.apple
    var speech = SpeechEngine.apple
    var ocr = OCREngine.vision
    var vision = VisionEngine.general
    var general = Connection()
    var translator = Connection()
    var transcriber = Connection()
    var image = Connection()
    var visual = Connection()
    var qwen = Connection.qwen
    var jina = Connection.jina
    var mac: PairedMac?
    var youTube: YouTubeConnection?
    var structured = false
    var furigana = true
    var saveHistory = false

    var mtConnection: Connection { text == .general ? general : translator }
    var vlmConnection: Connection { vision == .general ? general : visual }
    var ocrConnection: Connection {
        switch ocr {
        case .general: general
        case .qwen: qwen
        case .jina: jina
        default: image
        }
    }
    var label: String {
        switch text {
        case .apple, .mlx: return text.title
        case .mac: return mac?.profile.name ?? text.title
        case .general, .custom: return mtConnection.host.isEmpty ? text.title : mtConnection.host
        }
    }
    mutating func unpair() {
        mac = nil
        if text == .mac { text = .apple }
        if speech == .mac { speech = .apple }
    }
}

enum SettingsVault {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "app.patter.ios.settings",
        kSecAttrAccount as String: "preferences.v1",
    ]

    static func load() throws -> Preferences {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let code = SecItemCopyMatching(request as CFDictionary, &result)
        if code == errSecItemNotFound { return Preferences() }
        guard code == errSecSuccess, let data = result as? Data else { throw failure(code) }
        return try JSONDecoder().decode(Preferences.self, from: data)
    }

    static func save(_ preferences: Preferences) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(preferences),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        var code = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if code == errSecItemNotFound {
            code = SecItemAdd(query.merging(attributes) { _, value in value } as CFDictionary, nil)
        }
        guard code == errSecSuccess else { throw failure(code) }
    }

    static func remove() throws {
        let code = SecItemDelete(query as CFDictionary)
        guard code == errSecSuccess || code == errSecItemNotFound else { throw failure(code) }
    }

    private static func failure(_ code: OSStatus) -> PatterError {
        PatterError(l("Unable to access the keychain.", "无法访问钥匙串。") + " (\(code))")
    }
}
