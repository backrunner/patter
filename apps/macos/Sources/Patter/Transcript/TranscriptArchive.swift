import Foundation
import SQLite3
import PatterLanguageKit

struct ArchivedSession: Identifiable {
    let id: String
    let date: Date
    let count: Int
    let sources: String
    let origin: UInt64
}

/// A finalized original and its later translation use the same database key.
final class TranscriptArchive {
    private let queue = DispatchQueue(label: "app.patter.transcript-archive", qos: .utility)
    private let url: URL
    private var db: OpaquePointer?
    private var schemaReady = false
    // Each application/Chrome host owns one live archive session at a time.
    // Only its first final may create the session. An external deletion removes
    // all rows atomically; continued writes by this host then affect zero rows.
    private var writingSession: UUID?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL = URL.applicationSupportDirectory.appending(path: "Patter/History/transcripts.sqlite")) { self.url = url }
    deinit { if let db { sqlite3_close(db) } }
    func drain() { queue.sync {} }

    private func failure() -> PatterError {
        PatterError(db.map { String(cString: sqlite3_errmsg($0)) } ?? l("Could not open transcript history.", "无法打开转写历史。"))
    }
    private func open(create: Bool) throws -> Bool {
        if db != nil && (schemaReady || !create) { return true }
        if !create && db == nil {
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            let roFlags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
            let fallbackFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
            if sqlite3_open_v2(url.path, &db, roFlags, nil) != SQLITE_OK {
                sqlite3_close(db); db = nil
                guard sqlite3_open_v2(url.path, &db, fallbackFlags, nil) == SQLITE_OK else {
                    let error = failure(); sqlite3_close(db); db = nil; throw error
                }
            }
            sqlite3_busy_timeout(db, 2000)
            var foundColumns = Set<String>()
            let infoStmt = try statement("SELECT name FROM pragma_table_info('lines')")
            while sqlite3_step(infoStmt) == SQLITE_ROW {
                if let col = readText(infoStmt, 0) { foundColumns.insert(col) }
            }
            sqlite3_finalize(infoStmt)
            if foundColumns.isEmpty {
                sqlite3_close(db); db = nil
                return false
            }
            if foundColumns.isSuperset(of: ["origin", "words"]) {
                schemaReady = true
                return true
            }
            // Existing legacy DB lacks `origin`/`words`: close and upgrade through the writer path below.
            sqlite3_close(db); db = nil
        }
        if db == nil {
            guard create || FileManager.default.fileExists(atPath: url.path) else { return false }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
                let error = failure(); sqlite3_close(db); db = nil; throw error
            }
            sqlite3_busy_timeout(db, 2000)
        }
        let schema = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS lines (
            session TEXT NOT NULL, created REAL NOT NULL, source INTEGER NOT NULL, epoch INTEGER NOT NULL,
            segment INTEGER NOT NULL, name TEXT NOT NULL, start INTEGER NOT NULL, end INTEGER NOT NULL,
            original TEXT NOT NULL, translation TEXT, turns BLOB, origin INTEGER, words BLOB,
            PRIMARY KEY(session, source, epoch, segment)
        );
        CREATE INDEX IF NOT EXISTS session_time ON lines(session, start);
        """
        // Simultaneous first opens can both read journal_mode and then contend
        // on the WAL upgrade. SQLite skips the busy handler on that lock upgrade.
        var status = sqlite3_exec(db, schema, nil, nil, nil)
        let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        while (status == SQLITE_BUSY || status == SQLITE_LOCKED) && DispatchTime.now().uptimeNanoseconds < deadline {
            sqlite3_sleep(25)
            status = sqlite3_exec(db, schema, nil, nil, nil)
        }
        guard status == SQLITE_OK else {
            let error = failure(); sqlite3_close(db); db = nil; throw error
        }
        var existingCols = Set<String>()
        let checkStmt = try statement("SELECT name FROM pragma_table_info('lines')")
        while sqlite3_step(checkStmt) == SQLITE_ROW {
            if let col = readText(checkStmt, 0) { existingCols.insert(col) }
        }
        sqlite3_finalize(checkStmt)
        if !existingCols.isSuperset(of: ["origin", "words"]) {
            do {
                // A second host can open a pre-upgrade database simultaneously.
                // Acquire the writer lock before deciding whether migration is due.
                guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw failure() }
                for (name, type) in [("origin", "INTEGER"), ("words", "BLOB")] {
                    let columns = try statement("SELECT 1 FROM pragma_table_info('lines') WHERE name='\(name)'")
                    let step = sqlite3_step(columns)
                    sqlite3_finalize(columns)
                    if step == SQLITE_DONE {
                        let sql = "ALTER TABLE lines ADD COLUMN \(name) \(type)"
                        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
                    } else if step != SQLITE_ROW { throw failure() }
                }
                guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw failure() }
            } catch {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                sqlite3_close(db); db = nil
                throw error
            }
        }
        schemaReady = true
        return true
    }
    private func statement(_ sql: String) throws -> OpaquePointer {
        var ptr: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &ptr, nil) == SQLITE_OK, let ptr else { throw failure() }
        return ptr
    }
    private func text(_ value: String, _ index: Int32, _ stmt: OpaquePointer) {
        sqlite3_bind_text(stmt, index, value, -1, transient)
    }
    private func readText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        sqlite3_column_text(stmt, index).map { String(cString: $0) }
    }

    func append(_ line: Caption, session: UUID, date: Date, updateOnly: Bool = false, onError: @escaping (Error) -> Void) {
        queue.async { [self] in
            do {
                guard try open(create: !updateOnly) else { return }
                let stmt = try statement(updateOnly ? """
                    UPDATE lines SET translation=COALESCE(?10,translation), turns=COALESCE(?11,turns), words=COALESCE(?14,words)
                    WHERE session=?1 AND source=?3 AND epoch=?4 AND segment=?5
                    """ : """
                    INSERT INTO lines(session,created,source,epoch,segment,name,start,end,original,translation,turns,origin,words)
                    SELECT ?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?13,?14
                    WHERE ?12 OR EXISTS(SELECT 1 FROM lines WHERE session=?1)
                    ON CONFLICT(session,source,epoch,segment) DO UPDATE SET
                    translation=COALESCE(excluded.translation,lines.translation),
                    words=COALESCE(excluded.words,lines.words),
                    turns=CASE WHEN excluded.translation IS NULL THEN COALESCE(lines.turns,excluded.turns)
                               ELSE COALESCE(excluded.turns,lines.turns) END
                    """)
                defer { sqlite3_finalize(stmt) }
                text(session.uuidString, 1, stmt)
                sqlite3_bind_double(stmt, 2, date.timeIntervalSince1970)
                for (i, n) in [(3, line.id.source), (4, line.id.epoch), (5, line.id.segment), (7, line.start), (8, line.end)] {
                    sqlite3_bind_int64(stmt, Int32(i), Int64(bitPattern: n))
                }
                text(line.source, 6, stmt)
                text(line.text, 9, stmt)
                if let translation = line.translation { text(translation, 10, stmt) }
                if !line.speakerTurns.isEmpty {
                    let data = try JSONEncoder().encode(line.speakerTurns)
                    _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 11, $0.baseAddress, Int32($0.count), transient) }
                }
                if let words = line.words, !words.isEmpty {
                    let data = try JSONEncoder().encode(words)
                    _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 14, $0.baseAddress, Int32($0.count), transient) }
                }
                if !updateOnly {
                    sqlite3_bind_int(stmt, 12, writingSession == session ? 0 : 1)
                    if let origin = line.timelineOrigin { sqlite3_bind_int64(stmt, 13, Int64(bitPattern: min(line.start, origin))) }
                }
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw failure() }
                if !updateOnly, sqlite3_changes(db) > 0 { writingSession = session }
            } catch { DispatchQueue.main.async { onError(error) } }
        }
    }

    private func query<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }

    func sessions() async throws -> [ArchivedSession] {
        try await query { [self] in
            guard try open(create: false) else { return [] }
            let stmt = try statement("SELECT session,MIN(created),COUNT(*),group_concat(DISTINCT name),MIN(COALESCE(origin,start)) FROM lines GROUP BY session ORDER BY MIN(created) DESC")
            defer { sqlite3_finalize(stmt) }
            var result: [ArchivedSession] = []
            var step = sqlite3_step(stmt)
            while step == SQLITE_ROW {
                result.append(ArchivedSession(id: readText(stmt, 0)!, date: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
                                              count: Int(sqlite3_column_int64(stmt, 2)), sources: readText(stmt, 3) ?? "",
                                              origin: UInt64(bitPattern: sqlite3_column_int64(stmt, 4))))
                step = sqlite3_step(stmt)
            }
            guard step == SQLITE_DONE else { throw failure() }
            return result
        }
    }
    func sourceNames(in session: String) async throws -> [UInt64: String] {
        try await query { [self] in
            guard try open(create: false) else { return [:] }
            let stmt = try statement("SELECT source,MAX(name) FROM lines WHERE session=? GROUP BY source")
            defer { sqlite3_finalize(stmt) }
            text(session, 1, stmt)
            var result = [UInt64: String]()
            var step = sqlite3_step(stmt)
            while step == SQLITE_ROW {
                result[UInt64(bitPattern: sqlite3_column_int64(stmt, 0))] = readText(stmt, 1) ?? ""
                step = sqlite3_step(stmt)
            }
            guard step == SQLITE_DONE else { throw failure() }
            return result
        }
    }
    // All calls run on the SQLite queue. The reader can stop after one screenful.
    private func visit(_ session: String, source: UInt64?, search: String, offset: Int = 0, limit: Int? = nil,
                       bySource: Bool = false, _ receive: (Caption) throws -> Void) throws {
        guard try open(create: false) else { return }
        let order = bySource ? "source,start,epoch,segment" : "start,source,epoch,segment"
        let useSQLPaging = search.isEmpty && limit != nil
        let stmt = try statement("SELECT source,epoch,segment,name,start,end,original,translation,turns,words FROM lines WHERE session=?1"
            + (source == nil ? "" : " AND source=?2") + " ORDER BY " + order + (useSQLPaging ? " LIMIT ?3 OFFSET ?4" : ""))
        defer { sqlite3_finalize(stmt) }
        text(session, 1, stmt)
        if let source { sqlite3_bind_int64(stmt, 2, Int64(bitPattern: source)) }
        if let limit, useSQLPaging {
            sqlite3_bind_int64(stmt, 3, Int64(limit))
            sqlite3_bind_int64(stmt, 4, Int64(offset))
        }
        var remaining = useSQLPaging ? 0 : offset
        var returned = 0
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            func value(_ i: Int32) -> UInt64 { UInt64(bitPattern: sqlite3_column_int64(stmt, i)) }
            var line = Caption(id: .init(source: value(0), epoch: value(1), segment: value(2)), sourceID: value(0),
                               source: readText(stmt, 3) ?? "", start: value(4), end: value(5),
                               text: readText(stmt, 6) ?? "", translation: readText(stmt, 7))
            if let bytes = sqlite3_column_blob(stmt, 8) {
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 8)))
                line.speakerTurns = try JSONDecoder().decode([SpeakerTurn].self, from: data)
            }
            if let bytes = sqlite3_column_blob(stmt, 9) {
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 9)))
                line.words = try JSONDecoder().decode([TimedWord].self, from: data)
            }
            if line.matchesTranscript(search) {
                if remaining > 0 { remaining -= 1 }
                else {
                    try receive(line)
                    returned += 1
                    if returned == limit { return }
                }
            }
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else { throw failure() }
    }
    func lines(in session: String, source: UInt64? = nil, search: String = "", offset: Int = 0, limit: Int? = nil) async throws -> [Caption] {
        try await query { [self] in
            var result: [Caption] = []
            try visit(session, source: source, search: search, offset: offset, limit: limit) { result.append($0) }
            return result
        }
    }
    func export(_ session: ArchivedSession, source: UInt64?, search: String, format: TranscriptFormat, split: Bool, to url: URL) async throws {
        // Flush the queued finals and let the WAL reader hold its own snapshot.
        // A long export must not block new transcription writes.
        try await query {}
        let reader = TranscriptArchive(url: self.url)
        try await reader.query {
            try TranscriptExport.write(to: url, format: format, split: split, origin: session.origin) { append in
                try reader.visit(session.id, source: source, search: search, bySource: split, append)
            }
        }
    }
    func delete(_ session: String) async throws {
        try await query { [self] in
            guard try open(create: false) else { return }
            let stmt = try statement("DELETE FROM lines WHERE session=?")
            defer { sqlite3_finalize(stmt) }
            text(session, 1, stmt)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw failure() }
        }
    }
}
