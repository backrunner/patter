import Foundation
import NaturalLanguage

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
        case "simplified chinese", "chinese (simplified)", "chinese, simplified": script = .simplified
        case "traditional chinese", "chinese (traditional)", "chinese, traditional": script = .traditional
        case let tag where tag.hasPrefix("zh-"):
            let language = Locale.Language(identifier: tag)
            switch language.script?.identifier {
            case "Hant": script = .traditional
            case "Hans": script = .simplified
            default: script = nil
            }
        default: script = nil
        }
        modelLanguage = script != nil || code == "zh" || code == "chinese" ? "Chinese" : value
    }

    public func display(_ translation: String) -> String {
        guard let script else { return translation }
        let transform = StringTransform(rawValue: script == .simplified ? "Traditional-Simplified" : "Simplified-Traditional")
        return translation.applyingTransform(transform, reverse: false) ?? translation
    }

    /// Strong evidence of Chinese speech/text allows direct conversion even
    /// when the utterance is short. Competing languages still require translation.
    public func chineseOriginal(_ text: String, language: String? = nil, observed: [String] = []) -> String? {
        guard script != nil, text.range(of: #"\p{sc=Han}"#, options: .regularExpression) != nil else { return nil }
        let labels = observed + (language.map { [$0] } ?? [])
        guard labels.allSatisfy({ TranslationTarget($0).modelLanguage == "Chinese" }),
              text.range(of: #"[\p{L}&&[^\p{Han}]]"#, options: .regularExpression) == nil else { return nil }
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
        let labels = Set((observed + (language.map { [$0] } ?? [])).map { TranslationTarget($0).modelLanguage })
        guard labels.contains("Chinese") else { return text }
        let eastAsianMix = #"[\p{sc=Hiragana}\p{sc=Katakana}\p{sc=Hangul}]"#
        if labels.isSubset(of: ["Chinese", "English"]),
           text.range(of: eastAsianMix, options: .regularExpression) == nil { return display(text) }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var result = ""
        var last = text.startIndex
        for range in tokenizer.tokens(for: text.startIndex..<text.endIndex) {
            result += text[last..<range.lowerBound]
            let sentence = String(text[range])
            let hasOtherScript = sentence.range(of: eastAsianMix, options: .regularExpression) != nil
            result += !hasOtherScript && Self.recognizesChinese(sentence) ? display(sentence) : sentence
            last = range.upperBound
        }
        result += text[last...]
        return result
    }

    private static func recognizesChinese(_ text: String) -> Bool {
        let detector = NLLanguageRecognizer()
        detector.processString(text)
        guard let best = detector.languageHypotheses(withMaximum: 1).first, best.value >= 0.9 else { return false }
        return Locale.Language(identifier: best.key.rawValue).languageCode?.identifier == "zh"
    }
}
