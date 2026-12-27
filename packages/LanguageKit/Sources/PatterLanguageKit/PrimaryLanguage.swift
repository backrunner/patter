import Foundation
import NaturalLanguage

extension LanguageDetection {
    private enum PrimaryBucket: Hashable {
        case cjk
        case hangul
        case latin
        case cyrillic
        case arabic
        case devanagari
        case thai
        case greek
        case hebrew
    }

    private struct PrimaryAccumulator {
        var scores: [PrimaryBucket: Double] = [:]
        var hanCount = 0
        var kanaCount = 0
        var hiraganaCount = 0
        var chineseExclusiveCount = 0
        var chineseFunctionCount = 0
        var cjkText = ""
        var latinProseWords: [String] = []
        var latinAllWords: [String] = []
        var cyrillicWords: [String] = []
        var arabicWords: [String] = []
        var devanagariWords: [String] = []
        var hebrewWords: [String] = []
        var hasNonASCIILatin = false
    }

    // Code spans (`...` and ```...```) are weighted lightly when natural prose exists outside them.
    private static let codeSpanRegex = try! NSRegularExpression(
        pattern: #"```[\s\S]*?```|`[^`\n]+`"#
    )

    // Non-linguistic noise that should never sway language identification.
    private static let noiseRegex = try! NSRegularExpression(
        pattern: #"(?:https?://|www\.)\S+|[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}|(?<![\p{L}\p{N}])(?:~?/|\.\.?/)[A-Za-z0-9_./\-]+|\b(?:[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}|0x[0-9a-fA-F]+|[0-9a-fA-F]{8,}|v?\d+(?:\.\d+)+[A-Za-z0-9.\-]*)\b|(?<![\p{L}\p{N}])@[A-Za-z0-9_.\-]+|(?<![\p{L}\p{N}])--?[A-Za-z][A-Za-z0-9_\-]*"#
    )

    // Dotted code expressions, filenames, and domains (excluding single-letter abbreviations like "e.g." or "U.S.").
    private static let dottedTechnicalRegex = try! NSRegularExpression(
        pattern: #"\b[A-Za-z_][A-Za-z0-9_\-]*(?:\.[A-Za-z0-9_\-]+)+\b"#
    )

    // Contiguous runs of Latin tokens (including digits/underscores glued to letters so identifiers stay atomic).
    private static let latinClauseRunRegex = try! NSRegularExpression(
        pattern: #"[\p{Latin}0-9_]+(?:['’\-][\p{Latin}0-9_]+)*(?:[ \t]+[\p{Latin}0-9_]+(?:['’\-][\p{Latin}0-9_]+)*)*"#
    )

