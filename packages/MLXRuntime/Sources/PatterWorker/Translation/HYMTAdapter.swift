import Foundation
import MLXLMCommon

/// Implements the translation interface for Tencent's HY-MT model family
/// (HY-MT1.5 / Hy-MT2 with 38 languages, and Hy-MT3 with 102 languages).
public enum HYMTAdapter {
    /// Use the same localized instruction for an HTTP deployment and the
    /// embedded model, including Chinese scripts and language aliases.
    public static func hyMT3Prompt(_ text: String, target: String, source: String) throws -> String {
        try prompt(text, target: target, source: source, variant: .v3)
    }

    enum Variant: String, Equatable, Sendable {
        case v15 = "hy-mt1.5-1.8b"
        case v3 = "hy-mt3"

        var addGenerationPrompt: Bool {
            switch self {
            case .v15: return false
            case .v3: return true
            }
        }
    }

    struct Language: Equatable, Sendable {
        let code: String
        let english: String
        let chinese: String
        var isChinese: Bool { ["zh", "zh-Hant", "zh-TR", "yue"].contains(code) }
    }

    // 38 languages supported since HY-MT1.5 / Hy-MT2.
    private static let baseLanguages: [Language] = [
        ("zh", "Chinese", "中文"), ("en", "English", "英语"), ("fr", "French", "法语"),
        ("pt", "Portuguese", "葡萄牙语"), ("es", "Spanish", "西班牙语"), ("ja", "Japanese", "日语"),
        ("tr", "Turkish", "土耳其语"), ("ru", "Russian", "俄语"), ("ar", "Arabic", "阿拉伯语"),
        ("ko", "Korean", "韩语"), ("th", "Thai", "泰语"), ("it", "Italian", "意大利语"),
        ("de", "German", "德语"), ("vi", "Vietnamese", "越南语"), ("ms", "Malay", "马来语"),
        ("id", "Indonesian", "印尼语"), ("tl", "Filipino", "菲律宾语"), ("hi", "Hindi", "印地语"),
        ("zh-Hant", "Traditional Chinese", "繁体中文"), ("pl", "Polish", "波兰语"),
        ("cs", "Czech", "捷克语"), ("nl", "Dutch", "荷兰语"), ("km", "Khmer", "高棉语"),
        ("my", "Burmese", "缅甸语"), ("fa", "Persian", "波斯语"), ("gu", "Gujarati", "古吉拉特语"),
        ("ur", "Urdu", "乌尔都语"), ("te", "Telugu", "泰卢固语"), ("mr", "Marathi", "马拉地语"),
        ("he", "Hebrew", "希伯来语"), ("bn", "Bengali", "孟加拉语"), ("ta", "Tamil", "泰米尔语"),
        ("uk", "Ukrainian", "乌克兰语"), ("bo", "Tibetan", "藏语"), ("kk", "Kazakh", "哈萨克语"),
        ("mn", "Mongolian", "蒙古语"), ("ug", "Uyghur", "维吾尔语"), ("yue", "Cantonese", "粤语"),
    ].map(Language.init)

    // 64 additional languages added in Hy-MT3 (102 total).
    private static let v3ExtraLanguages: [Language] = [
        ("el", "Greek", "希腊语"), ("cy", "Welsh", "威尔士语"), ("si", "Sinhala", "僧伽罗语"),
        ("ro", "Romanian", "罗马尼亚语"), ("ca", "Catalan", "加泰罗尼亚语"), ("pa", "Punjabi", "旁遮普语"),
        ("hu", "Hungarian", "匈牙利语"), ("gl", "Galician", "加利西亚语"), ("sd", "Sindhi", "信德语"),
        ("bg", "Bulgarian", "保加利亚语"), ("eu", "Basque", "巴斯克语"), ("as", "Assamese", "阿萨姆语"),
        ("sr", "Serbian", "塞尔维亚语"), ("af", "Afrikaans", "南非荷兰语"), ("or", "Odia", "奥里亚语"),
        ("hr", "Croatian", "克罗地亚语"), ("lb", "Luxembourgish", "卢森堡语"), ("kn", "Kannada", "卡纳达语"),
        ("sk", "Slovak", "斯洛伐克语"), ("mt", "Maltese", "马耳他语"), ("ml", "Malayalam", "马拉雅拉姆语"),
        ("sl", "Slovenian", "斯洛文尼亚语"), ("eo", "Esperanto", "世界语"), ("sa", "Sanskrit", "梵语"),
        ("sq", "Albanian", "阿尔巴尼亚语"), ("yi", "Yiddish", "意第绪语"), ("lo", "Lao", "老挝语"),
        ("mk", "Macedonian", "马其顿语"), ("hy", "Armenian", "亚美尼亚语"), ("jv", "Javanese", "爪哇语"),
        ("be", "Belarusian", "白俄罗斯语"), ("ka", "Georgian", "格鲁吉亚语"), ("su", "Sundanese", "巽他语"),
        ("lt", "Lithuanian", "立陶宛语"), ("az", "Azerbaijani", "阿塞拜疆语"), ("ceb", "Cebuano", "宿务语"),
        ("lv", "Latvian", "拉脱维亚语"), ("uz", "Uzbek", "乌兹别克语"), ("war", "Waray", "瓦瑞语"),
        ("et", "Estonian", "爱沙尼亚语"), ("ky", "Kyrgyz", "吉尔吉斯语"), ("sw", "Swahili", "斯瓦希里语"),
        ("fi", "Finnish", "芬兰语"), ("tk", "Turkmen", "土库曼语"), ("am", "Amharic", "阿姆哈拉语"),
        ("sv", "Swedish", "瑞典语"), ("tg", "Tajik", "塔吉克语"), ("so", "Somali", "索马里语"),
        ("da", "Danish", "丹麦语"), ("tt", "Tatar", "鞑靼语"), ("mg", "Malagasy", "马达加斯加语"),
        ("nb", "Norwegian", "挪威语"), ("ba", "Bashkir", "巴什基尔语"), ("ht", "Haitian Creole", "海地克里奥尔语"),
        ("nn", "Norwegian Nynorsk", "新挪威语"), ("ku", "Kurdish", "库尔德语"), ("kk-Cyrl", "Cyrillic Kazakh", "西里尔哈萨克语"),
        ("is", "Icelandic", "冰岛语"), ("ckb", "Central Kurdish", "中库尔德语"), ("mn-Cyrl", "Cyrillic Mongolian", "西里尔蒙古语"),
        ("ga", "Irish", "爱尔兰语"), ("ps", "Pashto", "普什图语"),
        ("gd", "Scottish Gaelic", "苏格兰盖尔语"), ("ne", "Nepali", "尼泊尔语"),
    ].map(Language.init)

