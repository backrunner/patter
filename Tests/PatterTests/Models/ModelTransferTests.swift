import CryptoKit
import Foundation
import XCTest
@testable import Patter

private final class RangedModelResponse: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "range.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let full = request.url!.lastPathComponent == "full"
        guard request.value(forHTTPHeaderField: "Range") == "bytes=3-" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let bytes = Data((full ? "abcdef" : "def").utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: full ? 200 : 206, httpVersion: "HTTP/1.1",
                                       headerFields: full ? [:] : ["Content-Range": "bytes 3-5/6"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class ModelTransferTests: XCTestCase {
    @MainActor func testPublicHubDownloadResumesAcrossLibraryRelaunch() async throws {
        guard let worker = ProcessInfo.processInfo.environment["PATTER_TEST_HUB_WORKER"] else {
            throw XCTSkip("Set PATTER_TEST_HUB_WORKER for the 290 MB public Hub transfer")
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let engine = URL(fileURLWithPath: worker)
        let library = ModelLibrary(directory: root, catalog: [], validationWorker: engine)
        let model = try await library.addRepository("mlx-community/Qwen2.5-0.5B-Instruct-4bit@a5339a4131f135d0fdc6a5c8b5bbed2753bbe0f3")
        let transfer = library.download(model)
        var pausedBytes = 0
        let deadline = ContinuousClock.now + .seconds(120)
        while ContinuousClock.now < deadline, !library.downloads.isEmpty, pausedBytes == 0 {
            try await Task.sleep(for: .milliseconds(20))
            let directories = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            for directory in directories where directory.lastPathComponent.hasPrefix(".download-") {
                let partials = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
                for file in partials where file.pathExtension == "partial" {
                    let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    if bytes > 1 << 20 { pausedBytes = bytes; library.pause(model.id); break }
                }
            }
        }
        await transfer.value
        XCTAssertGreaterThan(pausedBytes, 1 << 20, library.error ?? "")
        let reopened = ModelLibrary(directory: root, catalog: [], validationWorker: engine)
        XCTAssertTrue(reopened.paused.contains(model.id))
        await reopened.download(model).value
        XCTAssertNil(reopened.error)
        XCTAssertTrue(reopened.installed.contains(model.id))
        reopened.select(model)
        XCTAssertEqual(ModelLibrary.selectedURL(for: "mt", in: root).lastPathComponent, model.id)
    }

    func testRepositoryLinkAndPinnedBranch() throws {
        let link = try HubModels.reference("https://huggingface.co/owner/model/tree/v2.0")
        XCTAssertEqual(link.0, "owner/model")
        XCTAssertEqual(link.1, "v2.0")
        XCTAssertEqual(try HubModels.reference("owner/model@refs/pr/22").1, "refs/pr/22")
        XCTAssertThrowsError(try HubModels.reference("owner/model@../outside"))
    }
    func testHubAuthorizationIsRestrictedToTheHubOrigin() {
        let access = HubAuthorization("fixture-read-token")
        for (url, allowed) in [("https://huggingface.co/owner/model", true),
                               ("https://cdn.example/model", false), ("https://huggingface.co.example/model", false),
                               ("http://huggingface.co/model", false), ("https://huggingface.co:9443/model", false)] {
            var request = URLRequest(url: URL(string: url)!)
            request.setValue("Bearer fixture-read-token", forHTTPHeaderField: "Authorization")
            let credential = access.authorize(request).value(forHTTPHeaderField: "Authorization")
            XCTAssertEqual(credential, allowed ? "Bearer fixture-read-token" : nil)
        }
    }

    func testResumesPartialFileAndSafelyRestartsWhenServerIgnoresRange() async throws {
        let full = Data("abcdef".utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangedModelResponse.self]
        for path in ["range", "full"] {
            let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            try Data("abc".utf8).write(to: file)
            let url = URL(string: "https://range.invalid/" + path)!
            let asset = ModelPreset.Asset(url: url, path: "weights", size: Int64(full.count), sha256: "")
            try await ModelTransfer.retrieve(asset, at: file, configuration: configuration) { _ in }
            XCTAssertEqual(try Data(contentsOf: file), full)
        }
    }

    @MainActor func testConcurrentModelsShareVerifiedFilesAndDeleteIndependently() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let bytes = Data("shared fixture bytes".utf8)
        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let asset = ModelPreset.Asset(url: URL(string: "https://test.invalid/f")!, path: "shard", size: Int64(bytes.count), sha256: sha)
        let models = ["one", "two"].map { ModelPreset(kind: "mt", name: $0, revision: $0, files: [asset], storage: $0) }
        var count = 0
        let library = ModelLibrary(directory: root, catalog: models) { url in
            count += 1
            try await Task.sleep(for: .milliseconds(100))
            let temp = root.appending(path: UUID().uuidString)
            try bytes.write(to: temp)
            return (temp, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let left = library.download(models[0]), right = library.download(models[1])
        await left.value
        await right.value
        XCTAssertNil(library.error)
        XCTAssertEqual(count, 1)
        let files = ["one/shard", "two/shard"].map { root.appending(path: $0) }
        let inode = try files.map { try XCTUnwrap(fm.attributesOfItem(atPath: $0.path)[.systemFileNumber] as? NSNumber) }
        XCTAssertEqual(inode[0], inode[1])
        let live = open(files[0].deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(live, 0)
        XCTAssertEqual(flock(live, LOCK_SH | LOCK_NB), 0)
        library.remove("one")
        XCTAssertNotNil(library.error)
        XCTAssertTrue(library.installed.contains("one"))
        close(live)
        library.remove("one")
        XCTAssertEqual(try Data(contentsOf: files[1]), bytes)
        library.remove("two")
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