    private static let pureHanSpanRegex = try! NSRegularExpression(pattern: #"\p{sc=Han}{3,}"#)

    // Core Chinese grammatical morphemes that anchor a Chinese matrix clause.
    private static let chineseMatrixFunctionChars: Set<Unicode.Scalar> = Set(
        "的得地了着过在是和与或把被让给对向从到为不没很都就还再又也我你他她它这那们个些什怎哪谁吗呢吧啊嘛"
            .unicodeScalars
    )

    // Mainland Simplified forms (excluding Japanese Shinjitai overlaps) and Mandarin-exclusive characters
    // that do not appear in standard Japanese writing.
    private static let chineseExclusiveChars: Set<Unicode.Scalar> = Set(
        "们这说对为过还发经动现开关问题没进种从后无话电长书见两样车东门间实机业产义亲头让认识语读写谁请谢该数变边连运远选达报热爱带场汉亿华协团图处备复导层岁币库张录总态战护据换损权杀极构标树桥检气汇济满灵环疗监盘码确离竞级纪约红纸线组细终结给络统继绩续维网罗职联脑节药虑术补觉观规视览计订议讨训记讲许论设访证评词译试详误调财责败货质贸费资赛轻轮软较输办难雾预领频颜风飞饭馆马验鱼鸟龙你她它啥咱甭們這麼嗎呢吧沒誰哪怎"
            .unicodeScalars
    )

    private static let japaneseGrammarKana: Set<Unicode.Scalar> = Set(
        "はがをにでとへもやのねよかわせずたっだるれりくいしちなまら"
            .unicodeScalars
    )

    private static let sentenceBoundaryChars: Set<Character> = Set(".!?。！？\n\r:：;；")
    private static let leadingWrapperChars: Set<Character> = Set(" \t\"'“‘(（[【「『<《")

    private static let englishFunctionWords: Set<String> = [
        "the", "a", "an", "to", "of", "in", "on", "for", "with", "at", "by", "from", "into", "about", "as",
        "is", "are", "was", "were", "am", "be", "been", "being",
        "have", "has", "had", "do", "does", "did",
        "will", "would", "shall", "should", "can", "could", "may", "might", "must",
        "i", "you", "he", "she", "it", "we", "they", "me", "him", "her", "us", "them",
        "my", "your", "his", "our", "their", "mine", "yours", "ours", "theirs",
        "this", "that", "these", "those",
        "who", "whom", "whose", "which", "what", "where", "when", "why", "how",
        "and", "or", "but", "if", "because", "while", "although", "though", "than", "so", "until", "unless", "before", "after",
        "not", "no", "don't", "doesn't", "didn't", "won't", "can't", "couldn't", "shouldn't", "wouldn't", "isn't", "aren't",
        "i'm", "we're", "you're", "they're", "it's", "that's", "let's", "there's", "here's", "i've", "we've", "i'll", "we'll",
        "please",
    ]

    private static let otherLatinFunctionWords: Set<String> = [
        // French
        "le", "la", "les", "un", "une", "des", "du", "de", "et", "est", "sont", "dans", "pour", "avec", "sur", "pas",
        "je", "tu", "il", "elle", "nous", "vous", "ils", "elles", "ce", "cette", "ces", "que", "qui", "ne", "au", "aux",
        // Spanish
        "el", "los", "las", "una", "del", "al", "es", "son", "en", "por", "para", "con", "sin", "pero", "como",
        "yo", "nosotros", "usted", "ustedes", "esto", "esta", "qué", "cómo",
        // German
        "der", "die", "das", "ein", "eine", "und", "ist", "sind", "nicht", "mit", "auf", "für", "von", "zu",
        "ich", "wir", "sie", "es", "dem", "den", "des", "einem", "einer",
        // Portuguese & Italian
        "os", "um", "uma", "não", "com", "dos", "das", "pelo", "pela",
        "lo", "gli", "sono", "della", "dello", "degli", "delle", "che", "non", "per", "nel", "nella",
    ]

    private static let latinFunctionWords: Set<String> = englishFunctionWords.union(otherLatinFunctionWords)

    private static let commonShortEnglishWords: Set<String> = englishFunctionWords.union([
        "ok", "okay", "hi", "hey", "hello", "yes", "yeah", "yep", "nope", "thanks", "thank",
        "sorry", "bye", "goodbye", "good", "great", "nice", "cool", "fine", "sure", "well",
        "love", "like", "help", "test", "check", "fix", "bug", "error", "warning", "update",
        "open", "close", "start", "stop", "run", "build", "done", "ready", "wait", "see",
        "look", "go", "come", "get", "make", "take", "know", "think", "want", "need", "use",
        "new", "old", "day", "time", "today", "tomorrow", "yesterday", "morning", "night", "world",
    ])

    /// Determines the primary (matrix) language of `text`, resilient to code-switching, technical terms,
    /// acronyms, proper nouns, inline code, file paths, and URLs.
    ///
    /// Returns the canonical English language display name (e.g. `"Chinese"`, `"English"`, `"Japanese"`,
    /// `"French"`), or `nil` when `text` contains no identifiable natural-language words.
    public static func primaryLanguage(in text: String, reported: String? = nil) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let sample = String(trimmed.prefix(4_000))

        let (outsideCode, insideCode) = splitCodeSpans(in: sample)
        var acc = PrimaryAccumulator()
        if containsUnicodeLetters(outsideCode) {
            accumulateSegment(outsideCode, multiplier: 1.0, into: &acc)
            if !insideCode.isEmpty {
                accumulateSegment(insideCode, multiplier: 0.10, into: &acc)
            }
        } else if containsUnicodeLetters(insideCode) {
            accumulateSegment(insideCode, multiplier: 1.0, into: &acc)
        } else {
            return nil
        }

        guard let (topBucket, topScore) = acc.scores.max(by: { $0.value < $1.value }),
              topScore > 0 else {
            return nil
        }

        switch topBucket {
        case .hangul:
            return "Korean"
        case .thai:
            return "Thai"
        case .greek:
            return "Greek"
        case .hebrew:
            return resolveScriptLanguage(
                words: acc.hebrewWords,
                allowed: ["hebrew", "yiddish"],
                fallback: "Hebrew",
                reported: reported
            )
        case .cyrillic:
            return resolveScriptLanguage(
                words: acc.cyrillicWords,
                allowed: cyrillicLanguages,
                fallback: "Russian",
                reported: reported
            )
        case .arabic:
            return resolveScriptLanguage(
                words: acc.arabicWords,
                allowed: arabicLanguages,
                fallback: "Arabic",
                reported: reported
            )
        case .devanagari:
            return resolveScriptLanguage(
                words: acc.devanagariWords,
                allowed: devanagariLanguages,
                fallback: "Hindi",
                reported: reported
            )
        case .cjk:
            return resolveEastAsianPrimary(acc: acc, reported: reported)
        case .latin:
            return resolveLatinPrimary(acc: acc, reported: reported)
        }
    }

