import Foundation
import XCTest
@testable import Patter

@MainActor
final class BrowserDocumentCacheTests: XCTestCase {
    func testExactDocumentRouteTargetAndBounds() async throws {
        let cache = BrowserDocumentTranslationCache(maxEntries: 2, maxBytes: 80)
        let pageTwo = BrowserDocumentTranslationCache()
        let id = UUID()
        let url = URL(string: "https://fixture.invalid/v1")!
        let first = BrowserDocumentTranslationCache.Engine.remote(id, url, "one", nil, Data([0]))
        let second = BrowserDocumentTranslationCache.Engine.remote(id, url, "two", nil, Data([0]))
        let rotated = BrowserDocumentTranslationCache.Engine.remote(id, url, "two", nil, Data([1]))
        var calls = 0
        func check(_ input: String, _ target: String, _ engine: BrowserDocumentTranslationCache.Engine,
                   _ owner: BrowserDocumentTranslationCache, _ expected: Int) async throws {
            _ = try await owner.translate(input, target: target, engine: engine) { calls += 1; return input }
            XCTAssertEqual(calls, expected)
        }
        try await check("line", "zh-Hans", first, cache, 1)
        try await check("line", "zh-Hans", first, cache, 1)
        try await check("line", "zh-Hans", first, pageTwo, 2)
        try await check("line", "zh-Hant", first, cache, 3)
        try await check("line", "zh-Hant", second, cache, 4)
        try await check("line", "zh-Hant", rotated, cache, 5)
        try await check("line B", "zh-Hant", rotated, cache, 6)
        try await check("line C", "zh-Hant", rotated, cache, 7)
        try await check("line", "zh-Hant", rotated, cache, 8)
        let large = String(repeating: "x", count: 49)
        try await check(large, "zh-Hant", rotated, cache, 9)
        try await check(large, "zh-Hant", rotated, cache, 10)
        cache.clear()
        try await check("line", "zh-Hant", rotated, cache, 11)
    }

    func testClearDuringTranslationDoesNotPopulateANewDocument() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let moved = directory.appendingPathExtension("previous")
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: moved)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func engine() throws -> BrowserDocumentTranslationCache.Engine {
            .local(try XCTUnwrap(BrowserDocumentTranslationCache.LocalVersion(directory: directory)))
        }
        let cache = BrowserDocumentTranslationCache()
        _ = try await cache.translate("one", target: "English", engine: engine()) { cache.clear(); return "expired" }
        let fresh = try await cache.translate("one", target: "English", engine: engine()) { "fresh" }
        XCTAssertEqual(fresh, "fresh")
        try FileManager.default.moveItem(at: directory, to: moved)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let afterReplacement = try await cache.translate("one", target: "English", engine: engine()) { "new model" }
        XCTAssertEqual(afterReplacement, "new model")
    }
}
