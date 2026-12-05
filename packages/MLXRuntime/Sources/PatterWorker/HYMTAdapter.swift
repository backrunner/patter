import Foundation
import MLXLMCommon

/// Implements the translation interface of Tencent's HY-MT1.5-1.8B MLX conversion.
enum HYMTAdapter {
    struct Language {
        let code: String
        let english: String
        let chinese: String
        var isChinese: Bool { ["zh", "zh-Hant", "yue"].contains(code) }
    }

    private static let languages = [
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

    static func usesAdapter(in directory: URL) -> Bool {
        let marker = directory.appending(path: "patter-translation-adapter")
        return (try? Data(contentsOf: marker)) == Data("hy-mt1.5-1.8b".utf8)
    }

    static func language(_ name: String) -> Language? {
        let aliases = ["fil": "tl", "tagalog": "tl", "zh-hans": "zh", "simplified chinese": "zh",
                       "chinese (simplified)": "zh", "chinese (traditional)": "zh-hant"]
        let key = name.lowercased()
        let canonical = aliases[key] ?? key
        return languages.first { $0.english.lowercased() == canonical || $0.code.lowercased() == canonical }
    }

    enum AdapterError: LocalizedError {
        case unsupportedLanguage(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedLanguage(let name):
                if Locale.preferredLanguages.first?.hasPrefix("zh") == true {
                    return "HY-MT1.5 不支持翻译为「\(name)」。请选择其他目标语言或翻译模型。"
                }
                return "HY-MT1.5 does not support translation into \(name). Choose another language or translation model."
            }
        }
    }

    static func prompt(_ text: String, target: String, source: String?) throws -> String {
        guard let language = language(target) else { throw AdapterError.unsupportedLanguage(target) }
        if language.isChinese || source.flatMap(Self.language)?.isChinese == true {
            return "将以下文本翻译为\(language.chinese)，注意只需要输出翻译后的结果，不要额外解释：\n\n\(text)"
        }
        return "Translate the following segment into \(language.english), without additional explanation.\n\n\(text)"
    }

    static func translate(_ text: String, target: String, source: String?, model: ModelContainer,
                          maxTokens: Int = 512) async throws -> String {
        let user = try prompt(text, target: target, source: source)
        let session = ChatSession(model, generateParameters: GenerateParameters(maxTokens: maxTokens, temperature: 0, repetitionPenalty: 1.05),
                                  additionalContext: ["add_generation_prompt": false])
        return try await session.respond(to: user)
    }
}
