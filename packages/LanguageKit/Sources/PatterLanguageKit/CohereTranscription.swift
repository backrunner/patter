import Foundation

/// Input language is independent of the translation target.
public struct CohereTranscription: Codable, Equatable, Sendable {
    public static let languages = ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"]
    public let language: String
    public let clean: Bool
    public let wordTimestamps: Bool

    public init(language: String = "auto", clean: Bool = false, wordTimestamps: Bool = false) {
        self.language = language
        self.clean = clean
        self.wordTimestamps = wordTimestamps
    }
}

/// Offset in seconds relative to the start of one finalized source segment.
public struct TimedWord: Codable, Equatable, Sendable {
    public let word: String
    public let start: Double
    public let end: Double

    public init(word: String, start: Double, end: Double) {
        self.word = word
        self.start = start
        self.end = end
    }
}
