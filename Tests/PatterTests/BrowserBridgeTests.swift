import Darwin
import Foundation
import XCTest
@testable import Patter

final class BrowserBridgeTests: XCTestCase {
    func testFramingReadsWholeMessagesAndCleanEOF() throws {
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading.fileDescriptor
        let writer = pipe.fileHandleForWriting
        try LengthPrefixedJSON.write(["text": "字幕"], to: writer.fileDescriptor)
        try LengthPrefixedJSON.write(["id": "second"], to: writer.fileDescriptor)
        try writer.close()

        func message() throws -> [String: String] {
            let body = try XCTUnwrap(LengthPrefixedJSON.read(from: reader))
            return try JSONDecoder().decode([String: String].self, from: body)
        }
        XCTAssertEqual(try message(), ["text": "字幕"])
        XCTAssertEqual(try message(), ["id": "second"])
        XCTAssertNil(try LengthPrefixedJSON.read(from: reader))
    }

    func testRejectsIncompleteEmptyAndOversizedFrames() throws {
        func header(_ length: UInt32) -> Data {
            withUnsafeBytes(of: length) { Data($0) }
        }
        for frame in [Data([2]), header(3), header(3) + Data([1, 2]), header(0), header(262_145)] {
            let pipe = Pipe()
            try pipe.fileHandleForWriting.write(contentsOf: frame)
            try pipe.fileHandleForWriting.close()
            XCTAssertThrowsError(try LengthPrefixedJSON.read(from: pipe.fileHandleForReading.fileDescriptor))
        }
    }

    func testTabLeasesShareAndProcessLeaseIsExclusive() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try BrowserCaptureLease.acquireTab(in: directory)
        try withExtendedLifetime(first) {
            let second = try BrowserCaptureLease.acquireTab(in: directory)
            try withExtendedLifetime(second) { XCTAssertThrowsError(try BrowserCaptureLease.acquireNative(in: directory)) }
        }
        let other = directory.appending(path: "process")
        let process = try BrowserCaptureLease.acquireNative(in: other)
        try withExtendedLifetime(process) { XCTAssertThrowsError(try BrowserCaptureLease.acquireTab(in: other)) }
    }
}
