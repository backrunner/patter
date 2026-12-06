import CryptoKit
import Foundation
import XCTest
@testable import Patter

final class ModelLibraryTests: XCTestCase {
    private let contents = Data("sample model".utf8)
    private let assetURL = URL(string: "https://example.invalid/weights")!

    private func preset() -> ModelPreset {
        let checksum = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        let file = ModelPreset.Asset(url: assetURL, path: "weights/model.bin",
                                     size: Int64(contents.count), sha256: checksum)
        return ModelPreset(kind: "asr", name: "Test ASR", revision: "fixture", files: [file])
    }

    @MainActor func testVerifiedInstallReplacementIntegrityFailureAndDelete() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = preset()
        var received = contents
        var requests = 0
        let library = ModelLibrary(directory: root, catalog: [model]) { url in
            requests += 1
            let temp = root.appending(path: UUID().uuidString)
            try received.write(to: temp)
            return (temp, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let first = library.download(model)
        let duplicate = library.download(model)
        await first.value
        await duplicate.value
        let installed = root.appending(path: "asr/weights/model.bin")
        XCTAssertEqual(requests, 1)
        XCTAssertNil(library.error)
        XCTAssertEqual(library.ready, ["asr"])
        XCTAssertEqual(try Data(contentsOf: installed), contents)

        received = Data(repeating: 0, count: contents.count)
        await library.download(model).value
        XCTAssertNotNil(library.error)
        XCTAssertEqual(try Data(contentsOf: installed), contents)

        received = contents
        await library.download(model).value
        XCTAssertNil(library.error)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["asr"])
        library.remove("asr")
        XCTAssertTrue(library.ready.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: installed.path))
    }

    @MainActor func testCancelledDownloadLeavesNoModelOrStagingDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = preset()
        let fetching = expectation(description: "first asset started")
        let library = ModelLibrary(directory: root, catalog: [model]) { _ in
            fetching.fulfill()
            try await Task.sleep(nanoseconds: 60_000_000_000)
            throw CancellationError()
        }
        let task = library.download(model)
        await fulfillment(of: [fetching], timeout: 5)
        library.cancel("asr")
        await task.value
        XCTAssertTrue(library.ready.isEmpty)
        XCTAssertTrue(library.downloads.isEmpty)
        XCTAssertNil(library.error)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
