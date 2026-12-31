import Foundation
import Observation

struct Entry: Codable, Identifiable, Equatable {
    var id = UUID()
    var date = Date()
    var source: String
    var result: String
    let pair: LanguagePair
    var starred = false
    var session: UUID?
    var start: TimeInterval?
    var end: TimeInterval?

    func sameText(as other: Self) -> Bool {
        source == other.source && result == other.result && pair == other.pair
    }
}

@Observable @MainActor final class HistoryStore {
    private(set) var entries: [Entry] = []
    var error: String?
    private let file: URL

    init(file: URL = URL.applicationSupportDirectory.appending(path: "Patter/History.json")) {
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do { entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: file)) }
        catch { self.error = error.localizedDescription }
    }

    func record(_ entry: Entry) {
        guard !entry.result.trimmed.isEmpty, entry.session != nil || entries.first?.sameText(as: entry) != true else { return }
        update { $0.insert(entry, at: 0) }
    }

    func starred(_ entry: Entry) -> Bool { entries.contains { $0.starred && $0.sameText(as: entry) } }

    func toggle(_ entry: Entry, keep: Bool) {
        update { array in
            if let index = array.firstIndex(where: { $0.starred && $0.sameText(as: entry) }) {
                if keep { array[index].starred = false } else { array.remove(at: index) }
            } else if let index = array.firstIndex(where: { $0.sameText(as: entry) }) {
                array[index].starred = true
            } else {
                var copy = entry
                if array.contains(where: { $0.id == copy.id }) { copy.id = UUID() }
                copy.starred = true
                array.insert(copy, at: 0)
            }
        }
    }

    func remove(_ id: UUID) { update { $0.removeAll { $0.id == id } } }
    func clear(keepStars: Bool) { update { $0.removeAll { !keepStars || !$0.starred } } }

    private func update(_ edit: (inout [Entry]) -> Void) {
        var next = entries
        edit(&next)
        if next.count > 1000 {
            next = Array(next.enumerated().compactMap { $0.offset < 1000 || $0.element.starred ? $0.element : nil })
        }
        do {
            try LocalData.write(next, to: file)
            entries = next
        } catch {
            self.error = error.localizedDescription
        }
    }
}
