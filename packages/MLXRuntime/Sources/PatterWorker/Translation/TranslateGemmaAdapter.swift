import Foundation
import MLX
import MLXLMCommon
import PatterLanguageKit
import Tokenizers

/// Dedicated adapter for Google's `TranslateGemma` model family (`translategemma-4b-it`, `12b-it`, `27b-it`):
/// - Detects TranslateGemma checkpoints via `patter-translation-adapter`, directory naming, or `chat_template.jinja` / `tokenizer_config.json`.
/// - Maps Patter language names, localized UI labels, and BCP-47 tags (`Simplified Chinese` / `Traditional Chinese`,
///   `Filipino` -> `fil-PH`, `Brazilian Portuguese` -> `pt-BR`, etc.) onto verified keys in TranslateGemma's Jinja `languages` dictionary.
/// - Builds TranslateGemma's structured `user` turn (`source_lang_code` / `target_lang_code`) compatible with
///   `TranslationEngine`'s prefix KV cache, zero-Jinja fast suffix tokenization, speculative verification, and dynamic batching.
enum TranslateGemmaAdapter {
    static let markerValue = "translategemma"

    enum AdapterError: LocalizedError {
        case unsupportedLanguage(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedLanguage(let name):
                if Locale.preferredLanguages.first?.hasPrefix("zh") == true {
                    return "TranslateGemma 不支持翻译为「\(name)」。请选择其他目标语言或翻译模型。"
                }
                return "TranslateGemma does not support translation into \(name). Choose another language or translation model."
            }
        }
    }

    /// Verified canonical language codes present in `google/translategemma-*-it`'s `chat_template.jinja` `languages` map.
    static let supportedCodes: Set<String> = [
        "aa", "ab", "af", "ak", "am", "an", "ar", "as", "az",
        "ba", "be", "bg", "bm", "bn", "bo", "br", "bs",
        "ca", "ce", "co", "cs", "cv", "cy",
        "da", "de", "dv", "dz",
        "ee", "el", "en", "en-GB", "en-US", "eo", "es", "et", "eu",
        "fa", "ff", "fi", "fil-PH", "fo", "fr", "fy",
        "ga", "gd", "gl", "gn", "gu", "gv",
        "ha", "he", "hi", "hr", "ht", "hu", "hy",
        "ia", "id", "ie", "ig", "ii", "ik", "io", "is", "it", "iu",
        "ja", "jv",
        "ka", "ki", "kk", "kk-Cyrl", "kl", "km", "kn", "ko", "ks", "ku", "kw", "ky",
        "la", "lb", "lg", "ln", "lo", "lt", "lu", "lv",
        "mg", "mi", "mk", "ml", "mn", "mr", "ms", "mt", "my",
        "nb", "nd", "ne", "nl", "nn", "no", "nr", "nv", "ny",
        "oc", "om", "or", "os",
        "pa", "pl", "ps", "pt", "pt-BR", "pt-PT",
        "qu",
        "rm", "rn", "ro", "ru", "rw",
        "sa", "sc", "sd", "se", "sg", "si", "sk", "sl", "sn", "so", "sq", "sr", "ss", "st", "su", "sv", "sw",
        "ta", "te", "tg", "th", "ti", "tk", "tl", "tn", "to", "tr", "ts", "tt",
        "ug", "uk", "ur", "uz",
        "ve", "vi", "vo",
        "wa", "wo",
        "xh",
        "yi", "yo",
        "za", "zh", "zh-Hans", "zh-Hant", "zh-TW", "zu",
    ]

    private static let nameToCode: [String: String] = [
        // Chinese & East Asian
        "chinese": "zh-Hans",
        "simplified chinese": "zh-Hans",
        "chinese (simplified)": "zh-Hans",
        "chinese, simplified": "zh-Hans",
        "mandarin": "zh-Hans",
        "mandarin chinese": "zh-Hans",
        "cmn": "zh-Hans",
        "cmn-hans": "zh-Hans",
        "zh-cn": "zh-Hans",
        "zh-sg": "zh-Hans",
        "中文": "zh-Hans",
        "简体中文": "zh-Hans",
        "普通话": "zh-Hans",
        "traditional chinese": "zh-Hant",
        "chinese (traditional)": "zh-Hant",
        "chinese, traditional": "zh-Hant",
        "cmn-hant": "zh-Hant",
        "zh-hk": "zh-Hant",
        "zh-mo": "zh-Hant",
        "zh-tr": "zh-Hant",
        "繁体中文": "zh-Hant",
        "繁體中文": "zh-Hant",
        "cantonese": "zh-Hant",
        "yue": "zh-Hant",
        "粤语": "zh-Hant",
        "粵語": "zh-Hant",
        "japanese": "ja", "日语": "ja", "日本語": "ja",
        "korean": "ko", "韩语": "ko", "한국어": "ko",

        // European & Americas
        "english": "en", "英语": "en",
        "british english": "en-GB", "american english": "en-US",
        "french": "fr", "法语": "fr", "français": "fr",
        "german": "de", "德语": "de", "deutsch": "de",
        "spanish": "es", "西班牙语": "es", "español": "es",
        "portuguese": "pt", "葡萄牙语": "pt", "português": "pt",
        "brazilian portuguese": "pt-BR", "european portuguese": "pt-PT",
        "italian": "it", "意大利语": "it", "italiano": "it",
        "dutch": "nl", "荷兰语": "nl", "nederlands": "nl",
        "russian": "ru", "俄语": "ru", "русский": "ru",
        "ukrainian": "uk", "乌克兰语": "uk",
        "polish": "pl", "波兰语": "pl",
        "czech": "cs", "捷克语": "cs",
        "slovak": "sk", "斯洛伐克语": "sk",
        "slovenian": "sl", "斯洛文尼亚语": "sl",
        "croatian": "hr", "克罗地亚语": "hr",
        "serbian": "sr", "塞尔维亚语": "sr",
        "bosnian": "bs",
        "bulgarian": "bg", "保加利亚语": "bg",
        "romanian": "ro", "罗马尼亚语": "ro",
        "hungarian": "hu", "匈牙利语": "hu",
        "greek": "el", "希腊语": "el",
        "swedish": "sv", "瑞典语": "sv",
        "danish": "da", "丹麦语": "da",
        "finnish": "fi", "芬兰语": "fi",
        "norwegian": "no", "挪威语": "no",
        "norwegian bokmål": "nb", "norwegian bokmal": "nb",
        "norwegian nynorsk": "nn",
        "icelandic": "is", "冰岛语": "is",
        "faroese": "fo",
        "lithuanian": "lt", "立陶宛语": "lt",
        "latvian": "lv", "拉脱维亚语": "lv",
        "estonian": "et", "爱沙尼亚语": "et",
        "irish": "ga", "爱尔兰语": "ga",
        "scottish gaelic": "gd", "苏格兰盖尔语": "gd",
        "welsh": "cy", "威尔士语": "cy",
        "breton": "br",
        "catalan": "ca", "加泰罗尼亚语": "ca",
        "galician": "gl", "加利西亚语": "gl",
        "basque": "eu", "巴斯克语": "eu",
        "maltese": "mt", "马耳他语": "mt",
        "luxembourgish": "lb", "卢森堡语": "lb",
        "albanian": "sq", "阿尔巴尼亚语": "sq",
        "macedonian": "mk", "马其顿语": "mk",
        "belarusian": "be", "白俄罗斯语": "be",
        "esperanto": "eo", "世界语": "eo",
        "latin": "la",
        "yiddish": "yi", "意第绪语": "yi",
        "western frisian": "fy", "frisian": "fy",
        "corsican": "co", "occitan": "oc", "aragonese": "an", "romansh": "rm", "sardinian": "sc", "walloon": "wa",

        // Middle East, Central & South Asia
        "arabic": "ar", "阿拉伯语": "ar", "العربية": "ar",
        "turkish": "tr", "土耳其语": "tr", "türkçe": "tr",
        "hebrew": "he", "iw": "he", "希伯来语": "he",
        "persian": "fa", "farsi": "fa", "波斯语": "fa",
        "kurdish": "ku", "库尔德语": "ku",
        "pashto": "ps", "普什图语": "ps",
        "armenian": "hy", "亚美尼亚语": "hy",
        "georgian": "ka", "格鲁吉亚语": "ka",
        "azerbaijani": "az", "阿塞拜疆语": "az",
        "kazakh": "kk", "arabic kazakh": "kk", "哈萨克语": "kk",
        "cyrillic kazakh": "kk-Cyrl",
        "uzbek": "uz", "乌兹别克语": "uz",
        "kyrgyz": "ky", "吉尔吉斯语": "ky",
        "turkmen": "tk", "土库曼语": "tk",
        "tajik": "tg", "塔吉克语": "tg",
        "tatar": "tt", "鞑靼语": "tt",
        "bashkir": "ba", "巴什基尔语": "ba",
        "uyghur": "ug", "维吾尔语": "ug",
        "mongolian": "mn", "traditional mongolian": "mn", "cyrillic mongolian": "mn", "蒙古语": "mn",
        "tibetan": "bo", "藏语": "bo",
        "hindi": "hi", "印地语": "hi",
        "urdu": "ur", "乌尔都语": "ur",
        "bengali": "bn", "bangla": "bn", "孟加拉语": "bn",
        "punjabi": "pa", "旁遮普语": "pa",
        "gujarati": "gu", "古吉拉特语": "gu",
        "marathi": "mr", "马拉地语": "mr",
        "tamil": "ta", "泰米尔语": "ta",
        "telugu": "te", "泰卢固语": "te",
        "kannada": "kn", "卡纳达语": "kn",
        "malayalam": "ml", "马拉雅拉姆语": "ml",
        "odia": "or", "oriya": "or", "奥里亚语": "or",
        "assamese": "as", "阿萨姆语": "as",
        "sindhi": "sd", "信德语": "sd",
        "sinhala": "si", "sinhalese": "si", "僧伽罗语": "si",
        "nepali": "ne", "尼泊尔语": "ne",
        "sanskrit": "sa", "梵语": "sa",
        "kashmiri": "ks", "divehi": "dv", "dzongkha": "dz",

        // Southeast Asia & Pacific
        "vietnamese": "vi", "越南语": "vi", "tiếng việt": "vi",
        "thai": "th", "泰语": "th",
        "indonesian": "id", "in": "id", "印尼语": "id",
        "malay": "ms", "马来语": "ms",
        "filipino": "fil-PH", "fil": "fil-PH", "菲律宾语": "fil-PH",
        "tagalog": "tl",
        "burmese": "my", "myanmar": "my", "缅甸语": "my",
        "khmer": "km", "central khmer": "km", "高棉语": "km",
        "lao": "lo", "老挝语": "lo",
        "javanese": "jv", "爪哇语": "jv",
        "sundanese": "su", "巽他语": "su",
        "maori": "mi",

        // Africa & Others
        "swahili": "sw", "斯瓦希里语": "sw",
        "afrikaans": "af", "南非荷兰语": "af",
        "amharic": "am", "阿姆哈拉语": "am",
        "somali": "so", "索马里语": "so",
        "hausa": "ha", "yoruba": "yo", "igbo": "ig", "zulu": "zu", "xhosa": "xh",
        "malagasy": "mg", "马达加斯加语": "mg",
        "haitian creole": "ht", "haitian": "ht", "海地克里奥尔语": "ht",
        "kinyarwanda": "rw", "shona": "sn", "chichewa": "ny", "oromo": "om", "tigrinya": "ti",
        "quechua": "qu", "guarani": "gn",
    ]

    private static let canonicalCaseByLower: [String: String] = Dictionary(
        uniqueKeysWithValues: supportedCodes.map { ($0.lowercased(), $0) }
    )

    /// Detects whether `directory` is a `TranslateGemma` checkpoint.
    static func isTranslateGemma(in directory: URL) -> Bool {
        let marker = directory.appending(path: "patter-translation-adapter")
        if let raw = try? String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           raw == markerValue {
            return true
        }
        if directory.lastPathComponent.lowercased().contains("translategemma") {
            return true
        }
        // Check lightweight chat_template.jinja (17 KB) before 1.1 MB tokenizer_config.json.
        for filename in ["chat_template.jinja", "tokenizer_config.json"] {
            let fileURL = directory.appending(path: filename)
            if let text = try? String(contentsOf: fileURL, encoding: .utf8),
               text.contains("source_lang_code"),
               text.contains("target_lang_code") {
                return true
            }
        }
        return false
    }

    /// Resolves a language name or BCP-47 tag to a guaranteed-valid `TranslateGemma` `lang_code`,
    /// or returns `nil` if the language is unknown.
    static func languageCode(
        for raw: String,
        script: TranslationTarget.ChineseScript? = nil
    ) -> String? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
        guard !cleaned.isEmpty else { return nil }
        let lower = cleaned.lowercased()

        let resolved: String? = {
            if let mapped = nameToCode[lower] {
                return mapped
            }
            if let exactCode = canonicalCaseByLower[lower] {
                return exactCode
            }
            // Strip regional subtag (e.g. `es-MX` -> `es`, `fr-CA` -> `fr`, `zh-CN` -> `zh-Hans`).
            if let dash = lower.firstIndex(of: "-") {
                let primary = String(lower[..<dash])
                if primary == "zh" {
                    return lower.contains("hant") || lower.contains("tw") || lower.contains("hk") || lower.contains("mo")
                        ? "zh-Hant"
                        : "zh-Hans"
                }
                if primary == "fil" { return "fil-PH" }
                if let mapped = nameToCode[primary] { return mapped }
                if let baseCode = canonicalCaseByLower[primary] { return baseCode }
            }
            return nil
        }()

        if let script, let resolved, resolved == "zh" || resolved.hasPrefix("zh-") {
            switch script {
            case .simplified: return "zh-Hans"
            case .traditional: return "zh-Hant"
            }
        }
        return resolved
    }

    private static func baseLanguage(_ code: String) -> String {
        if let dash = code.firstIndex(of: "-") {
            return String(code[..<dash]).lowercased()
        }
        return code.lowercased()
    }

    /// Builds TranslateGemma's structured user message (`source_lang_code` + `target_lang_code` + `text`).
    /// Source language defaults safely to `"en"` when automatic detection is ambiguous on short or mixed fragments,
    /// unless target itself is `"en"` (in which case `"zh-Hans"` is used so `source != target`).
    static func messages(
        text: String,
        source: String?,
        target: String,
        targetScript: TranslationTarget.ChineseScript? = nil
    ) throws -> (messages: [[String: any Sendable]], sourceCode: String, targetCode: String) {
        guard let targetCode = languageCode(for: target, script: targetScript) else {
            throw AdapterError.unsupportedLanguage(target)
        }
        let fallbackSource = targetCode.hasPrefix("en") ? "zh-Hans" : "en"
        let candidateSource = source.flatMap { languageCode(for: $0) }
        // Avoid prompting TranslateGemma with identical source & target (e.g. mixed-language speech
        // like "大家同意了 plus free lunch" whose dominant script matches target), while preserving
        // explicit Chinese script conversion (`zh-Hans` <-> `zh-Hant` / `zh-TW`).
        let sourceCode: String
        if let candidate = candidateSource {
            if candidate == targetCode
                || (baseLanguage(candidate) == baseLanguage(targetCode) && baseLanguage(targetCode) != "zh") {
                sourceCode = fallbackSource
            } else {
                sourceCode = candidate
            }
        } else {
            sourceCode = fallbackSource
        }
        let msg: [[String: any Sendable]] = [
            [
                "role": "user",
                "content": [
                    [
                        "type": "text",
                        "source_lang_code": sourceCode,
                        "target_lang_code": targetCode,
                        "text": text,
                    ]
                ],
            ]
        ]
        return (msg, sourceCode, targetCode)
    }

    /// Lightweight validation probe used by `patter-mlx-worker --validate mt` on Hub imports & local quantizations.
    static func validateProbe(model: ModelContainer) async throws {
        let (msgs, _, _) = try messages(text: "Bonjour.", source: "French", target: "English")
        try await model.perform { context in
            let tokens = try context.tokenizer.applyChatTemplate(messages: msgs)
            guard tokens.count > 8 else {
                throw AdapterError.unsupportedLanguage("English")
            }
            let cache = try context.model.newCache(parameters: nil)
            let input = LMInput(tokens: MLXArray(tokens.map(Int32.init)))
            _ = try context.model.prepare(input, cache: cache, state: nil, prefill: .init())
            eval(cache)
        }
    }
}