    // MARK: - Segmentation & Noise Filtering

    private static func splitCodeSpans(in text: String) -> (outside: String, inside: String) {
        let ns = text as NSString
        let matches = codeSpanRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return (text, "") }
        var outside = ""
        var insideParts: [String] = []
        var cursor = text.startIndex
        for match in matches {
            guard let range = Range(match.range, in: text) else { continue }
            outside += text[cursor..<range.lowerBound]
            outside += " "
            let rawSpan = String(text[range])
            let unwrapped = rawSpan.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
            if !unwrapped.isEmpty { insideParts.append(unwrapped) }
            cursor = range.upperBound
        }
        outside += text[cursor...]
        return (outside, insideParts.joined(separator: " "))
    }

    private static func stripNonLinguisticNoise(_ text: String) -> String {
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        var cleaned = noiseRegex.stringByReplacingMatches(in: text, range: fullRange, withTemplate: " ")
        let cleanedNS = cleaned as NSString
        let dottedMatches = dottedTechnicalRegex.matches(
            in: cleaned,
            range: NSRange(location: 0, length: cleanedNS.length)
        )
        if !dottedMatches.isEmpty {
            var rebuilt = ""
            var cursor = cleaned.startIndex
            for match in dottedMatches {
                guard let range = Range(match.range, in: cleaned) else { continue }
                let token = String(cleaned[range])
                let parts = token.split(separator: ".")
                let isAbbreviation = parts.allSatisfy { $0.count == 1 }
                rebuilt += cleaned[cursor..<range.lowerBound]
                rebuilt += isAbbreviation ? token : " "
                cursor = range.upperBound
            }
            rebuilt += cleaned[cursor...]
            cleaned = rebuilt
        }
        return cleaned
    }

    private static func containsUnicodeLetters(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) || isUnicodeLetter(scalar) {
                return true
            }
        }
        return false
    }

    // MARK: - Script & Matrix Scoring

    private static func accumulateSegment(_ raw: String, multiplier: Double, into acc: inout PrimaryAccumulator) {
        let text = stripNonLinguisticNoise(raw)
        var hasNonLatin = false
        for scalar in text.unicodeScalars {
            if let family = classifyScalar(scalar), family != .latin {
                hasNonLatin = true
                break
            }
        }

        // 1. Score non-Latin scripts and collect alphabetic word runs for multi-language scripts.
        var currentFamily: ScriptFamily?
        var currentWord = ""
        func flushNonLatinWord() {
            guard let family = currentFamily, !currentWord.isEmpty else {
                currentWord = ""
                currentFamily = nil
                return
            }
            switch family {
            case .cyrillic:
                acc.scores[.cyrillic, default: 0] += 1.0 * multiplier
                acc.cyrillicWords.append(currentWord)
            case .arabic:
                acc.scores[.arabic, default: 0] += 1.0 * multiplier
                acc.arabicWords.append(currentWord)
            case .devanagari:
                acc.scores[.devanagari, default: 0] += 1.0 * multiplier
                acc.devanagariWords.append(currentWord)
            case .greek:
                acc.scores[.greek, default: 0] += 1.0 * multiplier
            case .hebrew:
                acc.scores[.hebrew, default: 0] += 1.0 * multiplier
                acc.hebrewWords.append(currentWord)
            default:
                break
            }
            currentWord = ""
            currentFamily = nil
        }

        for scalar in text.unicodeScalars {
            guard let family = classifyScalar(scalar) else {
                if scalar.value != 0x0027 && scalar.value != 0x2019 && scalar.value != 0x002D {
                    flushNonLatinWord()
                }
                if isCJKPunctuationOrSpace(scalar), !acc.cjkText.isEmpty, acc.cjkText.last != " " {
                    acc.cjkText.append(Character(scalar))
                }
                continue
            }
            switch family {
            case .latin:
                flushNonLatinWord()
                if !acc.cjkText.isEmpty, acc.cjkText.last != " " { acc.cjkText.append(" ") }
            case .han:
                flushNonLatinWord()
                acc.hanCount += 1
                acc.scores[.cjk, default: 0] += 0.65 * multiplier
                if chineseMatrixFunctionChars.contains(scalar) {
                    acc.chineseFunctionCount += 1
                    acc.scores[.cjk, default: 0] += 0.25 * multiplier
                }
                if chineseExclusiveChars.contains(scalar) {
                    acc.chineseExclusiveCount += 1
                }
                acc.cjkText.unicodeScalars.append(scalar)
            case .kana:
                flushNonLatinWord()
                acc.kanaCount += 1
                acc.scores[.cjk, default: 0] += 0.42 * multiplier
                if (0x3041...0x309F).contains(scalar.value) {
                    acc.hiraganaCount += 1
                    if japaneseGrammarKana.contains(scalar) {
                        acc.scores[.cjk, default: 0] += 0.18 * multiplier
                    }
                }
                acc.cjkText.unicodeScalars.append(scalar)
            case .hangul:
                flushNonLatinWord()
                acc.scores[.hangul, default: 0] += 0.50 * multiplier
            case .thai:
                flushNonLatinWord()
                acc.scores[.thai, default: 0] += 0.26 * multiplier
            case .cyrillic, .arabic, .devanagari, .greek, .hebrew:
                if currentFamily != family { flushNonLatinWord(); currentFamily = family }
                currentWord.unicodeScalars.append(scalar)
            }
        }
        flushNonLatinWord()

        // 2. Score Latin runs with Matrix Language Frame weighting.
        let ns = text as NSString
        let runMatches = latinClauseRunRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        for match in runMatches {
            guard let range = Range(match.range, in: text) else { continue }
            scoreLatinRun(in: text, range: range, hasNonLatin: hasNonLatin, multiplier: multiplier, into: &acc)
        }
    }

    private static func isCJKPunctuationOrSpace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3001, 0x3002, 0xFF0C, 0xFF0E, 0xFF1F, 0xFF01, 0xFF1A, 0xFF1B, 0x0020, 0x000A:
            return true
        default:
            return false
        }
    }

    private enum LatinTokenKind {
        case tinyMarker       // e.g. "T" in "T恤", "5G"
        case identifier       // e.g. "QuickTranslator", "GitHub", "API", "utf8", "source_lang"
        case properNoun       // e.g. "React", "Native", "App", "Store" embedded in non-Latin prose
        case prose(isFunction: Bool)
    }

    private static func scoreLatinRun(
        in text: String,
        range: Range<String.Index>,
        hasNonLatin: Bool,
        multiplier: Double,
        into acc: inout PrimaryAccumulator
    ) {
        let runString = String(text[range])
        let rawTokens = runString.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !rawTokens.isEmpty else { return }

        let atSentenceStart = isSentenceInitial(in: text, before: range.lowerBound)
        let touchesNonLatinBefore = touchesNonLatinLetter(in: text, before: range.lowerBound)
        let touchesNonLatinAfter = touchesNonLatinLetter(in: text, after: range.upperBound)

        // Pre-filter tokens that actually contain at least one Latin letter.
        var letterTokens: [String] = []
        letterTokens.reserveCapacity(rawTokens.count)
        for token in rawTokens {
            var hasLatin = false
            for scalar in token.unicodeScalars {
                if classifyScalar(scalar) == .latin {
                    hasLatin = true
                    if scalar.value >= 0x0080 { acc.hasNonASCIILatin = true }
                }
            }
            if hasLatin { letterTokens.append(token) }
        }
        guard !letterTokens.isEmpty else { return }

        if !hasNonLatin {
            for token in letterTokens {
                let clean = trimNonLetters(token)
                guard !clean.isEmpty else { continue }
                acc.scores[.latin, default: 0] += 1.0 * multiplier
                acc.latinAllWords.append(clean)
                if !hasDigitsOrUnderscore(token) && !isCamelCaseIdentifier(clean) {
                    acc.latinProseWords.append(clean)
                }
            }
            if runString.contains("¿") || runString.contains("¡") {
                acc.hasNonASCIILatin = true
            }
            return
        }

        // Cross-script mixed text: classify each Latin token accurately.
        var classified: [(word: String, kind: LatinTokenKind)] = []
        classified.reserveCapacity(letterTokens.count)

        for (index, rawToken) in letterTokens.enumerated() {
            let touchesCJK = (index == 0 && touchesNonLatinBefore)
                || (index == letterTokens.count - 1 && touchesNonLatinAfter)
            let clean = trimNonLetters(rawToken)
            guard !clean.isEmpty else { continue }
            let lower = clean.lowercased()

            if hasDigitsOrUnderscore(rawToken) {
                let letterCount = clean.unicodeScalars.filter { classifyScalar($0) == .latin }.count
                let kind: LatinTokenKind = (letterCount <= 2 && rawToken.count <= 4) ? .tinyMarker : .identifier
                classified.append((clean, kind))
                continue
            }

            if clean.count == 1 && touchesCJK {
                classified.append((clean, .tinyMarker))
                continue
            }

            if isCamelCaseIdentifier(clean) {
                classified.append((clean, .identifier))
                continue
            }

            if isAllCapsAcronym(clean) {
                classified.append((clean, .identifier))
                continue
            }

            if isTitleCaseWord(clean) {
                let nextIsLowerProse: Bool = {
                    guard index + 1 < letterTokens.count else { return false }
                    let nextClean = trimNonLetters(letterTokens[index + 1])
                    guard !nextClean.isEmpty, !hasDigitsOrUnderscore(letterTokens[index + 1]) else { return false }
                    return nextClean == nextClean.lowercased() && nextClean != nextClean.uppercased()
                }()
                let isSentenceStarter = index == 0 && atSentenceStart
                    && (latinFunctionWords.contains(lower) || nextIsLowerProse)
                if isSentenceStarter {
                    classified.append((clean, .prose(isFunction: latinFunctionWords.contains(lower))))
                } else {
                    classified.append((clean, .properNoun))
                }
                continue
            }

            classified.append((clean, .prose(isFunction: latinFunctionWords.contains(lower))))
        }

        var proseCount = 0
        var functionCount = 0
        for item in classified {
            if case .prose(let isFunc) = item.kind {
                proseCount += 1
                if isFunc { functionCount += 1 }
            }
        }
        let formsClause = proseCount >= 3 || functionCount >= 1

        for (word, kind) in classified {
            acc.latinAllWords.append(word)
            switch kind {
            case .tinyMarker:
                acc.scores[.latin, default: 0] += 0.05 * multiplier
            case .identifier:
                acc.scores[.latin, default: 0] += 0.20 * multiplier
            case .properNoun:
                acc.scores[.latin, default: 0] += 0.35 * multiplier
            case .prose(let isFunc):
                acc.latinProseWords.append(word)
                if formsClause {
                    acc.scores[.latin, default: 0] += (isFunc ? 1.25 : 1.00) * multiplier
                } else {
                    acc.scores[.latin, default: 0] += 0.55 * multiplier
                }
            }
        }
    }

    private static func isSentenceInitial(in text: String, before index: String.Index) -> Bool {
        var cursor = index
        while cursor > text.startIndex {
            cursor = text.index(before: cursor)
            let ch = text[cursor]
            if leadingWrapperChars.contains(ch) { continue }
            return sentenceBoundaryChars.contains(ch)
        }
        return true
    }

    private static func touchesNonLatinLetter(in text: String, before index: String.Index) -> Bool {
        guard index > text.startIndex else { return false }
        let prev = text[text.index(before: index)]
        guard let scalar = prev.unicodeScalars.first, let family = classifyScalar(scalar) else { return false }
        return family != .latin
    }

    private static func touchesNonLatinLetter(in text: String, after index: String.Index) -> Bool {
        guard index < text.endIndex else { return false }
        let next = text[index]
        guard let scalar = next.unicodeScalars.first, let family = classifyScalar(scalar) else { return false }
        return family != .latin
    }

    private static func trimNonLetters(_ token: String) -> String {
        var scalars = Substring.UnicodeScalarView(token.unicodeScalars)
        while let first = scalars.first, classifyScalar(first) == nil { scalars.removeFirst() }
        while let last = scalars.last, classifyScalar(last) == nil { scalars.removeLast() }
        return String(scalars)
    }

    private static func hasDigitsOrUnderscore(_ token: String) -> Bool {
        for scalar in token.unicodeScalars {
            if scalar.value == 0x005F || (0x0030...0x0039).contains(scalar.value) { return true }
        }
        return false
    }

    private static func isCamelCaseIdentifier(_ word: String) -> Bool {
        var sawFirst = false
        var sawLower = false
        var sawInternalUpper = false
        for scalar in word.unicodeScalars {
            if scalar.properties.isLowercase {
                sawLower = true
            } else if scalar.properties.isUppercase {
                if sawFirst { sawInternalUpper = true }
            }
            sawFirst = true
        }
        return sawLower && sawInternalUpper
    }

    private static func isAllCapsAcronym(_ word: String) -> Bool {
        guard (2...6).contains(word.count) else { return false }
        var hasUpper = false
        for scalar in word.unicodeScalars {
            if scalar.properties.isLowercase { return false }
            if scalar.properties.isUppercase { hasUpper = true }
        }
        return hasUpper
    }

    private static func isTitleCaseWord(_ word: String) -> Bool {
        var iter = word.unicodeScalars.makeIterator()
        guard let first = iter.next(), first.properties.isUppercase else { return false }
        var hasLower = false
        while let next = iter.next() {
            if next.properties.isUppercase { return false }
            if next.properties.isLowercase { hasLower = true }
        }
        return hasLower
    }

    // MARK: - Within-Script Disambiguation

    private static func canonicalDisplayName(for raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let canonical = languageName(trimmed)
        switch canonical {
        case "chinese": return "Chinese"
        case "cantonese": return "Cantonese"
        case "japanese": return "Japanese"
        case "korean": return "Korean"
        case "english": return "English"
        case "norwegian": return "Norwegian"
        case "filipino": return "Filipino"
        case "persian": return "Persian"
        default:
            let parts = trimmed.replacingOccurrences(of: "_", with: "-").split(separator: "-")
            if let first = parts.first, first.count <= 3,
               let localized = Locale(identifier: "en").localizedString(forLanguageCode: String(first).lowercased()) {
                return localized
            }
            return canonical.capitalized
        }
    }

    private static func resolveEastAsianPrimary(acc: PrimaryAccumulator, reported: String?) -> String {
        let reportedCanonical = reported.map(languageName)
        if acc.hanCount == 0 {
            return "Japanese"
        }
        if acc.kanaCount == 0 {
            if reportedCanonical == "cantonese" { return "Cantonese" }
            if reportedCanonical == "japanese" && acc.chineseExclusiveCount == 0 {
                return "Japanese"
            }
            if acc.chineseExclusiveCount == 0, acc.hanCount >= 4 {
                let hyps = groupedHypotheses(in: acc.cjkText, maxCount: 4)
                let ja = hyps.first { languageName($0.name) == "japanese" }?.score ?? 0
                let zh = hyps.first { languageName($0.name) == "chinese" }?.score ?? 0
                if ja >= 0.92 && ja > zh * 2 { return "Japanese" }
            }
            return "Chinese"
        }

        // Both Han and Kana are present: distinguish Japanese prose from Chinese prose quoting short Kana.
        let totalCJK = acc.hanCount + acc.kanaCount
        let kanaRatio = Double(acc.kanaCount) / Double(max(1, totalCJK))

        // Check how many Han characters belong to strongly-Chinese pure-Han runs (>= 3 chars).
        var confirmedChineseHan = 0
        for span in matches(of: pureHanSpanRegex, in: acc.cjkText) {
            let hyps = groupedHypotheses(in: span, maxCount: 4)
            let zh = hyps.first { languageName($0.name) == "chinese" }?.score ?? 0
            let ja = hyps.first { languageName($0.name) == "japanese" }?.score ?? 0
            let hasExclusive = span.unicodeScalars.contains { chineseExclusiveChars.contains($0) }
            if (zh >= 0.90 && zh > ja * 1.5) || (hasExclusive && zh >= ja) {
                confirmedChineseHan += span.unicodeScalars.count
            }
        }

        if confirmedChineseHan > 0 || acc.chineseExclusiveCount > 0 {
            let chineseMass = Double(max(confirmedChineseHan, acc.chineseExclusiveCount * 2)) * 0.65
                + Double(acc.chineseFunctionCount) * 0.20
            let japaneseHan = max(0, acc.hanCount - confirmedChineseHan)
            let japaneseMass = Double(japaneseHan) * 0.65 + Double(acc.kanaCount) * 0.48
            if chineseMass > japaneseMass {
                return reportedCanonical == "cantonese" ? "Cantonese" : "Chinese"
            }
        }

        if kanaRatio >= 0.12 || acc.kanaCount >= 2 {
            return "Japanese"
        }

        let hyps = groupedHypotheses(in: acc.cjkText, maxCount: 4)
        let ja = hyps.first { languageName($0.name) == "japanese" }?.score ?? 0
        let zh = hyps.first { languageName($0.name) == "chinese" }?.score ?? 0
        if ja >= zh { return "Japanese" }
        return reportedCanonical == "cantonese" ? "Cantonese" : "Chinese"
    }

    private static func resolveScriptLanguage(
        words: [String],
        allowed: Set<String>,
        fallback: String,
        reported: String?
    ) -> String {
        if let rep = reported, allowed.contains(languageName(rep)),
           let display = canonicalDisplayName(for: rep) {
            let joined = words.joined(separator: " ")
            if words.count <= 3 { return display }
            let hyps = groupedHypotheses(in: joined, maxCount: 6)
                .filter { allowed.contains(languageName($0.name)) }
            if let best = hyps.first, best.score >= 0.75 { return best.name }
            return display
        }
        let joined = words.joined(separator: " ")
        guard !joined.isEmpty else { return fallback }
        let hyps = groupedHypotheses(in: joined, maxCount: 6)
            .filter { allowed.contains(languageName($0.name)) }
        if let best = hyps.first, best.score >= 0.35 {
            return best.name
        }
        return fallback
    }

    private static func resolveLatinPrimary(acc: PrimaryAccumulator, reported: String?) -> String {
        let proseQuery = acc.latinProseWords.joined(separator: " ")
        let allQuery = acc.latinAllWords.joined(separator: " ")
        let query = proseQuery.count >= 8 ? proseQuery : (allQuery.isEmpty ? proseQuery : allQuery)
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let letterCount = query.unicodeScalars.filter { classifyScalar($0) == .latin }.count

        let validReported: String? = {
            guard let reported else { return nil }
            let canonical = languageName(reported)
            guard !nonLatinOnlyLanguages.contains(canonical) else { return nil }
            return canonicalDisplayName(for: reported)
        }()

        let hyps = groupedHypotheses(in: query, maxCount: 8)
            .filter { !nonLatinOnlyLanguages.contains(languageName($0.name)) }

        // Pure code/camelCase identifiers without prose words default to English unless reported otherwise.
        if acc.latinProseWords.isEmpty, !acc.hasNonASCIILatin {
            return validReported ?? "English"
        }

        // Longer multi-word Latin text (>= 3 words): rely on NL hypotheses over cleaned Latin prose.
        if words.count >= 4 || (words.count == 3 && letterCount >= 14) {
            if let best = hyps.first {
                let runnerUp = hyps.dropFirst().first?.score ?? 0
                if best.score >= 0.45 || (best.score >= 0.25 && best.score >= runnerUp * 1.4) {
                    return best.name
                }
            }
            // Multi-language same-script fallback: weight clause-level hypotheses by word count.
            var clauseTotals: [String: Double] = [:]
            for range in sentenceRanges(in: query) {
                let sentence = String(query[range])
                let count = Double(max(1, sentence.split(whereSeparator: \.isWhitespace).count))
                for (name, score) in groupedHypotheses(in: sentence, maxCount: 4)
                where !nonLatinOnlyLanguages.contains(languageName(name)) {
                    clauseTotals[name, default: 0] += score * count
                }
            }
            if let bestClause = clauseTotals.max(by: { $0.value < $1.value }), bestClause.value > 0 {
                return bestClause.key
            }
            return validReported ?? hyps.first?.name ?? "English"
        }

        // Short 1-3 word Latin text:
        if let validReported {
            if let best = hyps.first, best.score >= 0.88, languageName(best.name) != languageName(validReported) {
                return best.name
            }
            return validReported
        }

        if acc.hasNonASCIILatin, let best = hyps.first, best.score >= 0.25 {
            return best.name
        }

        let lowerWords = words.map { $0.lowercased() }
        let hasCommonEnglish = lowerWords.contains { commonShortEnglishWords.contains($0) }
        if hasCommonEnglish {
            if let best = hyps.first, best.score >= 0.82, languageName(best.name) != "english" {
                return best.name
            }
            return "English"
        }

        if let best = hyps.first {
            let minConfidence = words.count <= 2 ? 0.70 : 0.50
            if best.score >= minConfidence {
                return best.name
            }
        }

        return "English"
    }
}
