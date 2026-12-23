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

    struct ScriptScan {
        var families = Set<ScriptFamily>()
        var totalLetterCount = 0
        var hanCount = 0
        var kanaCount = 0
        var hangulCount = 0
        var latinCount = 0
        var maxLatinRun = 0
        var onlyUppercaseASCIILatin = true

        var hasHan: Bool { hanCount > 0 }
        var hasKana: Bool { kanaCount > 0 }
        var hasHangul: Bool { hangulCount > 0 }
        var hasEastAsianNonHan: Bool { kanaCount > 0 || hangulCount > 0 }
        /// True when letters outside Han exist, allowing at most one isolated uppercase ASCII letter
        /// (e.g. "T恤", "A座", "B超", "5G") alongside >= 2 Han characters.
        var hasForeignLettersForChinese: Bool {
            let nonHan = totalLetterCount - hanCount
            if nonHan == 0 { return false }
            if nonHan == latinCount && maxLatinRun == 1 && onlyUppercaseASCIILatin && hanCount >= latinCount * 2 {
                return false
            }
            return true
        }
    }

    private static let english = Locale(identifier: "en")
    static let lock = NSLock()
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

    @inline(__always)
    private static func isUnicodeLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func classifyScalar(_ scalar: Unicode.Scalar) -> ScriptFamily? {
        let v = scalar.value
        if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) {
            return .latin
        }
        guard isUnicodeLetter(scalar) else { return nil }
        switch v {
        case 0x00AA, 0x00BA, 0x00C0...0x00D6, 0x00D8...0x00F6, 0x00F8...0x02AF,
             0x1D00...0x1DBF, 0x1E00...0x1EFF, 0x2071, 0x207F, 0x2090...0x209C,
             0x212A...0x212B, 0x2C60...0x2C7F, 0xA720...0xA7FF, 0xAB30...0xAB6F,
             0xFB00...0xFB06, 0xFF21...0xFF3A, 0xFF41...0xFF5A:
            return .latin
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF,
             0x2E80...0x2EFF, 0x2F00...0x2FDF, 0x3005...0x3007, 0x3021...0x3029, 0x3038...0x303B,
             0x20000...0x2FA1F, 0x30000...0x323AF:
            return .han
        case 0x3041...0x309F, 0x30A1...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F, 0x1B000...0x1B16F:
            return .kana
        case 0x1100...0x11FF, 0x3131...0x318E, 0xA960...0xA97C, 0xAC00...0xD7A3, 0xD7B0...0xD7FB, 0xFFA0...0xFFDC:
            return .hangul
        case 0x0400...0x052F, 0x1C80...0x1C8F, 0x2DE0...0x2DFF, 0xA640...0xA69F:
            return .cyrillic
        case 0x0600...0x06FF, 0x0750...0x077F, 0x0870...0x08FF, 0xFB50...0xFDFF, 0xFE70...0xFEFF:
            return .arabic
        case 0x0900...0x097F, 0xA8E0...0xA8FF:
            return .devanagari
        case 0x0E01...0x0E3A, 0x0E40...0x0E5B:
            return .thai
        case 0x0370...0x03FF, 0x1F00...0x1FFF:
            return .greek
        case 0x0591...0x05F4, 0xFB1D...0xFB4F:
            return .hebrew
        default:
            return nil
        }
    }

    static func scanScripts(in text: String) -> ScriptScan {
        var scan = ScriptScan()
        var currentLatinRun = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            let isLetter = (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) || isUnicodeLetter(scalar)
            guard isLetter else {
                currentLatinRun = 0
                continue
            }
            scan.totalLetterCount += 1
            if let family = classifyScalar(scalar) {
                switch family {
                case .latin:
                    scan.latinCount += 1
                    currentLatinRun += 1
                    if currentLatinRun > scan.maxLatinRun {
                        scan.maxLatinRun = currentLatinRun
                        if currentLatinRun >= 2 {
                            scan.families.insert(.latin)
                        }
                    }
                    if !(0x0041...0x005A).contains(v) {
                        scan.onlyUppercaseASCIILatin = false
                    }
                case .han:
                    currentLatinRun = 0
                    scan.hanCount += 1
                    scan.families.insert(.han)
                case .kana:
                    currentLatinRun = 0
                    scan.kanaCount += 1
                    scan.families.insert(.kana)
                case .hangul:
                    currentLatinRun = 0
                    scan.hangulCount += 1
                    scan.families.insert(.hangul)
                default:
                    currentLatinRun = 0
                    scan.families.insert(family)
                }
            } else {
                currentLatinRun = 0
            }
        }
        return scan
    }

    private static func localizedDisplayName(for hypothesis: NLLanguage) -> String? {
        let raw = hypothesis.rawValue
        let code = Locale(identifier: raw).language.languageCode?.identifier ?? raw
        switch code {
        case "nb", "nn", "no":
            return "Norwegian"
        case "tl", "fil":
            return "Filipino"
        case "cmn", "zh":
            return "Chinese"
        default:
            return english.localizedString(forLanguageCode: code)
        }
    }

    /// Sums NLLanguageRecognizer probabilities grouped by canonical display name so script/dialect
    /// splits (e.g. `zh-Hans` + `zh-Hant` -> `"Chinese"`, `nb` + `nn` -> `"Norwegian"`) are not penalized.
    private static func groupedHypotheses(in text: String, maxCount: Int = 6) -> [(name: String, score: Double)] {
        lock.withLock {
            recognizer.reset()
            recognizer.processString(text)
            var totals: [String: Double] = [:]
            for (lang, score) in recognizer.languageHypotheses(withMaximum: maxCount) {
                if let name = localizedDisplayName(for: lang) {
                    totals[name, default: 0.0] += score
                }
            }
            return totals.map { ($0.key, $0.value) }.sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.name < $1.name
            }
        }
    }

    public static func dominantName(_ text: String, threshold: Double = 0.90) -> String? {
        guard let best = groupedHypotheses(in: text, maxCount: 6).first,
              best.score >= threshold else { return nil }
        return best.name
    }

    static func hypothesisScore(for canonicalLanguage: String, in text: String) -> Double {
        var total = 0.0
        for (name, score) in groupedHypotheses(in: text, maxCount: 6) where languageName(name) == canonicalLanguage {
            total += score
        }
        return total
    }

    private static func understoodHypothesisMass(for known: Set<String>, in text: String) -> Double {
        var total = 0.0
        for (name, score) in groupedHypotheses(in: text, maxCount: 6) where known.contains(languageName(name)) {
            total += score
        }
        return total
    }

    static func sentenceRanges(in text: String) -> [Range<String.Index>] {
        lock.withLock {
            sentenceTokenizer.string = text
            return sentenceTokenizer.tokens(for: text.startIndex..<text.endIndex)
        }
    }

    private static func sentences(in text: String) -> [String] {
        sentenceRanges(in: text).map { String(text[$0]) }
    }

    private static func matches(of regex: NSRegularExpression, in text: String) -> [String] {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        return regex.matches(in: text, range: range).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }
    }

    public static func scriptFamilies(in text: String) -> Set<ScriptFamily> {
        scanScripts(in: text).families
    }

    public static func hasMixedScripts(_ text: String, allowHanWithKana: Bool = false) -> Bool {
        var families = scanScripts(in: text).families
        if allowHanWithKana && families.contains(.han) && families.contains(.kana) {
            families.remove(.han)
        }
        return families.count > 1
    }

    public static func hasUnaccountedScript(in text: String, allowedLanguages: Set<String>) -> Bool {
        hasUnaccountedScript(scan: scanScripts(in: text), allowedLanguages: allowedLanguages)
    }

    private static func hasUnaccountedScript(scan: ScriptScan, allowedLanguages: Set<String>) -> Bool {
        let normalized = Set(allowedLanguages.map(languageName))
        for family in scan.families {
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
        let scan = scanScripts(in: text)
        let families = scan.families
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
                    if scanScripts(in: clause).totalLetterCount >= 4,
                       let name = dominantName(clause, threshold: 0.92) {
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
        if hasUnaccountedScript(scan: scan, allowedLanguages: result) {
            for run in runs where scanScripts(in: run).totalLetterCount >= 6 {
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
                    guard scanScripts(in: window).totalLetterCount >= 10 else { continue }
                    if let name = dominantName(window, threshold: 0.95) {
                        result.insert(name)
                    }
                }
            }
        }

        return result.sorted()
    }

    public static func confidentSingleLanguage(_ text: String) -> String? {
        let scan = scanScripts(in: text)
        guard scan.totalLetterCount >= 12,
              let dominant = dominantName(text) else { return nil }
        let canonical = languageName(dominant)
        var families = scan.families
        if canonical == "japanese" && families.contains(.han) && families.contains(.kana) {
            families.remove(.han)
        }
        guard families.count <= 1,
              !hasUnaccountedScript(scan: scan, allowedLanguages: [canonical]),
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
        guard text.count >= 12, !names.isEmpty else { return false }
        let observed = Set(names.map(languageName))
        guard observed.isSubset(of: known),
              detected.map({ known.contains(languageName($0)) }) ?? (observed.count > 1) else { return false }
        let understoodMass = understoodHypothesisMass(for: known, in: text)
        guard understoodMass >= 0.90 else { return false }
        let scan = scanScripts(in: text)
        if hasUnaccountedScript(scan: scan, allowedLanguages: observed)
            || hasUnaccountedScript(scan: scan, allowedLanguages: known) {
            return false
        }
        var families = scan.families
        if observed.contains("japanese") && families.contains(.han) && families.contains(.kana) {
            families.remove(.han)
        }
        // Preserve ambiguous foreign phrases until every present script is accounted for.
        return !(families.count > 1 && observed.count == 1)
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
        let scan = scanScripts(in: trimmed)
        if hasUnaccountedScript(scan: scan, allowedLanguages: [expected]) { return false }
        var families = scan.families
        if expected == "japanese" && families.contains(.han) && families.contains(.kana) {
            families.remove(.han)
        }
        if families.count > 1 { return false }

        // Strong Chinese script check (works even for 1-2 character replies like "好。" / "是的").
        if expected == "chinese" {
            if scan.hasHan && !scan.hasEastAsianNonHan && !scan.hasForeignLettersForChinese {
                if let detected, languageName(TranslationTarget(detected).modelLanguage) == "chinese" { return true }
                if let dom = dominantName(trimmed, threshold: 0.80), languageName(dom) == "chinese" { return true }
            }
            return false
        }

        // Japanese check: allow short pure-kana replies, but guard against Chinese+Japanese mixtures (Han + Kana).
        if expected == "japanese" {
            let hasOther = scan.totalLetterCount > (scan.hanCount + scan.kanaCount)
            guard scan.hasKana && !hasOther else { return false }
            if !scan.hasHan { return true }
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
            return scan.totalLetterCount <= 12
        }

        if expected == "korean" {
            let hasOther = scan.totalLetterCount > scan.hangulCount
            if scan.hasHangul && !hasOther { return true }
        }

        let letterCount = scan.totalLetterCount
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
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
        let lower = modelValue.lowercased()
        switch lower {
        case "mandarin", "mandarin chinese", "cmn", "zh":
            return "chinese"
        case "yue", "cantonese":
            return "cantonese"
        case "nb", "nn", "no", "norwegian bokmål", "norwegian bokmal", "norwegian nynorsk":
            return "norwegian"
        case "tl", "fil", "tagalog", "filipino":
            return "filipino"
        case "fa", "farsi", "persian":
            return "persian"
        default:
            break
        }
        let parts = modelValue.split(separator: "-")
        let base = parts.first.map(String.init) ?? modelValue
        if base.count <= 3 {
            let baseLower = base.lowercased()
            switch baseLower {
            case "nb", "nn", "no": return "norwegian"
            case "tl", "fil": return "filipino"
            case "cmn", "zh": return "chinese"
            case "fa": return "persian"
            default:
                if let localized = english.localizedString(forLanguageCode: baseLower) {
                    return localized.lowercased()
                }
            }
        }
        return lower
    }

    public static func needsWholeTranslation(audioLanguages: Set<String>, understood: [String], located: Set<String>) -> Bool {
        let foreign = Set(audioLanguages.map(languageName)).subtracting(understood.map(languageName))
        return !foreign.isSubset(of: Set(located.map(languageName)))
    }
}
