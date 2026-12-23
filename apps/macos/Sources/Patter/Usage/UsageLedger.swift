import Foundation
import SQLite3

struct TokenUsage: Equatable {
    var input = 0
    var output = 0
    var cached = 0
    /// Counted from the text because the engine did not report tokens.
    var estimated = false

    /// Reads the fields OpenAI-compatible endpoints return for chat and transcription.
    init?(reported: [String: Any]?) {
        guard let reported else { return nil }
        func count(_ keys: String...) -> Int? { keys.lazy.compactMap { (reported[$0] as? NSNumber)?.intValue }.first }
        guard let input = count("prompt_tokens", "input_tokens"), input >= 0 else { return nil }
        self.input = input
        output = max(0, count("completion_tokens", "output_tokens") ?? 0)
        let details = reported["prompt_tokens_details"] as? [String: Any] ?? reported["input_token_details"] as? [String: Any]
        cached = max(0, (details?["cached_tokens"] as? NSNumber)?.intValue ?? count("prompt_cache_hit_tokens") ?? 0)
    }
    init(source: [String], output: [String]) {
        input = source.reduce(0) { $0 + Self.estimate($1) }
        self.output = output.reduce(0) { $0 + Self.estimate($1) }
        estimated = true
    }
    init() {}

    /// Current tokenizers average four Latin letters, two letters of other alphabets, or
    /// about 1.4 Chinese, Japanese or Korean characters per token.
    static func estimate(_ text: String) -> Int {
        var weight = 0.0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0..<0x250: weight += 0.25
            case 0x2E80..<0xA4D0, 0xAC00..<0xD7B0, 0xF900..<0xFB00, 0xFF00..<0xFFF0, 0x20000..<0x32000: weight += 0.7
            default: weight += 0.5
            }
        }
        return text.isEmpty ? 0 : max(1, Int(weight.rounded()))
    }
}

struct UsageRow: Equatable {
    var time: Date
    /// Empty for models that run on this Mac.
    var provider: String
    var model: String
    var requests = 0
    var input = 0
    var output = 0
    var cached = 0
    var estimated = 0
    var audioSeconds = 0.0
    var tokens: Int { input + output }
}

/// Token counts per 15 minutes, provider and model. The app and the Chrome host both write
/// here. It never holds text, addresses or credentials.
final class UsageLedger: @unchecked Sendable {
    static let shared = UsageLedger()
    static let interval: Int64 = 900

    private let queue = DispatchQueue(label: "app.patter.usage", qos: .utility)
    private let url: URL
    private var db: OpaquePointer?
    // Only the app and the Chrome host opt in. Benchmarks and tests leave the user's totals alone.
    private var recording: Bool
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL = URL.applicationSupportDirectory.appending(path: "Patter/Usage/usage.sqlite"), recording: Bool = false) {
        self.url = url; self.recording = recording
    }
    deinit { if let db { sqlite3_close(db) } }
    func start() { queue.async { self.recording = true } }
    func drain() { queue.sync {} }

    func record(provider: String, model: String, usage: TokenUsage = TokenUsage(), audioSeconds: Double = 0, at date: Date = Date()) {
        queue.async { [self] in
            guard recording, (try? open(create: true)) == true else { return }
            let sql = """
                INSERT INTO usage(slot,provider,model,requests,input,output,cached,estimated,audio) VALUES(?1,?2,?3,1,?4,?5,?6,?7,?8)
                ON CONFLICT(slot,provider,model) DO UPDATE SET requests=requests+1, input=input+?4, output=output+?5,
                cached=cached+?6, estimated=estimated+?7, audio=audio+?8
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            let seconds = Int64(date.timeIntervalSince1970)
            sqlite3_bind_int64(stmt, 1, seconds - seconds % Self.interval)
            sqlite3_bind_text(stmt, 2, provider, -1, transient)
            sqlite3_bind_text(stmt, 3, model, -1, transient)
            let estimated = usage.estimated ? usage.input + usage.output : 0
            for (index, value) in [(4, usage.input), (5, usage.output), (6, usage.cached), (7, estimated)] {
                sqlite3_bind_int64(stmt, Int32(index), Int64(value))
            }
            sqlite3_bind_double(stmt, 8, max(0, audioSeconds))
            sqlite3_step(stmt)
        }
    }

    func rows(from start: Date, to end: Date) async throws -> [UsageRow] {
        try await perform { [self] in
            guard try open(create: false) else { return [] }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT slot,provider,model,requests,input,output,cached,estimated,audio FROM usage WHERE slot>=? AND slot<? ORDER BY slot",
                                     -1, &stmt, nil) == SQLITE_OK else { throw failure() }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(start.timeIntervalSince1970))
            sqlite3_bind_int64(stmt, 2, Int64(end.timeIntervalSince1970.rounded(.up)))
            var result: [UsageRow] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                func int(_ column: Int32) -> Int { Int(sqlite3_column_int64(stmt, column)) }
                func text(_ column: Int32) -> String { sqlite3_column_text(stmt, column).map { String(cString: $0) } ?? "" }
                result.append(UsageRow(time: Date(timeIntervalSince1970: Double(int(0))), provider: text(1), model: text(2),
                                       requests: int(3), input: int(4), output: int(5), cached: int(6), estimated: int(7),
                                       audioSeconds: sqlite3_column_double(stmt, 8)))
            }
            return result
        }
    }

    /// Every provider and model on record, in order of first use.
    func series() async throws -> [UsageRow] {
        try await perform { [self] in
            guard try open(create: false) else { return [] }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT MIN(slot),provider,model FROM usage GROUP BY provider,model ORDER BY MIN(slot),provider,model",
                                     -1, &stmt, nil) == SQLITE_OK else { throw failure() }
            defer { sqlite3_finalize(stmt) }
            var result: [UsageRow] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                result.append(UsageRow(time: Date(timeIntervalSince1970: Double(sqlite3_column_int64(stmt, 0))),
                                       provider: sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
                                       model: sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""))
            }
            return result
        }
    }

    func clear() async throws {
        try await perform { [self] in
            guard try open(create: false) else { return }
            guard sqlite3_exec(db, "DELETE FROM usage", nil, nil, nil) == SQLITE_OK else { throw failure() }
        }
    }

    private func perform<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }
    private func failure() -> PatterError {
        PatterError(db.map { String(cString: sqlite3_errmsg($0)) } ?? l("Could not open the usage history.", "无法打开用量记录。"))
    }
    private func open(create: Bool) throws -> Bool {
        if db != nil { return true }
        guard create || FileManager.default.fileExists(atPath: url.path) else { return false }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let error = failure(); sqlite3_close(db); db = nil; throw error
        }
        sqlite3_busy_timeout(db, 2000)
        let schema = """
            PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS usage (
                slot INTEGER NOT NULL, provider TEXT NOT NULL, model TEXT NOT NULL, requests INTEGER NOT NULL,
                input INTEGER NOT NULL, output INTEGER NOT NULL, cached INTEGER NOT NULL, estimated INTEGER NOT NULL,
                audio REAL NOT NULL, PRIMARY KEY(slot, provider, model)
            ) WITHOUT ROWID;
            """
        // SQLite skips the busy handler while two processes switch the same new file to WAL.
        for _ in 0..<40 {
            let status = sqlite3_exec(db, schema, nil, nil, nil)
            if status == SQLITE_OK { return true }
            guard status == SQLITE_BUSY || status == SQLITE_LOCKED else { break }
            sqlite3_sleep(25)
        }
        let error = failure(); sqlite3_close(db); db = nil; throw error
    }
}
