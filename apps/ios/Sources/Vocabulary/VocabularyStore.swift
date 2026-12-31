import Foundation
import NaturalLanguage
import Observation

struct Word: Codable, Identifiable, Equatable {
    var id = UUID()
    var created = Date()
    var pair: LanguagePair
    var term: String
    var meaning: String
    var context = ""
    var translation = ""
    var note = ""
    var repetitions = 0
    var due = Date.distantPast

    mutating func review(remembered: Bool, now: Date, calendar: Calendar = .current) {
        let intervals = [1, 3, 7, 14, 30, 60, 120]
        if remembered {
            let days = intervals[min(max(repetitions, 0), intervals.count - 1)]
            repetitions += 1
            due = calendar.date(byAdding: .day, value: days, to: now) ?? now.addingTimeInterval(86400 * Double(days))
        } else {
            repetitions = 0
            due = now.addingTimeInterval(600)
        }
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || [term, meaning, context, translation, note].contains { $0.localizedStandardContains(query) }
    }

    var key: String { Self.key(term) }
    static func key(_ text: String) -> String {
        text.trimmed.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    }

    static func tokens(_ text: String, language: Language) -> [String] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(NLLanguage(rawValue: language.code))
        tokenizer.string = text
        var result: [String] = [], known = Set<String>()
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let word = String(text[range])
            if known.insert(key(word)).inserted { result.append(word) }
            return result.count < 120
        }
        return result
    }
}

@MainActor @Observable final class VocabularyStore {
    private(set) var words = [Word]()
    var error: String?
    private let file: URL

    init(file: URL = URL.applicationSupportDirectory.appending(path: "Patter/Words.json")) {
        self.file = file
        if FileManager.default.fileExists(atPath: file.path) {
            do { words = try JSONDecoder().decode([Word].self, from: Data(contentsOf: file)) }
            catch { self.error = error.localizedDescription }
        }
    }

    func existing(_ term: String, pair: LanguagePair) -> Word? {
        let key = Word.key(term)
        return words.first { $0.pair == pair && $0.key == key }
    }

    /// Selecting another term from a translation must not rename a saved
    /// card or carry its private notes and review schedule to the new one.
    func draft(_ word: Word, for term: String, pair: LanguagePair) -> Word {
        if let saved = words.first(where: { $0.id == word.id }),
           saved.key != Word.key(term) || saved.pair != pair {
            return Word(pair: pair, term: term, meaning: "")
        }
        var draft = word
        draft.term = term
        draft.pair = pair
        return draft
    }

    func save(_ value: Word) throws {
        var word = value
        word.term = word.term.trimmed
        word.meaning = word.meaning.trimmed
        guard !word.term.isEmpty && !word.meaning.isEmpty else {
            throw PatterError(l("Add both the word and its translation.", "请填写原文和译文。"))
        }
        if let other = existing(word.term, pair: word.pair), other.id != word.id {
            throw PatterError(l("This word is already in your book.", "这个词已在单词本中。"))
        }
        var next = words
        if let index = next.firstIndex(where: { $0.id == word.id }) { next[index] = word }
        else { next.insert(word, at: 0) }
        try persist(next)
    }

    func remove(_ id: UUID) {
        do { try persist(words.filter { $0.id != id }) }
        catch { self.error = error.localizedDescription }
    }

    func clear() throws { try persist([]) }

    private func persist(_ next: [Word]) throws {
        try LocalData.write(next, to: file)
        words = next
    }

    static func csv(_ words: [Word]) -> String {
        func field(_ raw: String) -> String {
            let protect = raw.trimmed.first.map { "=+-@".contains($0) } ?? false
            return "\"" + (protect ? "'" : "") + raw.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        var rows = ["from,to,term,meaning,example,translation,note"]
        for word in words {
            rows.append([word.pair.from.code, word.pair.to.code, word.term, word.meaning, word.context,
                         word.translation, word.note].map(field).joined(separator: ","))
        }
        return "\u{feff}" + rows.joined(separator: "\r\n") + "\r\n"
    }
}
