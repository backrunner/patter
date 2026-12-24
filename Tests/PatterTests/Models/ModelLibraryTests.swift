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

    @MainActor func testBuiltInCatalogNewASRAndVoiceprintPresetsAndDeviceMemoryGuidance() throws {
        let catalogURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Models
            .deletingLastPathComponent() // PatterTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
            .appending(path: "packages/MLXRuntime/models.json")
        let presets = try JSONDecoder().decode([ModelPreset].self, from: Data(contentsOf: catalogURL))
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = ModelLibrary(directory: root, catalog: presets)

        // Verify every bundled preset has valid SHA-256 checksums and non-empty files.
        for preset in presets {
            XCTAssertFalse(preset.files.isEmpty, "Preset \(preset.name) has no files")
            for asset in preset.files {
                XCTAssertGreaterThan(asset.size, 0, "Zero-sized file \(asset.path) in \(preset.name)")
                XCTAssertEqual(asset.sha256.count, 64, "Invalid sha256 for \(asset.path) in \(preset.name)")
            }
        }

        // Verify ASR model families and quantization/unquantized variants.
        let asrGroups = Dictionary(uniqueKeysWithValues: library.groups(for: "asr").map { ($0.id, $0) })
        XCTAssertEqual(asrGroups["voxtral-mini-4b-realtime"]?.variants.map(\.quantizationLabel), ["4-bit", "FP16"])
        XCTAssertEqual(asrGroups["vibevoice-asr-streaming-7b"]?.variants.map(\.quantizationLabel), ["4-bit", "BF16"])
        XCTAssertEqual(asrGroups["vibevoice-asr"]?.variants.map(\.quantizationLabel), ["4-bit", "8-bit", "BF16"])

        // Verify VibeVoice-ASR long-form presets bundle offline Qwen2.5 tokenizer files.
        let vibeLong4 = try XCTUnwrap(asrGroups["vibevoice-asr"]?.variants.first(where: { $0.quantizationBits == 4 }))
        XCTAssertTrue(vibeLong4.files.contains(where: { $0.path == "tokenizer.json" }))
        XCTAssertEqual(vibeLong4.hubRepository, "mlx-community/VibeVoice-ASR-4bit")

        // Verify device-RAM-aware quantization vs unquantized recommendations for Microsoft VibeVoice-ASR.
        let vibeVariants = try XCTUnwrap(asrGroups["vibevoice-asr"]?.variants)
        let vibeBF16 = try XCTUnwrap(vibeVariants.first(where: { $0.quantizationBits == 16 }))
        XCTAssertEqual(ModelHardwareAdvisor.recommendedVariantID(in: vibeVariants, machineMemoryGB: 16), "vibevoice-asr-4bit")
        XCTAssertEqual(ModelHardwareAdvisor.recommendedVariantID(in: vibeVariants, machineMemoryGB: 48), "vibevoice-asr-8bit")
        XCTAssertEqual(ModelHardwareAdvisor.recommendedVariantID(in: vibeVariants, machineMemoryGB: 64), "vibevoice-asr-bf16")

        let (_, warns16) = ModelHardwareAdvisor.guidance(for: vibeBF16, machineMemoryGB: 16)
        let (_, warns64) = ModelHardwareAdvisor.guidance(for: vibeBF16, machineMemoryGB: 64)
        XCTAssertTrue(warns16, "BF16 7B VibeVoice must warn on 16 GB Macs")
        XCTAssertFalse(warns64, "BF16 7B VibeVoice should be endorsed on 64 GB Macs")

        // Verify multilingual voiceprint encoder is available alongside CAM++.
        let voiceprintIDs = Set(presets.filter { $0.kind == "voiceprint" }.map(\.id))
        XCTAssertTrue(voiceprintIDs.contains("campplus-zh-en"))
        XCTAssertTrue(voiceprintIDs.contains("wespeaker-resnet34-lm"))

        // The OCR model for image files is optional, pinned, and not suggested for any other task.
        let ocr = presets.filter { $0.kind == "ocr" }
        XCTAssertEqual(ocr.map(\.id), ["paddleocr-vl-18-8bit"])
        XCTAssertEqual(ocr.first?.hubRepository, "mlx-community/PaddleOCR-VL-1.8-8bit")
        XCTAssertTrue(ocr.allSatisfy { model in model.files.allSatisfy { $0.url.absoluteString.contains("/resolve/\(model.revision)/") } })
        XCTAssertTrue(["config.json", "model.safetensors", "tokenizer.json", "tokenizer_config.json"].allSatisfy { path in
            ocr[0].files.contains { $0.path == path }
        })

        // Verify Google TranslateGemma-4B-IT presets (4-bit & 8-bit) and adapter metadata.
        let mtGroups = Dictionary(uniqueKeysWithValues: library.groups(for: "mt").map { ($0.id, $0) })
        let tgGroup = try XCTUnwrap(mtGroups["translategemma-4b-it"])
        XCTAssertEqual(tgGroup.variants.map(\.quantizationLabel), ["4-bit", "8-bit"])
        for variant in tgGroup.variants {
            XCTAssertEqual(variant.adapter, "translategemma")
            XCTAssertEqual(variant.license, "gemma")
            XCTAssertTrue(HubModels.isTranslateGemma(variant))
            XCTAssertTrue(ModelLibrary.preferredMTStorage.contains(variant.id))
            XCTAssertTrue(variant.files.contains(where: { $0.path == "chat_template.jinja" }))
        }

        // Verify dynamic ASR language coverage profiles.
        XCTAssertEqual(PatterLanguages.asrProfile(forSelectedStorage: "voxtral-mini-4b-realtime-4bit").languageCountLabel, "13")
        XCTAssertEqual(PatterLanguages.asrProfile(forSelectedStorage: "vibevoice-asr-streaming-7b-4bit").languageCountLabel, "10")
        let vibeProfile = PatterLanguages.asrProfile(forSelectedStorage: "vibevoice-asr-4bit")
        XCTAssertEqual(vibeProfile.languageCountLabel, "50+")
        XCTAssertTrue(PatterLanguages.isASRSupported("Ukrainian", profile: vibeProfile))
        XCTAssertFalse(PatterLanguages.isASRSupported("Ukrainian", profile: PatterLanguages.asrProfile(forSelectedStorage: "qwen3-asr-17b")))
    }

    /// Two translation models and a library that downloads them from memory.
    @MainActor private func translators(in root: URL, fetch: @escaping () async throws -> Void = {}) -> (ModelLibrary, ModelPreset, ModelPreset) {
        let contents = self.contents
        let digest = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        let models = ["small", "large"].map { id in
            ModelPreset(kind: "mt", name: id, revision: id, files: [.init(url: URL(string: "https://example.com/\(id)")!, path: "model.safetensors",
                size: Int64(contents.count), sha256: digest)], storage: id)
        }
        let library = ModelLibrary(directory: root, catalog: models) { url in
            try await fetch()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let temp = root.appending(path: "temp-" + UUID().uuidString)
            try contents.write(to: temp)
            return (temp, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        return (library, models[0], models[1])
    }
    @MainActor private func finish(_ library: ModelLibrary) async throws {
        for _ in 0..<200 where !library.downloads.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(library.downloads.isEmpty)
    }

    @MainActor func testAModelIsUsedOnceItsDownloadIsReady() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (library, small, large) = translators(in: root)
        library.use(small)
        try await finish(library)
        XCTAssertEqual(library.model(inUseFor: "mt")?.id, "small")
        library.use(large)
        XCTAssertEqual(library.model(inUseFor: "mt")?.id, "small", "the current model stays in use during the download")
        XCTAssertEqual(library.switching, ["mt": "large"])
        try await finish(library)
        XCTAssertEqual(library.model(inUseFor: "mt")?.id, "large")
        XCTAssertTrue(library.switching.isEmpty)
    }

    @MainActor func testChoicesWaitForCaptionsAndTheLatestOneWins() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (library, small, large) = translators(in: root)
        library.use(small)
        try await finish(library)
        library.sessionActive = true
        library.use(large)
        try await finish(library)
        XCTAssertEqual(library.model(inUseFor: "mt")?.id, "small", "captions keep the model they started with")
        library.sessionActive = false
        XCTAssertEqual(library.model(inUseFor: "mt")?.id, "large")

        library.remove("large")
        library.use(large)
        library.select(small)
        try await finish(library)
        XCTAssertEqual(library.model(inUseFor: "mt")?.id, "small", "a later choice isn't replaced by an earlier download")
    }

    /// Picking a model on this Mac is what moves a task back from an online one.
    @MainActor func testUsingALocalModelIsReportedOnlyWhenItTakesOver() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (library, small, large) = translators(in: root)
        var used = [String]()
        library.onUse = { used.append($0) }
        library.use(small)
        XCTAssertEqual(used, [], "not while it downloads")
        try await finish(library)
        XCTAssertEqual(used, ["mt"])
        library.use(small)
        XCTAssertEqual(used, ["mt", "mt"], "the model that was already selected can take the task back")
        library.sessionActive = true
        library.use(small)
        XCTAssertEqual(used.count, 2)
        library.sessionActive = false
        XCTAssertEqual(used.count, 3)

        library.use(large)
        library.keepCurrent("mt")
        try await finish(library)
        XCTAssertEqual(used.count, 3, "an online model chosen during the download stays in use")
        XCTAssertEqual(library.model(inUseFor: "mt")?.id, "small")
    }

    @MainActor func testAFailedDownloadKeepsItsReasonUntilItIsRetriedOrDismissed() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var offline = true
        let (library, small, _) = translators(in: root) { if offline { throw URLError(.notConnectedToInternet) } }
        library.use(small)
        try await finish(library)
        XCTAssertNotNil(library.failures["small"])
        offline = false
        library.use(small)
        XCTAssertNil(library.failures["small"])
        try await finish(library)
        XCTAssertEqual(library.model(inUseFor: "mt")?.id, "small")

        library.remove("small"); offline = true
        library.use(small)
        try await finish(library)
        library.cancel("small")
        XCTAssertTrue(library.failures.isEmpty && library.switching.isEmpty && library.paused.isEmpty)
        XCTAssertNil(library.error)
    }

    func testDownloadProgressCoversTheWholeModel() {
        var download = ModelDownload(phase: .downloading, received: 1_000, total: 4_000)
        XCTAssertEqual(download.fraction, 0.25)
        XCTAssertNil(download.secondsLeft, "no estimate before the speed is known")
        download.measure(500, after: 1)
        XCTAssertEqual(download.secondsLeft, 6)
        download.measure(0, after: 1)
        XCTAssertEqual(download.speed, 350, accuracy: 0.001, "one slow moment doesn't reset the estimate")
        XCTAssertFalse(download.measure(1_000_000, after: 0.01))
        XCTAssertEqual(download.speed, 350, accuracy: 0.001, "a few milliseconds say nothing about the speed")
        download.phase = .verifying
        XCTAssertNil(download.secondsLeft)
    }

    func testTheRecommendedModelFitsTheMac() {
        XCTAssertEqual(ModelHardwareAdvisor.recommendedFamily(for: "asr", machineMemoryGB: 8), "qwen3-asr-06b")
        XCTAssertEqual(ModelHardwareAdvisor.recommendedFamily(for: "asr", machineMemoryGB: 32), "qwen3-asr-17b")
    }
}
