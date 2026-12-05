import Foundation
import NaturalLanguage

enum LanguageDetection {
    private static let english = Locale(identifier: "en")

    static func dominantName(_ text: String) -> String? {
        let detector = NLLanguageRecognizer()
        detector.processString(text)
        guard let hypothesis = detector.languageHypotheses(withMaximum: 1).first,
              hypothesis.value >= 0.90 else { return nil }
        let code = Locale(identifier: hypothesis.key.rawValue).language.languageCode?.identifier
        return code.flatMap { english.localizedString(forLanguageCode: $0) }
    }

    static func names(in text: String, reported: String?) -> [String] {
        var result = Set<String>()
        if let reported { result.insert(reported) }
        let sentences = NLTokenizer(unit: .sentence)
        sentences.string = text
        for range in sentences.tokens(for: text.startIndex..<text.endIndex) {
            if let name = dominantName(String(text[range])) { result.insert(name) }
        }
        // Sentence boundaries alone miss code-switching within an utterance.
        for match in text.matches(of: /[\p{Latin}]+(?:[ '\-]+[\p{Latin}]+)*|[\p{Han}\p{Hiragana}\p{Katakana}]+|[\p{Hangul}]+|[\p{Cyrillic}]+|[\p{Arabic}]+/) {
            let run = String(match.output)
            if run.count >= 4, let name = dominantName(run) { result.insert(name) }
        }
        return result.sorted()
    }

    static func confidentSingleLanguage(_ text: String) -> String? {
        guard text.filter(\.isLetter).count >= 12, !hasMixedScripts(text),
              let dominant = dominantName(text), names(in: text, reported: nil) == [dominant] else { return nil }
        return dominant
    }

    private static func hasMixedScripts(_ text: String) -> Bool {
        let latin = text.range(of: #"\p{Latin}{2,}"#, options: .regularExpression) != nil
        let nonLatin = text.range(of: #"[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}\p{Cyrillic}\p{Arabic}]"#, options: .regularExpression) != nil
        return latin && nonLatin
    }

    static func canSkip(understood: [String], detected: String?, text: String, names: [String]) -> Bool {
        guard text.count >= 12, !names.isEmpty, let dominant = dominantName(text) else { return false }
        let known = Set(understood.map(languageName))
        let observed = Set(names.map(languageName))
        guard known.contains(languageName(dominant)), observed.isSubset(of: known),
              detected.map({ known.contains(languageName($0)) }) ?? (observed.count > 1) else { return false }
        // Preserve ambiguous foreign phrases until both scripts are accounted for.
        return !(hasMixedScripts(text) && observed.count == 1)
    }

    static func languageName(_ value: String) -> String {
        let normalized = value.count <= 3 ? english.localizedString(forLanguageCode: value) ?? value : value
        return normalized.lowercased()
    }

    static func needsWholeTranslation(audioLanguages: Set<String>, understood: [String], located: Set<String>) -> Bool {
        let foreign = Set(audioLanguages.map(languageName)).subtracting(understood.map(languageName))
        return !foreign.isSubset(of: Set(located.map(languageName)))
    }
}
