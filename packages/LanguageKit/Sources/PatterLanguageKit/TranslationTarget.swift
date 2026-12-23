import Foundation

/// Model language and displayed writing system are independent. A legacy
/// "Chinese" preference keeps the model's original choice of characters.
public struct TranslationTarget: Sendable {
    public enum ChineseScript: String, Sendable { case simplified = "zh-Hans", traditional = "zh-Hant" }
    public let modelLanguage: String
    public let script: ChineseScript?

    public init(_ name: String) {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = value.lowercased().replacingOccurrences(of: "_", with: "-")
        switch code {
        case "simplified chinese", "chinese (simplified)", "chinese, simplified", "cmn-hans":
            script = .simplified
        case "traditional chinese", "chinese (traditional)", "chinese, traditional", "cmn-hant":
            script = .traditional
        case let tag where tag.hasPrefix("zh-"):
            let language = Locale.Language(identifier: tag)
            switch language.script?.identifier {
            case "Hant": script = .traditional
            case "Hans": script = .simplified
            default: script = nil
            }
        default:
            script = nil
        }
        let isChineseAlias = script != nil || code == "zh" || code == "chinese"
            || code == "cmn" || code == "mandarin" || code == "mandarin chinese"
        modelLanguage = isChineseAlias ? "Chinese" : value
    }

    public func display(_ translation: String) -> String {
        guard let script else { return translation }
        let transform = StringTransform(rawValue: script == .simplified ? "Traditional-Simplified" : "Simplified-Traditional")
        return translation.applyingTransform(transform, reverse: false) ?? translation
    }

    /// Strong evidence of Chinese speech/text allows direct conversion even
    /// when the utterance is short. Competing languages still require translation.
    public func chineseOriginal(_ text: String, language: String? = nil, observed: [String] = []) -> String? {
        guard script != nil else { return nil }
        let scan = LanguageDetection.scanScripts(in: text)
        guard scan.hasHan, !scan.hasEastAsianNonHan, !scan.hasForeignLettersForChinese else { return nil }
        let labels = observed + (language.map { [$0] } ?? [])
        guard labels.allSatisfy({ TranslationTarget($0).modelLanguage == "Chinese" }) else { return nil }
        if language == nil {
            guard Self.recognizesChinese(text) else { return nil }
        }
        return display(text)
    }

    /// MT may be skipped because the user understands several languages. In
    /// that case convert only confirmed Chinese passages (Japanese also uses Han).
    public func displayUnderstood(_ text: String, language: String?, observed: [String]) -> String {
        guard script != nil else { return text }
        if let value = chineseOriginal(text, language: language, observed: observed) { return value }
        let canonicalLabels = Set((observed + (language.map { [$0] } ?? [])).map(LanguageDetection.languageName))
        guard canonicalLabels.contains("chinese") else { return text }
        let scan = LanguageDetection.scanScripts(in: text)
        if !canonicalLabels.contains("japanese") && !scan.hasEastAsianNonHan {
            return display(text)
        }
        let ranges = LanguageDetection.sentenceRanges(in: text)
        var result = ""
        var last = text.startIndex
        for range in ranges {
            result += text[last..<range.lowerBound]
            let sentence = String(text[range])
            let sentenceScan = LanguageDetection.scanScripts(in: sentence)
            result += (!sentenceScan.hasEastAsianNonHan && Self.recognizesChinese(sentence)) ? display(sentence) : sentence
            last = range.upperBound
        }
        result += text[last...]
        return result
    }

    private static func recognizesChinese(_ text: String) -> Bool {
        LanguageDetection.hypothesisScore(for: "chinese", in: text) >= 0.90
    }
}
