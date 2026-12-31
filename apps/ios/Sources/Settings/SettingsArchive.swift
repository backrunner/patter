import CommonCrypto
import CryptoKit
import Foundation
import Security

/// Tabitomo version 1. Salt (16) || GCM combined nonce (12), ciphertext and tag (16).
/// Keep the extension small enough for QR transfer. Do not serialize Mac device
/// credentials, local activity, paths or the device's history preference.
enum SettingsArchive {
    struct Preview: Identifiable {
        let id = UUID()
        let preferences: Preferences
        let warnings: [String]
        let exportedAt: String?

        var hosts: [String] {
            let p = preferences
            return Set([p.general, p.translator, p.transcriber, p.image, p.visual, p.jina, p.qwen]
                .filter { !$0.key.isEmpty || $0 != .jina && $0 != .qwen }
                .compactMap { try? $0.base().origin }).sorted()
        }
    }

    static func seal(_ prefs: Preferences, password: String) throws -> String {
        var salt = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, salt.count, &salt) == errSecSuccess else { throw corrupt }
        let plain = try encode(prefs)
        let box = try AES.GCM.seal(plain, using: key(password, salt))
        guard let combined = box.combined else { throw corrupt }
        return (Data(salt) + combined).base64EncodedString()
    }

    static func open(_ text: String, password: String, current: Preferences) throws -> Preview {
        guard text.utf8.count <= 262_144 else { throw CocoaError(.fileReadTooLarge) }
        let prefix = "tabitomo-config:"
        var base64 = text.filter { !$0.isWhitespace }
        if base64.hasPrefix(prefix) { base64.removeFirst(prefix.count) }
        guard let data = Data(base64Encoded: base64), data.count > 44 else { throw corrupt }
        let secret = try key(password, Array(data.prefix(16)))
        let plain: Data
        do {
            let box = try AES.GCM.SealedBox(combined: data.dropFirst(16))
            plain = try AES.GCM.open(box, using: secret)
        } catch { throw corrupt }
        return try decode(plain, current: current)
    }

    private static func key(_ password: String, _ salt: [UInt8]) throws -> SymmetricKey {
        guard !password.isEmpty else { throw PatterError(l("Enter the password.", "请输入密码。")) }
        let utf8 = password.utf8CString
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = utf8.withUnsafeBufferPointer { input in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), input.baseAddress, input.count - 1,
                                  salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 100_000, &bytes, 32)
        }
        guard status == kCCSuccess else { throw corrupt }
        return SymmetricKey(data: bytes)
    }

    private static var corrupt: PatterError { PatterError(l("Incorrect password or damaged configuration.", "密码不正确或配置已损坏。")) }

    static func encode(_ prefs: Preferences) throws -> Data {
        var local = prefs
        local.unpair()
        local.youTube = nil
        local.saveHistory = false
        try local.validate()
        guard var extra = try JSONSerialization.jsonObject(with: JSONEncoder().encode(local)) as? Object,
              let defaults = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Preferences())) as? Object else { throw corrupt }
        for (name, value) in defaults where (extra[name] as? NSObject)?.isEqual(value) == true { extra[name] = nil }

        func fields(_ c: Connection) -> Object {
            ["endpoint": c.endpoint, "modelName": c.model, "apiKey": c.key, "apiFormat": c.format.rawValue]
        }
        var config = fields(local.text == .custom ? local.translator : Connection())
        config["_version"] = 1
        config["provider"] = local.text == .custom ? "custom" : "openai"
        config["generalAI"] = fields(local.general)
        config["translation"] = ["outputMode": local.structured ? "structured" : "plain"]
        var speech = fields(local.speech == .custom ? local.transcriber : Connection())
        switch local.speech {
        case .whisper, .senseVoice:
            speech["provider"] = "local"
            speech["localEngine"] = local.speech == .senseVoice ? "sensevoice" : "whisper"
            speech["whisperModel"] = "base"
        case .custom: speech["provider"] = "openai-compatible"
        default: speech["provider"] = "web-speech"
        }
        var ocr = fields([.vision, .paddle, .general].contains(local.ocr) ? Connection() : local.ocrConnection)
        let providers: [OCREngine: String] = [.vision: "local-ppocr", .paddle: "local-ppocr", .jina: "jina", .qwen: "qwen"]
        ocr["provider"] = providers[local.ocr] ?? "custom"
        ocr["useGeneralAI"] = local.ocr == .general
        var visual = fields(local.vision == .custom ? local.visual : Connection())
        visual["useGeneralAI"] = local.vision == .general
        visual["useCustom"] = local.vision == .custom
        visual["enableThinking"] = false
        config["speechRecognition"] = speech
        config["imageOCR"] = ocr
        config["vlm"] = visual
        config["_patter"] = extra
        let wrapper: Object = ["version": 1, "config": config, "exportedAt": ISO8601DateFormatter().string(from: Date()),
                               "appVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"]
        let data = try JSONSerialization.data(withJSONObject: wrapper, options: [.withoutEscapingSlashes, .sortedKeys])
        guard data.count <= 196_500 else { throw CocoaError(.fileReadTooLarge) }
        return data
    }

    static func decode(_ data: Data, current: Preferences) throws -> Preview {
        guard data.count <= 196_500, let root = try JSONSerialization.jsonObject(with: data) as? Object else { throw corrupt }
        if let version = root["version"], version as? Int != 1 {
            throw PatterError(l("Unsupported configuration version.", "暂不支持此配置版本。"))
        }
        let config = (root["config"] as? Object) ?? root
        let known = ["generalAI", "speechRecognition", "imageOCR", "vlm", "endpoint", "_patter"]
        guard known.contains(where: { config[$0] != nil }) else { throw corrupt }
        var next = Preferences(), warnings = [String]()
        if let extra = config["_patter"] as? Object {
            guard var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(next)) as? Object else { throw corrupt }
            for key in fields.keys where key != "saveHistory" {
                if let value = extra[key] { fields[key] = value }
            }
            next = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: fields))
            next.unpair()
        } else {
            func connection(_ object: Object) -> Connection {
                Connection(endpoint: (object["endpoint"] as? String ?? "").trimmed, model: (object["modelName"] as? String ?? "").trimmed,
                           key: object["apiKey"] as? String ?? "",
                           format: ServiceFormat(rawValue: object["apiFormat"] as? String ?? "") ?? .chat)
            }
            let inference = config["inference"] as? Object
            let mode = inference?["mode"] as? String ?? "provider"
            next.general = connection(config["generalAI"] as? Object ?? [:])
            if mode == "local", let local = inference?["local"] as? Object { next.general = connection(local) }
            next.translator = connection(config)
            if next.translator.configured { next.text = .custom }
            else if next.general.configured && mode != "device" { next.text = .general }
            if mode == "device" { warnings.append(l("Device translation uses Apple Translate.", "设备翻译已映射为 Apple 翻译。")) }
            next.structured = (config["translation"] as? Object)?["outputMode"] as? String == "structured"
            if let speech = config["speechRecognition"] as? Object {
                next.transcriber = connection(speech)
                switch speech["provider"] as? String {
                case "local", "local-whisper": next.speech = speech["localEngine"] as? String == "sensevoice" ? .senseVoice : .whisper
                case "openai-compatible", "siliconflow": next.speech = .custom
                default: next.speech = .apple
                }
            }
            if let image = config["imageOCR"] as? Object {
                if image["useGeneralAI"] as? Bool == true { next.ocr = .general }
                else {
                    switch image["provider"] as? String {
                    case "local-ppocr": next.ocr = .paddle
                    case "qwen":
                        next.ocr = .qwen
                        next.qwen = connection(image)
                        if next.qwen.endpoint.isEmpty { next.qwen.endpoint = Connection.qwen.endpoint }
                        if next.qwen.model.isEmpty { next.qwen.model = Connection.qwen.model }
                    case "jina": next.ocr = .jina; next.jina.key = connection(image).key
                    case "custom": next.ocr = .custom; next.image = connection(image)
                    default: next.ocr = .vision
                    }
                }
            }
            if let visual = config["vlm"] as? Object, visual["useCustom"] as? Bool == true {
                next.vision = .custom
                next.visual = connection(visual)
            }
            warnings.append(l("Only translation connections are imported. Local model files and search credentials are excluded.",
                              "仅迁移翻译相关连接，不导入本地模型文件或搜索凭据。"))
        }
        next.saveHistory = current.saveHistory
        next.mac = current.mac
        next.youTube = current.youTube
        try next.validate()
        if next.speech.modelID != nil || next.ocr == .paddle || next.text == .mlx {
            warnings.append(l("Make sure the selected offline models are installed.", "请确认所选离线模型已安装。"))
        }
        return Preview(preferences: next, warnings: warnings, exportedAt: root["exportedAt"] as? String)
    }
}
