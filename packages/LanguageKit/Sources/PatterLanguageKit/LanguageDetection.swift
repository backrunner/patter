import Foundation
import NaturalLanguage

public enum LanguageDetection {
    public enum ScriptFamily: Hashable, Sendable {
        case latin
        case han
        case kana
        case hangul
        case cyrillic
        case arabic
        case devanagari
        case thai
        case greek
        case hebrew
    }

    private static let english = Locale(identifier: "en")
    private static let lock = NSLock()
    private nonisolated(unsafe) static let recognizer = NLLanguageRecognizer()
    private nonisolated(unsafe) static let sentenceTokenizer = NLTokenizer(unit: .sentence)

    private static let latinWordRunRegex = try! NSRegularExpression(pattern: #"\p{Latin}+(?:[ '\-]\p{Latin}+)*"#)
    private static let scriptRunRegex = try! NSRegularExpression(
        pattern: #"\p{Latin}+(?:[ '\-]\p{Latin}+)*|[\p{sc=Han}\p{sc=Hiragana}\p{sc=Katakana}]+|\p{sc=Hangul}+|\p{sc=Cyrillic}+|\p{sc=Arabic}+|\p{sc=Devanagari}+|\p{sc=Thai}+|\p{sc=Greek}+|\p{sc=Hebrew}+"#
    )
    private static let pureHanRunRegex = try! NSRegularExpression(pattern: #"\p{sc=Han}{4,}"#)
    private static let clauseSplitSet = CharacterSet(charactersIn: ",;:—–，；：、()[]（）「」『』")

    private static let cyrillicLanguages: Set<String> = [
        "russian", "ukrainian", "bulgarian", "serbian", "belarusian", "macedonian",
        "kazakh", "kyrgyz", "mongolian", "tajik", "tatar", "bashkir",
        "cyrillic kazakh", "cyrillic mongolian",
    ]
    private static let arabicLanguages: Set<String> = [
        "arabic", "persian", "urdu", "uyghur", "pashto", "sindhi",
        "central kurdish", "arabic kazakh",
    ]
    private static let devanagariLanguages: Set<String> = [
        "hindi", "marathi", "nepali", "sanskrit",
    ]
    private static let nonLatinOnlyLanguages: Set<String> = [
        "chinese", "cantonese", "japanese", "korean",
        "russian", "ukrainian", "bulgarian", "belarusian", "macedonian",
        "arabic", "persian", "urdu", "uyghur", "pashto",
        "thai", "greek", "hebrew",
        "hindi", "marathi", "nepali", "sanskrit",
        "bengali", "tamil", "telugu", "gujarati", "kannada", "malayalam",
        "punjabi", "odia", "assamese", "sinhala", "khmer", "burmese", "lao",
        "georgian", "armenian", "amharic", "tibetan",
    ]

    public static func dominantName(_ text: String, threshold: Double = 0.90) -> String? {
        lock.withLock {
            recognizer.reset()
            recognizer.processString(text)
            guard let hypothesis = recognizer.languageHypotheses(withMaximum: 1).first,
                  hypothesis.value >= threshold else { return nil }
            let code = Locale(identifier: hypothesis.key.rawValue).language.languageCode?.identifier
            return code.flatMap { english.localizedString(forLanguageCode: $0) }
        }
    }

    private static func hypothesisScore(for canonicalLanguage: String, in text: String) -> Double {
        lock.withLock {
            recognizer.reset()
            recognizer.processString(text)
            var best = 0.0
            for (lang, score) in recognizer.languageHypotheses(withMaximum: 4) {
                let code = Locale(identifier: lang.rawValue).language.languageCode?.identifier
                if let name = code.flatMap({ english.localizedString(forLanguageCode: $0) }),
                   languageName(name) == canonicalLanguage {
                    best = max(best, score)
                }
            }
            return best
        }
    }

    private static func sentences(in text: String) -> [String] {
        lock.withLock {
            sentenceTokenizer.string = text
            return sentenceTokenizer.tokens(for: text.startIndex..<text.endIndex).map { String(text[$0]) }
        }
    }

    private static func matches(of regex: NSRegularExpression, in text: String) -> [String] {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        return regex.matches(in: text, range: range).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }
    }

    public static func scriptFamilies(in text: String) -> Set<ScriptFamily> {
        var families = Set<ScriptFamily>()
        if text.range(of: #"\p{Latin}{2,}"#, options: .regularExpression) != nil { families.insert(.latin) }
        if text.range(of: #"\p{sc=Han}"#, options: .regularExpression) != nil { families.insert(.han) }
        if text.range(of: #"[\p{L}&&[\p{sc=Hiragana}\p{sc=Katakana}]]"#, options: .regularExpression) != nil { families.insert(.kana) }
        if text.range(of: #"[\p{L}&&\p{sc=Hangul}]"#, options: .regularExpression) != nil { families.insert(.hangul) }
        if text.range(of: #"[\p{L}&&\p{sc=Cyrillic}]"#, options: .regularExpression) != nil { families.insert(.cyrillic) }
        if text.range(of: #"[\p{L}&&\p{sc=Arabic}]"#, options: .regularExpression) != nil { families.insert(.arabic) }
        if text.range(of: #"[\p{L}&&\p{sc=Devanagari}]"#, options: .regularExpression) != nil { families.insert(.devanagari) }
        if text.range(of: #"[\p{L}&&\p{sc=Thai}]"#, options: .regularExpression) != nil { families.insert(.thai) }
        if text.range(of: #"[\p{L}&&\p{sc=Greek}]"#, options: .regularExpression) != nil { families.insert(.greek) }
        if text.range(of: #"[\p{L}&&\p{sc=Hebrew}]"#, options: .regularExpression) != nil { families.insert(.hebrew) }
        return families
    }

    public static func hasMixedScripts(_ text: String, allowHanWithKana: Bool = false) -> Bool {
        var families = scriptFamilies(in: text)
        if allowHanWithKana && families.contains(.han) && families.contains(.kana) {
            families.remove(.han)
        }
        return families.count > 1
    }

    public static func hasUnaccountedScript(in text: String, allowedLanguages: Set<String>) -> Bool {
        let normalized = Set(allowedLanguages.map(languageName))
        let families = scriptFamilies(in: text)
        for family in families {
            switch family {
            case .kana:
                if !normalized.contains("japanese") { return true }
            case .hangul:
                if !normalized.contains("korean") { return true }
            case .thai:
                if !normalized.contains("thai") { return true }
            case .greek:
                if !normalized.contains("greek") { return true }
            case .hebrew:
                if !normalized.contains("hebrew") { return true }
            case .han:
                if normalized.isDisjoint(with: ["chinese", "cantonese", "japanese"]) { return true }
            case .cyrillic:
                if normalized.isDisjoint(with: cyrillicLanguages) { return true }
            case .arabic:
                if normalized.isDisjoint(with: arabicLanguages) { return true }
            case .devanagari:
                if normalized.isDisjoint(with: devanagariLanguages) { return true }
            case .latin:
                if !normalized.contains(where: { !nonLatinOnlyLanguages.contains($0) }) { return true }
            }
        }
        return false
    }

    public static func names(in text: String, reported: String?) -> [String] {
        var result = Set<String>()
        if let reported { result.insert(reported) }

        // Unambiguous single-language scripts catch even 1-3 char switches (e.g. "はい", "네").
        let families = scriptFamilies(in: text)
        if families.contains(.kana) { result.insert("Japanese") }
        if families.contains(.hangul) { result.insert("Korean") }
        if families.contains(.thai) { result.insert("Thai") }
        if families.contains(.greek) { result.insert("Greek") }
        if families.contains(.hebrew) { result.insert("Hebrew") }

        for sentence in sentences(in: text) {
            if let name = dominantName(sentence) { result.insert(name) }
            // Clause boundaries often mark intra-sentential language switches (e.g. "Wait a second, c'est trop cher").
            let clauses = sentence.components(separatedBy: clauseSplitSet)
            if clauses.count > 1 {
                for rawClause in clauses {
                    let clause = rawClause.trimmingCharacters(in: .whitespacesAndNewlines)
                    if clause.filter(\.isLetter).count >= 4, let name = dominantName(clause, threshold: 0.92) {
                        result.insert(name)
                    }
                }
            }
        }

        // Script runs isolate cross-script code-switching inside a single sentence.
        let runs = matches(of: scriptRunRegex, in: text)
        for run in runs {
            if run.count >= 4, let name = dominantName(run) { result.insert(name) }
        }
        // If a real script family is still unaccounted for (e.g. a short 2-word English greeting
        // like "Hello everyone." beside Chinese), allow a slightly softer confidence threshold on
        // that isolated script run without loosening monolingual detection.
        if hasUnaccountedScript(in: text, allowedLanguages: result) {
            for run in runs where run.filter(\.isLetter).count >= 6 {
                if let name = dominantName(run, threshold: 0.55) { result.insert(name) }
            }
        }

        // Pure Han runs >= 4 chars catch Chinese+Japanese code-switching without breaking Japanese kanji compounds.
        if families.contains(.han) && families.contains(.kana) {
            for run in matches(of: pureHanRunRegex, in: text) {
                if let name = dominantName(run, threshold: 0.95) {
                    result.insert(name)
                }
            }
        }

        // Sliding 3-word windows catch unpunctuated same-script Latin switches (e.g. English + Spanish/French).
        if families.contains(.latin) {
            for run in matches(of: latinWordRunRegex, in: text) {
                let words = run.split(whereSeparator: \.isWhitespace).map(String.init)
                guard words.count >= 4 else { continue }
                for start in 0...(words.count - 3) {
                    let window = words[start..<(start + 3)].joined(separator: " ")
                    guard window.filter(\.isLetter).count >= 10 else { continue }
                    if let name = dominantName(window, threshold: 0.95) {
                        result.insert(name)
                    }
                }
            }
        }

        return result.sorted()
    }

    public static func confidentSingleLanguage(_ text: String) -> String? {
        guard text.filter(\.isLetter).count >= 12,
              let dominant = dominantName(text) else { return nil }
        let canonical = languageName(dominant)
        guard !hasMixedScripts(text, allowHanWithKana: canonical == "japanese"),
              !hasUnaccountedScript(in: text, allowedLanguages: [canonical]),
              names(in: text, reported: nil) == [dominant] else { return nil }
        return dominant
    }

    public static func canSkip(understood: [String], detected: String?, text: String, names: [String]) -> Bool {
        let known = Set(understood.map(languageName))
        guard !known.isEmpty else { return false }
        // Short utterances purely in any understood language (e.g. "Okay!", "はい。") skip MT immediately.
        if known.contains(where: { isPurelyLanguage($0, detected: detected, text: text, names: names) }) {
            return true
        }
        guard text.count >= 12, !names.isEmpty, let dominant = dominantName(text) else { return false }
        let observed = Set(names.map(languageName))
        guard known.contains(languageName(dominant)), observed.isSubset(of: known),
              detected.map({ known.contains(languageName($0)) }) ?? (observed.count > 1) else { return false }
        if hasUnaccountedScript(in: text, allowedLanguages: observed) || hasUnaccountedScript(in: text, allowedLanguages: known) {
            return false
        }
        // Preserve ambiguous foreign phrases until every present script is accounted for.
        return !(hasMixedScripts(text, allowHanWithKana: observed.contains("japanese")) && observed.count == 1)
    }

    /// Returns true when the text and ASR evidence indicate the utterance is purely in `language`
    /// (including short CJK/Korean/Japanese/Latin replies such as "好的。" or "Okay.").
    public static func isPurelyLanguage(_ language: String, detected: String?, text: String, names: [String]) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let expected = languageName(TranslationTarget(language).modelLanguage)
        let observed = Set(names.map { languageName(TranslationTarget($0).modelLanguage) })
        if !observed.isEmpty && !observed.isSubset(of: [expected]) { return false }
        if let detected, languageName(TranslationTarget(detected).modelLanguage) != expected { return false }
        if hasUnaccountedScript(in: trimmed, allowedLanguages: [expected]) { return false }
        if hasMixedScripts(trimmed, allowHanWithKana: expected == "japanese") { return false }

        // Strong Chinese script check (works even for 1-2 character replies like "好。" / "是的").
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

        // Japanese check: allow short pure-kana replies, but guard against Chinese+Japanese mixtures (Han + Kana).
        if expected == "japanese" {
            let hasKana = trimmed.range(of: #"[\p{L}&&[\p{sc=Hiragana}\p{sc=Katakana}]]"#, options: .regularExpression) != nil
            let hasHan = trimmed.range(of: #"\p{sc=Han}"#, options: .regularExpression) != nil
            let hasOther = trimmed.range(of: #"[\p{L}&&[^\p{sc=Han}\p{sc=Hiragana}\p{sc=Katakana}]]"#, options: .regularExpression) != nil
            guard hasKana && !hasOther else { return false }
            if !hasHan { return true }
            for run in matches(of: pureHanRunRegex, in: trimmed) {
                if let dom = dominantName(run, threshold: 0.95), languageName(dom) == "chinese" {
                    return false
                }
            }
            if let dom = dominantName(trimmed, threshold: 0.80) {
                return languageName(dom) == "japanese"
            }
            // Mixed Han+Kana with ambiguous overall NL score (e.g. "今天天气很好ですね"): reject if Chinese signal is notable.
            if hypothesisScore(for: "chinese", in: trimmed) >= 0.30 { return false }
            return trimmed.filter(\.isLetter).count <= 12
        }

        if expected == "korean" {
            let hasHangul = trimmed.range(of: #"[\p{L}&&\p{sc=Hangul}]"#, options: .regularExpression) != nil
            let hasOther = trimmed.range(of: #"[\p{L}&&[^\p{sc=Hangul}]]"#, options: .regularExpression) != nil
            if hasHangul && !hasOther { return true }
        }

        let letterCount = trimmed.filter(\.isLetter).count
        let wordCount = trimmed.split(whereSeparator: \.isWhitespace).count

        // If ASR explicitly reported the language and observed names agree:
        if let detected, languageName(TranslationTarget(detected).modelLanguage) == expected {
            if let dom = dominantName(trimmed, threshold: 0.80) {
                return languageName(dom) == expected
            }
            // Only trust unconfirmed ASR labels on genuinely short utterances (e.g. "Yes.", "Thanks!").
            // Longer mixed same-script utterances (e.g. English + Spanish) yield low NL confidence and must NOT be skipped.
            return letterCount > 0 && letterCount <= 12 && wordCount <= 2
        }

        // Fallback when ASR language is nil: require confident NL detection.
        if let dom = dominantName(trimmed, threshold: 0.85), languageName(dom) == expected {
            return observed.isEmpty || observed == [expected]
        }
        return false
    }

    public static func languageName(_ value: String) -> String {
        let modelValue = TranslationTarget(value).modelLanguage
        let parts = modelValue.split(separator: "-")
        let base = parts.first.map(String.init) ?? modelValue
        let normalized = base.count <= 3 ? english.localizedString(forLanguageCode: base) ?? modelValue : modelValue
        return normalized.lowercased()
    }

    public static func needsWholeTranslation(audioLanguages: Set<String>, understood: [String], located: Set<String>) -> Bool {
        let foreign = Set(audioLanguages.map(languageName)).subtracting(understood.map(languageName))
        return !foreign.isSubset(of: Set(located.map(languageName)))
    }
}
