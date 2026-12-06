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

    @MainActor func testQuantizationGroupingShardedWeightsAndUnusedCleanup() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let bytes = Data(repeating: 0xAB, count: 64)
        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let singleAsset = ModelPreset.Asset(url: assetURL, path: "model.safetensors", size: Int64(bytes.count), sha256: sha)
        let shardedAssets = [
            ModelPreset.Asset(url: assetURL, path: "model-00001-of-00002.safetensors", size: Int64(bytes.count), sha256: sha),
            ModelPreset.Asset(url: assetURL, path: "model.safetensors.index.json", size: Int64(bytes.count), sha256: sha),
        ]

        let mt8 = ModelPreset(
            kind: "mt", name: "Hy-MT3-7B-MLX-8bit", revision: "rev8", files: shardedAssets,
            storage: "hy-mt3-7b-8bit", family: "hy-mt3-7b", familyName: "Hy-MT3-7B", quantization: "8-bit"
        )
        let mt4 = ModelPreset(
            kind: "mt", name: "Hy-MT3-7B-MLX-4bit", revision: "rev4", files: [singleAsset],
            storage: "hy-mt3-7b-4bit", family: "hy-mt3-7b", familyName: "Hy-MT3-7B", quantization: "4-bit"
        )
        let qwen4 = ModelPreset(
            kind: "mt", name: "Qwen3-1.7B-4bit", revision: "revq", files: [singleAsset],
            storage: "qwen3-17b-4bit", family: "qwen3-17b", familyName: "Qwen3-1.7B", quantization: "4-bit"
        )

        // Intentionally pass 8-bit before 4-bit to verify quantization sorting puts 4-bit first.
        let library = ModelLibrary(directory: root, catalog: [mt8, mt4, qwen4]) { url in
            let temp = root.appending(path: UUID().uuidString)
            try bytes.write(to: temp)
            return (temp, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        let groups = library.groups(for: "mt")
        XCTAssertEqual(groups.map(\.id), ["hy-mt3-7b", "qwen3-17b"])
        XCTAssertTrue(groups[0].hasMultipleQuantizations)
        XCTAssertEqual(groups[0].variants.map(\.quantizationLabel), ["4-bit", "8-bit"])
        XCTAssertFalse(groups[1].hasMultipleQuantizations)

        for model in [mt4, mt8, qwen4] {
            await library.download(model).value
        }
        XCTAssertNil(library.error)
        XCTAssertTrue(ModelLibrary.hasWeights(in: root.appending(path: mt8.id)))

        // Plant an obsolete removed-model folder (e.g. legacy Qwen 2.5) and a stale partial cache.
        let obsolete = root.appending(path: "qwen25-3b")
        try fm.createDirectory(at: obsolete, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 128).write(to: obsolete.appending(path: "model.safetensors"))

        let stalePartial = root.appending(path: ".download-qwen25-3b-deadbeef")
        try fm.createDirectory(at: stalePartial, withIntermediateDirectories: true)
        try Data(repeating: 2, count: 32).write(to: stalePartial.appending(path: "partial.bin"))

        // Point selection.json at the removed legacy model first: isSelected should still fall back cleanly.
        try JSONEncoder().encode(["mt": "qwen25-3b"]).write(to: root.appending(path: "selection.json"))
        library.refresh()
        XCTAssertTrue(library.isSelected(mt4))

        // Explicitly select the sharded 8-bit variant.
        library.select(mt8)
        XCTAssertTrue(library.isSelected(mt8))
        XCTAssertEqual(ModelLibrary.selectedURL(for: "mt", in: root).lastPathComponent, "hy-mt3-7b-8bit")

        let reclaimIDs = Set(library.reclaimable.map(\.id))
        XCTAssertEqual(reclaimIDs, ["qwen25-3b", ".download-qwen25-3b-deadbeef", "hy-mt3-7b-4bit", "qwen3-17b-4bit"])
        XCTAssertGreaterThan(library.reclaimableBytes, 0)

        // Hold a shared lock on qwen3-17b-4bit to verify cleanup refuses to delete locked models.
        let lockedFD = open(root.appending(path: "qwen3-17b-4bit").path, O_RDONLY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(lockedFD, 0)
        XCTAssertEqual(flock(lockedFD, LOCK_SH | LOCK_NB), 0)

        library.removeUnusedModels()
        XCTAssertNotNil(library.error)
        XCTAssertFalse(fm.fileExists(atPath: obsolete.path))
        XCTAssertFalse(fm.fileExists(atPath: stalePartial.path))
        XCTAssertFalse(fm.fileExists(atPath: root.appending(path: "hy-mt3-7b-4bit").path))
        XCTAssertTrue(fm.fileExists(atPath: root.appending(path: "hy-mt3-7b-8bit").path))
        XCTAssertTrue(fm.fileExists(atPath: root.appending(path: "qwen3-17b-4bit").path))

        close(lockedFD)
        library.removeUnusedModels()
        XCTAssertNil(library.error)
        XCTAssertTrue(library.reclaimable.isEmpty)
        XCTAssertEqual(library.installed, ["hy-mt3-7b-8bit"])
        XCTAssertTrue(library.isSelected(mt8))
    }
}