    // Hy-MT3 refines Mongolian and Kazakh naming to disambiguate from Cyrillic variants.
    private static let allV3Languages: [Language] = baseLanguages.map { lang in
        switch lang.code {
        case "mn": return Language(code: "mn", english: "Traditional Mongolian", chinese: "传统蒙古语")
        case "kk": return Language(code: "kk", english: "Arabic Kazakh", chinese: "阿拉伯字母哈萨克语")
        default: return lang
        }
    } + v3ExtraLanguages

    /// Reads every declared EOS token ID (scalar or array, e.g. Hy-MT3-7B `[127960, 127967]`)
    /// from `config.json` and `generation_config.json` in a model directory.
    static func declaredEOSTokenIDs(in directory: URL) -> Set<Int> {
        var ids = Set<Int>()
        for filename in ["config.json", "generation_config.json"] {
            let url = directory.appending(path: filename)
            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let raw = json["eos_token_id"] else { continue }
            if let single = raw as? Int {
                ids.insert(single)
            } else if let list = raw as? [Int] {
                ids.formUnion(list)
            }
        }
        return ids
    }

    static func variant(in directory: URL) -> Variant? {
        let marker = directory.appending(path: "patter-translation-adapter")
        if let raw = try? String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let parsed = Variant(rawValue: raw) {
            return parsed
        }
        // Built-in or manually placed Hy-MT3 folder detection: require both folder naming
        // and verified hunyuan_v1_dense config so unrelated Hunyuan models are never matched.
        let folderName = directory.lastPathComponent.lowercased()
        if folderName.contains("hy-mt3") || folderName.contains("hymt3") {
            let configURL = directory.appending(path: "config.json")
            if let data = try? Data(contentsOf: configURL),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (json["model_type"] as? String) == "hunyuan_v1_dense" {
                return .v3
            }
        }
        return nil
    }

    static func usesAdapter(in directory: URL) -> Bool {
        variant(in: directory) != nil
    }

    static func language(_ name: String, variant: Variant = .v15) -> Language? {
        let aliases = [
            "fil": "tl", "tagalog": "tl",
            "zh-hans": "zh", "zh-cn": "zh", "simplified chinese": "zh", "chinese (simplified)": "zh",
            "zh-tr": "zh-hant", "zh-tw": "zh-hant", "zh-hk": "zh-hant", "chinese (traditional)": "zh-hant",
            "no": "nb", "norwegian bokmål": "nb", "norwegian bokmal": "nb",
            "mongolian": "mn", "kazakh": "kk",
            "iw": "he", "in": "id",
        ]
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "_", with: "-")
        let canonical = aliases[key] ?? key
        let list = variant == .v3 ? allV3Languages : baseLanguages
        return list.first { $0.english.lowercased() == canonical || $0.code.lowercased() == canonical }
    }

    enum AdapterError: LocalizedError {
        case unsupportedLanguage(String, Variant)

        var errorDescription: String? {
            switch self {
            case let .unsupportedLanguage(name, variant):
                let label = variant == .v3 ? "Hy-MT3" : "HY-MT1.5"
                if Locale.preferredLanguages.first?.hasPrefix("zh") == true {
                    return "\(label) 不支持翻译为「\(name)」。请选择其他目标语言或翻译模型。"
                }
                return "\(label) does not support translation into \(name). Choose another language or translation model."
            }
        }
    }

    static func promptPrefix(target: String, source: String?, variant: Variant = .v15) throws -> String {
        guard let language = language(target, variant: variant) else {
            throw AdapterError.unsupportedLanguage(target, variant)
        }
        let sourceIsChinese = source.flatMap { Self.language($0, variant: variant) }?.isChinese == true
        if language.isChinese || sourceIsChinese {
            return "将以下文本翻译为\(language.chinese)，注意只需要输出翻译后的结果，不要额外解释：\n\n"
        }
        switch variant {
        case .v15:
            return "Translate the following segment into \(language.english), without additional explanation.\n\n"
        case .v3:
            return "Translate the following text into \(language.english). Note that you should only output the translated result without any additional explanation:\n\n"
        }
    }

    static func prompt(_ text: String, target: String, source: String?, variant: Variant = .v15) throws -> String {
        try promptPrefix(target: target, source: source, variant: variant) + text
    }

    static func translate(_ text: String, target: String, source: String?, model: ModelContainer,
                          variant: Variant = .v15, maxTokens: Int = 512) async throws -> String {
        let user = try prompt(text, target: target, source: source, variant: variant)
        let session = ChatSession(
            model,
            generateParameters: GenerateParameters(maxTokens: maxTokens, temperature: 0, repetitionPenalty: 1.05),
            additionalContext: ["add_generation_prompt": variant.addGenerationPrompt]
        )
        return try await session.respond(to: user)
    }
}
