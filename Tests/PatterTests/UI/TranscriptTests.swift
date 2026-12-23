import Foundation
import SQLite3
import XCTest
@testable import Patter

final class TranscriptTests: XCTestCase {
    private let second: UInt64 = 1_000_000_000
    private func row(_ source: UInt64, _ segment: UInt64, _ start: UInt64, _ value: String, mt: String? = nil) -> Caption {
        Caption(id: .init(source: source, epoch: 1, segment: segment), sourceID: source, source: "同/名",
                start: start, end: start + second, text: value, translation: mt)
    }
    private func temporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return dir
    }

    func testWordTimingSurvivesLateTranslationAndEscapesOnlyWebVTT() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "words.sqlite")
        let archive = TranscriptArchive(url: url)
        let session = UUID()
        var line = row(1, 1, 2 * second, "你，好 <A&B>!")
        line.words = [.init(word: "你", start: 0, end: 0.24),
                      .init(word: "好", start: 0.24, end: 0.45),
                      .init(word: "<A&B>", start: 0.51, end: 0.95)]
        archive.append(line, session: session, date: Date()) { XCTFail($0.localizedDescription) }
        let late = row(1, 1, 2 * second, line.text, mt: "<Hello>")
        archive.append(late, session: session, date: Date(), updateOnly: true) { XCTFail($0.localizedDescription) }
        archive.drain()
        let records = try await TranscriptArchive(url: url).lines(in: session.uuidString)
        var saved = try XCTUnwrap(records.first)
        XCTAssertEqual(saved.words, line.words)
        var index = 0
        func render(_ format: TranscriptFormat) -> String {
            TranscriptExport.render(saved, origin: second, format: format, index: &index)
        }
        XCTAssertTrue(render(.vtt).contains("你，<00:00:01.240>好 <00:00:01.510>&lt;A&amp;B&gt;!\n&lt;Hello&gt;"))
        XCTAssertTrue(render(.srt).contains("你，好 &lt;A&amp;B&gt;!"))
        XCTAssertTrue(render(.txt).contains(line.text))
        saved.words = [.init(word: "Hello", start: 0.2, end: 0.3)]
        XCTAssertFalse(render(.vtt).contains("<00:"))
    }

    @MainActor func testStreamingTranslationIsVisibleButOnlyFinalsEnterHistory() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = TranscriptArchive(url: dir.appending(path: "streaming.sqlite"))
        let state = AppState(archive: archive, saveTranscripts: { true })
        let emit = try XCTUnwrap(state.pipeline.onEvent)
        emit(.started(1, 1, "A"))
        for segment in UInt64(0)...2 {
            func update(_ mt: String?, pending: Bool) -> Caption {
                var line = row(1, segment, segment * second, "Good morning", mt: mt)
                line.translationPending = pending
                line.speakerTurns = [.init(start: 0, end: 1, speakers: [1], text: line.text, translation: mt)]
                return line
            }
            emit(.caption(update(nil, pending: true)))
            emit(.caption(update("早", pending: true)))
            XCTAssertEqual(state.latest[1]?.translation, "早")
            XCTAssertNil(state.captions.last?.translation)
            XCTAssertNil(state.captions.last?.speakerTurns.first?.translation)
            XCTAssertFalse(try XCTUnwrap(state.captions.last).translationPending)
            switch segment {
            case 0:
                emit(.caption(update("早安", pending: false)))
                XCTAssertEqual(state.latest[1]?.translation, "早安")
            case 1:
                emit(.caption(update(nil, pending: false)))
                XCTAssertNil(state.latest[1]?.translation)
                XCTAssertFalse(try XCTUnwrap(state.latest[1]).translationPending)
            default: emit(.stopped(1, 1))
            }
        }
        archive.drain()
        let sessions = try await archive.sessions()
        let records = try await archive.lines(in: XCTUnwrap(sessions.first).id)
        XCTAssertEqual(records.map(\.translation), ["早安", nil, nil])
        XCTAssertEqual(records.map { $0.speakerTurns.first?.translation }, ["早安", nil, nil])
        XCTAssertEqual(state.captions.map(\.translation), ["早安", nil, nil])
    }

    @MainActor func testBoundedLiveWindowKeepsFullHistoryAndNeverRevivesTrimmedCaptions() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appending(path: "history.sqlite")
        let archive = TranscriptArchive(url: dbURL)
        var saving = true
        let state = AppState(archive: archive, transcriptLimit: 3, saveTranscripts: { saving })
        let emit = try XCTUnwrap(state.pipeline.onEvent)
        emit(.started(7, 1, "A"))
        for i in 0..<8 { emit(.caption(row(7, UInt64(i), UInt64(i) * second, "Line \(i)"))) }
        XCTAssertTrue(state.running)
        XCTAssertEqual(state.captions.map(\.id.segment), [5, 6, 7])
        XCTAssertEqual(state.trimmedLines, 5)
        XCTAssertEqual(state.transcriptOrigin, 0)
        emit(.preview(row(7, 0, 0, "old preview")))
        emit(.caption(row(7, 0, 0, "Line 0", mt: "归档译文")))
        XCTAssertEqual(state.latest[7]?.text, "Line 7")
        XCTAssertEqual(state.captions.count, 3)
        saving = false
        emit(.caption(row(7, 8, 8 * second, "private")))
        saving = true
        for i in 9...12 { emit(.caption(row(7, UInt64(i), UInt64(i) * second, "Line \(i)"))) }
        emit(.caption(row(7, 8, 8 * second, "private", mt: "private too")))

        archive.drain()
        let reopened = TranscriptArchive(url: dbURL)
        let sessions = try await reopened.sessions()
        let session = try XCTUnwrap(sessions.first)
        XCTAssertEqual(session.count, 12)
        let records = try await reopened.lines(in: session.id)
        XCTAssertEqual(records.first?.translation, "归档译文")
        XCTAssertFalse(records.contains { $0.text == "private" })
        let page = try await reopened.lines(in: session.id, source: 7, search: "LINE", offset: 5, limit: 2)
        XCTAssertEqual(page.map(\.id.segment), [5, 6])
        let out = dir.appending(path: "all.txt")
        try await reopened.export(session, source: nil, search: "", format: .txt, split: false, to: out)
        let text = try String(contentsOf: out, encoding: .utf8)
        XCTAssertTrue(text.contains("Line 0\n归档译文"))
        XCTAssertTrue(text.contains("Line 12"))
        try await state.deleteArchivedSession(session.id)
        emit(.caption(row(7, 1, second, "Line 1", mt: "late")))
        emit(.caption(row(7, 13, 13 * second, "new")))
        archive.drain()
        let afterDelete = try await reopened.sessions()
        XCTAssertTrue(afterDelete.isEmpty)
        emit(.stopped(7, 1))
        emit(.caption(row(7, 14, 14 * second, "stale generation")))
        XCTAssertEqual(state.captions.last?.text, "new")
        state.clearTranscript(); XCTAssertNil(state.transcriptOrigin); XCTAssertEqual(state.trimmedLines, 0)
    }

    func testSharedTimelineSplitExportsTurnsAndPreservesOldFileOnFailure() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origin = 105 * second
        var a = row(7, 1, origin, "Hello", mt: "你好")
        a.speakerTurns = [.init(start: 0.125, end: 0.625, speakers: [1, 2], text: "One & <two>", translation: "一和二")]
        let b = row(8, 1, origin + second / 2, "Second", mt: "第二")
        for format in [TranscriptFormat.srt, .vtt] {
            let tracks = dir.appending(path: format.rawValue)
            try TranscriptExport.write(to: tracks, format: format, split: true, origin: origin) { append in try append(a); try append(b) }
            let files = try FileManager.default.contentsOfDirectory(at: tracks, includingPropertiesForKeys: nil).sorted { $0.path < $1.path }
            XCTAssertEqual(files.count, 2)
            let first = try String(contentsOf: files[0], encoding: .utf8)
            let second = try String(contentsOf: files[1], encoding: .utf8)
            let separator = format == .srt ? "," : "."
            XCTAssertTrue(first.contains("00:00:00\(separator)125 --> 00:00:00\(separator)625"))
            XCTAssertTrue(first.contains(a.speakerTurns[0].label))
            XCTAssertTrue(first.contains("One &amp; &lt;two&gt;\n一和二"))
            XCTAssertTrue(second.contains("1\n00:00:00\(separator)500 --> 00:00:01\(separator)500\nSecond\n第二"))
            XCTAssertEqual(first.hasPrefix("WEBVTT\n\n"), format == .vtt)
        }
        let file = dir.appending(path: "existing.txt")
        try "original".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try TranscriptExport.write(to: file, format: .txt, split: false, origin: origin) { append in
            try append(a); throw CocoaError(.fileWriteUnknown)
        })
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original")
        try TranscriptExport.write(to: file, format: .txt, split: false, origin: origin) { append in try append(b) }
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("[00:00:00] 同/名\nSecond\n第二"))
    }

    @MainActor func testDefaultWindowContinuesPastTenThousandFinalsWithoutWritingTemporaryMode() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appending(path: "history.sqlite")
        let state = AppState(archive: TranscriptArchive(url: db), saveTranscripts: { false })
        let emit = try XCTUnwrap(state.pipeline.onEvent)
        emit(.started(1, 1, "Test"))
        for n in UInt64(0)...10_025 { emit(.caption(row(1, n, n * second, "Caption \(n)"))) }
        XCTAssertTrue(state.running)
        XCTAssertLessThanOrEqual(state.captions.count, 10_000)
        XCTAssertEqual(state.trimmedLines + state.captions.count, 10_026)
        XCTAssertEqual(state.latest[1]?.id.segment, 10_025)
        XCTAssertEqual(state.transcriptOrigin, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: db.path))
    }

    func testIndependentArchiveConnectionsWriteConcurrentlyAndDeletionRevokesLiveWriter() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "shared.sqlite")
        let desktop = TranscriptArchive(url: url), browser = TranscriptArchive(url: url)
        let desktopID = UUID(), browserID = UUID(), date = Date()
        func append(_ store: TranscriptArchive, _ id: UUID, _ line: Caption) {
            store.append(line, session: id, date: date) { error in XCTFail(error.localizedDescription) }
        }
        for n in UInt64(0)..<40 {
            append(desktop, desktopID, row(1, n, n * second, "Desktop"))
            append(browser, browserID, row(5, n, n * second, "Browser"))
        }
        desktop.drain(); browser.drain()
        let initial = try await desktop.sessions()
        XCTAssertEqual(initial.map(\.count).sorted(), [40, 40])
        try await desktop.delete(browserID.uuidString)
        append(browser, browserID, row(5, 41, 41 * second, "Late final"))
        append(desktop, desktopID, row(1, 41, 41 * second, "Still active"))
        desktop.drain(); browser.drain()
        let remaining = try await browser.sessions()
        XCTAssertEqual(remaining.map(\.id), [desktopID.uuidString])
        XCTAssertEqual(remaining.first?.count, 41)
    }

    func testPreUpgradeHistoryReopensAndNewSessionsPreserveLeadingSilence() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "old.sqlite")
        var old: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &old), SQLITE_OK)
        let schema = """
          CREATE TABLE lines(session TEXT,created REAL,source INTEGER,epoch INTEGER,segment INTEGER,
          name TEXT,start INTEGER,end INTEGER,original TEXT,translation TEXT,turns BLOB,
          PRIMARY KEY(session,source,epoch,segment));
          INSERT INTO lines VALUES('old',0,1,1,0,'Speaker',7000000000,8000000000,'Old',NULL,NULL);
          """
        XCTAssertEqual(sqlite3_exec(old, schema, nil, nil, nil), SQLITE_OK)
        sqlite3_close(old)
        let history = TranscriptArchive(url: url)
        let sessions = try await history.sessions()
        XCTAssertEqual(sessions.first?.origin, 7 * second)
        var line = row(3, 0, 35 * second, "After five seconds")
        line.timelineOrigin = 30 * second
        let id = UUID()
        history.append(line, session: id, date: Date()) { XCTFail($0.localizedDescription) }
        let updated = try await history.sessions()
        let session = try XCTUnwrap(updated.first { $0.id == id.uuidString })
        XCTAssertEqual(session.origin, 30 * second)
        let out = dir.appending(path: "silence.vtt")
        try await history.export(session, source: 3, search: "", format: .vtt, split: false, to: out)
        XCTAssertTrue(try String(contentsOf: out, encoding: .utf8).contains("00:00:05.000 --> 00:00:06.000"))
    }

    func testSplitExportTruncatesLongUTF8SourceNamesOnCharacterBoundaries() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // 35 CJK characters (105 UTF-8 bytes, where 96 divides cleanly, so add 1 ASCII byte before CJK so byte 96 lands mid-3-byte scalar!)
        let trickySource = "A" + String(repeating: "圖書館🎙️", count: 20)
        let line = Caption(id: .init(source: 42, epoch: 1, segment: 0), sourceID: 42, source: trickySource,
                           start: second, end: 2 * second, text: "Hello", translation: "你好")
        let outDir = dir.appending(path: "split-utf8")
        try TranscriptExport.write(to: outDir, format: .srt, split: true, origin: second) { append in
            try append(line)
        }
        let files = try FileManager.default.contentsOfDirectory(at: outDir, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        let filename = try XCTUnwrap(files.first?.lastPathComponent)
        XCTAssertFalse(filename.contains("\u{FFFD}"), "Truncated filename must never contain UTF-8 replacement char: \(filename)")
        XCTAssertTrue(filename.hasPrefix("42-A圖書館"))
    }
}
