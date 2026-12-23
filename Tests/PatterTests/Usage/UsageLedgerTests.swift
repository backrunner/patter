import XCTest
@testable import Patter

final class UsageLedgerTests: XCTestCase {
    private func temporary() -> URL { FileManager.default.temporaryDirectory.appending(path: "patter-usage-\(UUID().uuidString)/usage.sqlite") }
    private func usage(_ input: Int, _ output: Int, estimated: Bool = false) -> TokenUsage {
        var value = TokenUsage()
        value.input = input; value.output = output; value.estimated = estimated
        return value
    }

    func testTotalsMergePerQuarterHourAcrossConnections() async throws {
        let url = temporary()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let app = UsageLedger(url: url, recording: true), chrome = UsageLedger(url: url, recording: true)
        let time = Date(timeIntervalSince1970: 1_798_000_200)
        app.record(provider: "Example", model: "small", usage: usage(100, 20), at: time)
        chrome.record(provider: "Example", model: "small", usage: usage(30, 5), at: time.addingTimeInterval(60))
        chrome.record(provider: "", model: "local", usage: usage(10, 8, estimated: true), at: time)
        app.record(provider: "Example", model: "small", usage: usage(1, 1), at: time.addingTimeInterval(3_600))
        app.drain(); chrome.drain()
        let rows = try await app.rows(from: time.addingTimeInterval(-900), to: time.addingTimeInterval(1_800))
        XCTAssertEqual(rows.count, 2)
        let cloud = try XCTUnwrap(rows.first { $0.provider == "Example" })
        XCTAssertEqual([cloud.requests, cloud.input, cloud.output, cloud.estimated], [2, 130, 25, 0])
        XCTAssertEqual(rows.first { $0.provider.isEmpty }?.estimated, 18)
        let series = try await chrome.series()
        XCTAssertEqual(Set(series.map(\.model)), ["small", "local"])
        try await app.clear()
        let empty = try await chrome.series()
        XCTAssertTrue(empty.isEmpty)
    }

    func testNothingIsRecordedOrCreatedUntilStarted() async throws {
        let url = temporary()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let ledger = UsageLedger(url: url)
        ledger.record(provider: "Example", model: "small", usage: usage(1, 1))
        ledger.drain()
        let rows = try await ledger.rows(from: .distantPast, to: .distantFuture)
        XCTAssertTrue(rows.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testReportedTokensAcceptEachServiceSpelling() {
        XCTAssertNil(TokenUsage(reported: nil))
        XCTAssertNil(TokenUsage(reported: ["total_tokens": 5]))
        let chat = TokenUsage(reported: ["prompt_tokens": 12, "completion_tokens": 7, "prompt_tokens_details": ["cached_tokens": 4]])
        XCTAssertEqual(chat.map { [$0.input, $0.output, $0.cached] }, [12, 7, 4])
        let deepSeek = TokenUsage(reported: ["prompt_tokens": 12, "completion_tokens": 7, "prompt_cache_hit_tokens": 8])
        XCTAssertEqual(deepSeek?.cached, 8)
        XCTAssertEqual(TokenUsage(reported: ["input_tokens": 3, "output_tokens": 2])?.output, 2)
        XCTAssertTrue(TokenUsage(source: ["The library opens on Friday."], output: ["图书馆周五开放。"]).estimated)
        XCTAssertEqual(TokenUsage.estimate(""), 0)
    }

    func testPeriodsFollowTheCalendar() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York")); calendar.firstWeekday = 2
        func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date { calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))! }
        // The clocks go forward on this day, so it has 23 hours.
        XCTAssertEqual(UsageRange.day.interval(containing: date(2026, 3, 8), calendar: calendar).duration, 23 * 3_600)
        XCTAssertEqual(UsageRange.week.interval(containing: date(2026, 12, 23), calendar: calendar).start, date(2026, 12, 21, 0))
        XCTAssertEqual(UsageRange.month.move(date(2026, 3, 31), by: -1, calendar: calendar), date(2026, 2, 1, 0))
        XCTAssertEqual(UsageRange.year.move(date(2026, 12, 23), by: 1, calendar: calendar), date(2027, 1, 1, 0))
    }

    func testSummaryKeepsColorsWithSeriesAndFoldsTheSmallest() {
        let start = UsageRange.week.interval(containing: Date()).start
        func row(_ model: String, _ tokens: Int, day: Double = 0) -> UsageRow {
            UsageRow(time: start.addingTimeInterval(day * 86_400 + 3_600), provider: "Example", model: model, requests: 1, input: tokens)
        }
        func summary(_ rows: [UsageRow], known: [String], _ grouping: UsageGrouping = .model) -> UsageSummary {
            UsageSummary(rows, known: known.map { UsageSeries(provider: "Example", model: $0) }, grouping: grouping, range: .week,
                         interval: UsageRange.week.interval(containing: Date()))
        }
        let both = summary([row("a", 10), row("b", 90)], known: ["a", "b"])
        XCTAssertEqual(both.lines.map(\.series.model), ["b", "a"])
        XCTAssertEqual(both.lines.map(\.slot), [1, 0])
        XCTAssertEqual(summary([row("b", 90)], known: ["a", "b"]).lines.map(\.slot), [1], "b keeps its color when a is absent")
        let names = (0..<11).map { "m\($0)" }
        let many = summary(names.enumerated().map { row($1, 100 - $0) }, known: names)
        XCTAssertEqual(many.lines.filter { $0.slot == UsageSummary.other }.count, 3)
        XCTAssertEqual(Set(many.lines.prefix(8).map(\.slot)), Set(0..<8))
        XCTAssertEqual(many.columns.count, 1)
        XCTAssertEqual(many.columns[0].total, many.total.tokens)
        XCTAssertEqual(summary([row("a", 10), row("b", 90, day: 2)], known: [], .provider).lines.count, 1)
    }
}
