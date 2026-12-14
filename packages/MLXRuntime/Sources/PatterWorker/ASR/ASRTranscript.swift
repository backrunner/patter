import Foundation
import PatterLanguageKit

/// Interprets Qwen's decoded protocol at the model boundary, before caching or displaying a caption.
struct ASRTranscript {
    let text: String
    let languages: Set<String>
    var words: [TimedWord]?
    private let hasUnidentifiedSpeech: Bool

    var language: String? { !hasUnidentifiedSpeech && languages.count == 1 ? languages.first : nil }

    static func decode(_ raw: String, reported: String?, supported: [String]) -> Self {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var labels = reported?.components(separatedBy: ",") ?? []
        // Upstream treats an unrecognised preamble as English, including a valid header
        // preceded by im_start. A header following actual speech starts a second span.
        let header = /(?:^|<\|im_start\|>\s*(?:assistant\s*)?)language\s+([\p{L} -]{1,48})\s*<asr_text>/
        let matches = text.matches(of: header)
        if let first = matches.first, first.range.lowerBound == text.startIndex { labels.removeAll() }
        labels += matches.map { String($0.1) }
        if !matches.isEmpty { text = text.replacing(header, with: " ") }
        text = text.replacing(/<\|im_start\|>assistant\b|<\|(?:im_start|im_end|endoftext|audio_start|audio_pad|audio_end)\|>|<asr_text>/, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return Self(text: "", languages: [], hasUnidentifiedSpeech: false) }
        let allowed = supported.isEmpty ? Self.localeLanguageNames : supported
        var names = Set(labels.compactMap { label in
            let value = label.trimmingCharacters(in: .whitespacesAndNewlines)
            return allowed.first { $0.caseInsensitiveCompare(value) == .orderedSame }
        })
        if names.isEmpty, let fallback = LanguageDetection.confidentSingleLanguage(text) {
            names.insert(fallback)
        }
        return Self(text: text, languages: names, hasUnidentifiedSpeech: names.isEmpty)
    }

    /// Builds an `ASRTranscript` for ASR engines that output plain text without a language-token header
    /// (e.g. Voxtral Realtime, Microsoft VibeVoice-ASR), inferring languages via `LanguageDetection`.
    static func fromPlainText(_ raw: String) -> Self {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return Self(text: "", languages: [], hasUnidentifiedSpeech: false) }
        var names = Set(LanguageDetection.names(in: text, reported: nil))
        if names.isEmpty, let fallback = LanguageDetection.confidentSingleLanguage(text) {
            names.insert(fallback)
        }
        let hasUnidentified = names.isEmpty || LanguageDetection.hasUnaccountedScript(in: text, allowedLanguages: names)
        return Self(text: text, languages: names, hasUnidentifiedSpeech: hasUnidentified)
    }

    static func joined(_ segments: [Self]) -> Self {
        let speech = segments.filter { !$0.text.isEmpty }
        return Self(text: speech.map(\.text).joined(separator: " "),
                    languages: speech.reduce(into: []) { $0.formUnion($1.languages) },
                    hasUnidentifiedSpeech: speech.contains(where: \.hasUnidentifiedSpeech))
    }

    private static let localeLanguageNames = Locale.LanguageCode.isoLanguageCodes.compactMap {
        Locale(identifier: "en").localizedString(forLanguageCode: $0.identifier)
    }
}
