import Foundation
import NaturalLanguage
import PatterLanguageKit

enum LanguageDetection {
    private static let english = Locale(identifier: "en")
    // Reused on the worker's single serial request loop to avoid per-utterance NL object churn.
    private nonisolated(unsafe) static let recognizer = NLLanguageRecognizer()
    private nonisolated(unsafe) static let sentenceTokenizer = NLTokenizer(unit: .sentence)

    static func dominantName(_ text: String, threshold: Double = 0.90) -> String? {
        recognizer.reset()
        recognizer.processString(text)
        guard let hypothesis = recognizer.languageHypotheses(withMaximum: 1).first,
              hypothesis.value >= threshold else { return nil }
        let code = Locale(identifier: hypothesis.key.rawValue).language.languageCode?.identifier
        return code.flatMap { english.localizedString(forLanguageCode: $0) }
    }

    static func names(in text: String, reported: String?) -> [String] {
        var result = Set<String>()
        if let reported { result.insert(reported) }
        sentenceTokenizer.string = text
        for range in sentenceTokenizer.tokens(for: text.startIndex..<text.endIndex) {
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

    /// Returns true when the text and ASR evidence indicate the utterance is purely in `language`
    /// (including short CJK/Korean/Japanese/Latin replies such as "好的。" or "Okay.").
    static func isPurelyLanguage(_ language: String, detected: String?, text: String, names: [String]) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let expected = languageName(TranslationTarget(language).modelLanguage)
        let observed = Set(names.map { languageName(TranslationTarget($0).modelLanguage) })
        if !observed.isEmpty && !observed.isSubset(of: [expected]) { return false }
        if let detected, languageName(TranslationTarget(detected).modelLanguage) != expected { return false }
        // Reject unverified mixed-script text (e.g. a Chinese+English utterance where only one script was tagged).
        if hasMixedScripts(trimmed) { return false }
        // Strong Chinese script check (works even for 1–2 character replies like "好。" / "是的").
        if expected == "chinese" {
            let hasHan = trimmed.range(of: #"\p{sc=Han}"#, options: .regularExpression) != nil
            let hasKanaOrHangul = trimmed.range(of: #"[\p{sc=Hiragana}\p{sc=Katakana}\p{sc=Hangul}]"#, options: .regularExpression) != nil
            let hasOtherLetters = trimmed.range(of: #"[\p{L}&&[^\p{Han}]]"#, options: .regularExpression) != nil
            if hasHan && !hasKanaOrHangul && !hasOtherLetters {
                if let detected, languageName(TranslationTarget(detected).modelLanguage) == "chinese" { return true }
                if let dom = dominantName(trimmed, threshold: 0.80), languageName(dom) == "chinese" { return true }
            }
            return false
        }
        // Strong Japanese / Korean script checks for short utterances.
        if expected == "japanese" {
            let hasKana = trimmed.range(of: #"[\p{sc=Hiragana}\p{sc=Katakana}]"#, options: .regularExpression) != nil
            let hasOther = trimmed.range(of: #"[\p{L}&&[^\p{Han}\p{sc=Hiragana}\p{sc=Katakana}]]"#, options: .regularExpression) != nil
            if hasKana && !hasOther { return true }
        }
        if expected == "korean" {
            let hasHangul = trimmed.range(of: #"\p{sc=Hangul}"#, options: .regularExpression) != nil
            let hasOther = trimmed.range(of: #"[\p{L}&&[^\p{sc=Hangul}]]"#, options: .regularExpression) != nil
            if hasHangul && !hasOther { return true }
        }
        // If ASR explicitly reported the language and observed names agree (with no conflicting script):
        if let detected, languageName(TranslationTarget(detected).modelLanguage) == expected {
            if let dom = dominantName(trimmed, threshold: 0.80) {
                return languageName(dom) == expected
            }
            // Very short ASR-confirmed utterances (e.g. "Yes.", "Thanks!"): trust ASR label if non-empty letters.
            return trimmed.contains(where: \.isLetter)
        }
        // Fallback when ASR language is nil: require confident NL detection.
        if let dom = dominantName(trimmed, threshold: 0.85), languageName(dom) == expected {
            return observed.isEmpty || observed == [expected]
        }
        return false
    }

    static func languageName(_ value: String) -> String {
        let modelValue = TranslationTarget(value).modelLanguage
        let normalized = modelValue.count <= 3 ? english.localizedString(forLanguageCode: modelValue) ?? modelValue : modelValue
        return normalized.lowercased()
    }

    static func needsWholeTranslation(audioLanguages: Set<String>, understood: [String], located: Set<String>) -> Bool {
        let foreign = Set(audioLanguages.map(languageName)).subtracting(understood.map(languageName))
        return !foreign.isSubset(of: Set(located.map(languageName)))
    }
}
