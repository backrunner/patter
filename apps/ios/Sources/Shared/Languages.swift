import Foundation
import PatterLanguageKit

struct Language: Hashable, Codable, Identifiable, Sendable {
    let code: String
    var id: String { code }
    init(_ code: String) {
        switch code {
        case "zh": self.code = "zh-Hans"
        case "tl": self.code = "fil"
        default: self.code = code
        }
    }

    static let all = [
        "zh-Hans","zh-Hant","en","ja","ko","yue","fr","es","pt","it","de","tr","ru","ar","th",
        "vi","ms","id","fil","hi","pl","cs","nl","km","my","fa","gu","ur","te","mr","he","bn",
        "ta","uk","bo","kk","mn","ug","da","el","fi","hu","ro","sv"
    ].map(Language.init)
    static let chinese = Self("zh-Hans")
    static let english = Self("en")
    static let japanese = Self("ja")

    var title: String {
        switch code {
        case "zh-Hans": return l("Simplified Chinese", "简体中文")
        case "zh-Hant": return l("Traditional Chinese", "繁體中文")
        case "yue": return l("Cantonese", "粤语")
        default: return Locale.current.localizedString(forLanguageCode: code)?.localizedCapitalized ?? englishName
        }
    }
    var short: String {
        switch code {
        case "zh-Hans": return l("Chinese", "中文")
        case "zh-Hant": return l("Traditional", "繁體中文")
        default: return title
        }
    }
    var englishName: String {
        switch code {
        case "zh-Hans": return "Simplified Chinese"
        case "zh-Hant": return "Traditional Chinese"
        case "yue": return "Cantonese"
        case "fil": return "Filipino"
        case "my": return "Burmese"
        case "fa": return "Persian"
        default: return Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code
        }
    }
    var modelName: String { script == nil ? englishName : code }
    var script: TranslationTarget.ChineseScript? { TranslationTarget(code).script }
    var nativeName: String { Locale(identifier: code).localizedString(forLanguageCode: code) ?? title }
    var locale: Locale.Language { Locale.Language(identifier: code) }
    var speechID: String {
        switch code {
        case "zh-Hans": return "zh-CN"
        case "zh-Hant": return "zh-TW"
        case "yue": return "zh-HK"
        case "en": return "en-US"
        case "pt": return "pt-BR"
        case "es": return "es-ES"
        default:
            let region = Locale.Language(identifier: locale.maximalIdentifier).region?.identifier
            return region.map { code + "-" + $0 } ?? code
        }
    }
    func matches(_ query: String) -> Bool {
        query.trimmed.isEmpty || [title, englishName, nativeName, code].contains { $0.localizedStandardContains(query.trimmed) }
    }
}

struct LanguagePair: Codable, Equatable, Hashable, Sendable {
    var from: Language = .chinese
    var to: Language = .japanese
    var reversed: Self { .init(from: to, to: from) }
    var convertsChineseScript: Bool { from.script != nil && to.script != nil }

    mutating func select(_ language: Language, source: Bool) {
        if (source ? to : from) == language { self = reversed }
        else if source { from = language } else { to = language }
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
