import Foundation

/// An explicit snapshot, independent of translation history. Only the validated
/// YouTube identifier can be retained. Local media, paths and takes stay out.
struct SavedLesson: Codable, Sendable {
    struct Summary: Codable, Identifiable, Equatable, Sendable {
        let id: UUID
        let title: String
        let date: Date
        let pair: LanguagePair
        let count: Int
        let index: Int
        let youTubeID: String?
    }

    let summary: Summary
    let rows: [Entry]

    @MainActor init(_ study: StudySession, title: String) throws {
        guard !title.trimmed.isEmpty, title.trimmed.count <= 120, study.rows.indices.contains(study.index) else {
            throw PatterError(l("Give this practice a title of up to 120 characters.", "请填写练习标题，最多 120 个字符。"))
        }
        summary = Summary(id: study.lessonID, title: title.trimmed, date: Date(), pair: study.pair,
                          count: study.rows.count, index: study.index, youTubeID: study.player.video?.id)
        rows = study.rows
    }

    func video() throws -> YouTubeVideo? {
        guard let id = summary.youTubeID else { return nil }
        let video = try YouTubeVideo("https://youtu.be/" + id)
        guard id == video.id else { throw CocoaError(.fileReadCorruptFile) }
        return video
    }
}

/// One atomic, protected file per lesson. Reading the shelf does not instantiate
/// the thousands of caption entries an individual video can contain.
actor LessonArchive {
    private struct Header: Decodable {
        let summary: SavedLesson.Summary
    }
    private let directory: URL
    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Patter/Lessons")) {
        self.directory = directory
    }

    private func file(_ id: UUID) -> URL { directory.appending(path: id.uuidString + ".json") }

    func list() throws -> [SavedLesson.Summary] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                options: .skipsHiddenFiles)
        let decoder = JSONDecoder()
        var result = [SavedLesson.Summary]()
        for url in files where url.pathExtension == "json" {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { continue }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            if let header = try? decoder.decode(Header.self, from: data), header.summary.id == id {
                result.append(header.summary)
            }
        }
        return result.sorted { $0.date > $1.date }
    }

    func save(_ lesson: SavedLesson) throws {
        try LocalData.write(lesson, to: file(lesson.summary.id))
    }

    func read(_ id: UUID) throws -> SavedLesson {
        let data = try Data(contentsOf: file(id), options: .mappedIfSafe)
        let lesson = try JSONDecoder().decode(SavedLesson.self, from: data)
        guard lesson.summary.id == id, lesson.rows.count == lesson.summary.count,
              lesson.rows.indices.contains(lesson.summary.index) else { throw CocoaError(.fileReadCorruptFile) }
        return lesson
    }

    func remove(_ id: UUID) throws { try FileManager.default.removeItem(at: file(id)) }
    func clear() throws {
        if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
    }
}
