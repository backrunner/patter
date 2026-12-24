import CryptoKit
import Foundation
import XCTest
@testable import Patter

final class HubModelTests: XCTestCase {
    private let repo = "example/translation"
    private let base = URL(string: "https://huggingface.co/example/translation/resolve/fixture/")!

    func testBuiltInCoherePresetsPinAllAssetsAndPreserveDefault() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "packages/MLXRuntime/models.json"))
        let models = try JSONDecoder().decode([ModelPreset].self, from: data)
        XCTAssertEqual(models.first(where: { $0.kind == "asr" })?.id, "asr")
        let cohere = models.filter(\.isCohere)
        XCTAssertEqual(Set(cohere.compactMap(\.quantizationBits)), [6, 8])
        XCTAssertEqual(cohere.count, 2)
        for model in cohere {
            XCTAssertTrue(ModelLibrary.preferredASRStorage.contains(model.id))
            XCTAssertEqual(model.kind, "asr")
            XCTAssertEqual(model.revision.count, 40)
            XCTAssertTrue(Set(model.files.map(\.path)).isSuperset(of: ["processor_config.json", "model.safetensors",
                                                                        "tokenizer.json", "tokenizer_config.json", "config.json"]))
            for file in model.files {
                XCTAssertTrue(file.url.path.contains("/resolve/\(model.revision)/"))
                XCTAssertEqual(file.sha256.count, 64)
                XCTAssertGreaterThan(file.size, 0)
            }
        }
    }

    func testCohereLocalLanguageCoverage() throws {
        for id in ["cohere-transcribe-2-nano-8bit", "cohere-transcribe-2-6bit"] {
            let profile = PatterLanguages.asrProfile(forSelectedStorage: id)
            XCTAssertEqual(profile.supportedLanguages?.count, 14)
            XCTAssertTrue(PatterLanguages.isASRSupported("Chinese", profile: profile))
            XCTAssertTrue(PatterLanguages.isASRSupported("Greek", profile: profile))
            XCTAssertFalse(PatterLanguages.isASRSupported("Cantonese", profile: profile))
            XCTAssertFalse(PatterLanguages.isASRSupported("Hindi", profile: profile))
        }
    }

    func testRepositoryInputAndUnsupportedLayouts() throws {
        XCTAssertEqual(try HubModels.repositoryID("https://huggingface.co/example/translation/"), repo)
        for invalid in ["../weights", "https://elsewhere.test/example/translation", "example/../escape", "user/name?token=secret"] {
            XCTAssertThrowsError(try HubModels.repositoryID(invalid))
        }
        let required = ["model.safetensors", "config.json", "tokenizer.json", "tokenizer_config.json"]
        func inspect(_ architecture: String, _ paths: [String]) throws -> ModelPreset {
            let files = paths.map { HubModels.Metadata.File(rfilename: $0, size: 100, blobId: String(repeating: "f", count: 40), lfs: nil) }
            return try HubModels.manifest(repo: repo, metadata: .init(sha: String(repeating: "a", count: 40), siblings: files),
                                          config: JSONSerialization.data(withJSONObject: ["model_type": architecture]), base: base)
        }
        let model = try inspect("qwen3", required + ["modeling_custom.py", "other/pytorch_model.bin"])
        XCTAssertEqual(model.kind, "mt")
        XCTAssertEqual(model.repository, repo)
        XCTAssertEqual(Set(model.files.map(\.path)), Set(required))
        XCTAssertThrowsError(try inspect("unsupported", required))
        XCTAssertThrowsError(try inspect("qwen3", required.filter { $0 != "tokenizer.json" }))
        XCTAssertThrowsError(try inspect("llama", Array(required.dropFirst()) + ["model-00001-of-00002.safetensors", "model.safetensors.index.json"]))

        let cohere = try inspect("cohere_asr_v2", required + ["processor_config.json", "modeling_custom.py"])
        XCTAssertEqual(cohere.kind, "asr")
        XCTAssertTrue(cohere.isCohere)
        XCTAssertEqual(Set(cohere.files.map(\.path)), Set(required + ["processor_config.json"]))
        XCTAssertThrowsError(try inspect("cohere_asr", required))
        XCTAssertThrowsError(try inspect("cohere_asr_v2", required.filter { $0 != "tokenizer.json" } + ["merges.txt", "vocab.json"]))

        // Voxtral Realtime uses tekken.json without tokenizer_config.json.
        let voxtral = try inspect("voxtral_realtime", ["model.safetensors", "config.json", "tekken.json"])
        XCTAssertEqual(voxtral.kind, "asr")
        XCTAssertEqual(Set(voxtral.files.map(\.path)), ["model.safetensors", "config.json", "tekken.json"])
        XCTAssertThrowsError(try inspect("voxtral_realtime", ["model.safetensors", "config.json"]))

        // Microsoft VibeVoice-ASR (streaming & long-form) maps to kind="asr" and accepts sharded weights.
        let vibeSharded = [
            "config.json", "preprocessor_config.json", "tokenizer.json", "tokenizer_config.json",
            "model.safetensors.index.json", "model-00001-of-00002.safetensors", "model-00002-of-00002.safetensors",
        ]
        XCTAssertEqual(try inspect("vibevoice", vibeSharded).kind, "asr")
        XCTAssertEqual(try inspect("vibevoice_asr", vibeSharded).kind, "asr")

        // Multilingual WeSpeaker voiceprint maps to kind="voiceprint" without requiring tokenizer files.
        let wespeaker = try inspect("wespeaker-resnet34-lm", ["config.json", "model.safetensors"])
        XCTAssertEqual(wespeaker.kind, "voiceprint")
        XCTAssertEqual(Set(wespeaker.files.map(\.path)), ["config.json", "model.safetensors"])

        // Google TranslateGemma ("model_type": "gemma3") maps to kind="mt", tags adapter="translategemma",
        // and retains standalone chat_template.jinja + sharded or single safetensors weights.
        let tgFiles = [
            "config.json", "generation_config.json", "tokenizer.json", "tokenizer_config.json",
            "special_tokens_map.json", "added_tokens.json", "chat_template.jinja",
            "model.safetensors.index.json", "model-00001-of-00002.safetensors", "model-00002-of-00002.safetensors",
        ].map { HubModels.Metadata.File(rfilename: $0, size: 100, blobId: String(repeating: "c", count: 40), lfs: nil) }
        let tgPreset = try HubModels.manifest(
            repo: "mlx-community/translategemma-12b-it-4bit",
            metadata: .init(sha: String(repeating: "b", count: 40), siblings: tgFiles, tags: ["license:gemma"]),
            config: JSONSerialization.data(withJSONObject: [
                "model_type": "gemma3",
                "architectures": ["Gemma3ForConditionalGeneration"],
                "quantization": ["bits": 4, "group_size": 64],
            ]),
            base: base
        )
        XCTAssertEqual(tgPreset.kind, "mt")
        XCTAssertEqual(tgPreset.adapter, "translategemma")
        XCTAssertEqual(tgPreset.license, "gemma")
        XCTAssertTrue(HubModels.isTranslateGemma(tgPreset))
        XCTAssertTrue(tgPreset.files.contains(where: { $0.path == "chat_template.jinja" }))
    }

    func testHYMTProvenanceDoesNotClassifyOtherHunyuanModelsAsSpecialists() throws {
        let files = ["model.safetensors", "tokenizer.json", "tokenizer_config.json", "config.json"].map {
            HubModels.Metadata.File(rfilename: $0, size: 100, blobId: String(repeating: "0", count: 40), lfs: nil)
        }
        let config = try JSONSerialization.data(withJSONObject: ["model_type": "hunyuan_v1_dense"])
        func preset(_ repo: String, _ sha: String) throws -> ModelPreset {
            try HubModels.manifest(repo: repo, metadata: .init(sha: sha, siblings: files), config: config, base: base)
        }
        let tested = try preset(HubModels.hyMTRepository, HubModels.hyMTRevision)
        XCTAssertTrue(HubModels.isHYMT(tested))
        XCTAssertEqual(tested.license, "Tencent HY Community License Agreement")
        for other in [try preset("example/Hunyuan-Dense", HubModels.hyMTRevision),
                      try preset(HubModels.hyMTRepository, String(repeating: "a", count: 40))] {
            XCTAssertEqual(other.kind, "mt")
            XCTAssertFalse(HubModels.isHYMT(other))
        }
    }

    @MainActor func testImportPinnedHYMTWithProductLibraryAndWorker() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let rootPath = env["PATTER_TEST_HYMT_DIRECTORY"], let worker = env["PATTER_TEST_HYMT_WORKER"] else {
            throw XCTSkip("Set PATTER_TEST_HYMT_DIRECTORY and PATTER_TEST_HYMT_WORKER for the optional 1.02 GB download")
        }
        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        let library = ModelLibrary(directory: root, catalog: [], validationWorker: URL(fileURLWithPath: worker))
        let model = try await library.addRepository(HubModels.hyMTRepository + "@" + HubModels.hyMTRevision)
        XCTAssertTrue(HubModels.isHYMT(model))
        await library.download(model).value
        XCTAssertNil(library.error)
        XCTAssertTrue(library.installed.contains(model.id))
        XCTAssertFalse(library.isSelected(model))
        let directory = root.appending(path: model.id)
        let marker = try String(contentsOf: directory.appending(path: "patter-translation-adapter"), encoding: .utf8)
        XCTAssertEqual(marker, "hy-mt1.5-1.8b")
        print("HY-MT verified product import: \(directory.path), \(model.size) bytes, \(model.files.count) assets")
    }

    @MainActor func testSelectionSurvivesReloadAndDeletionPreservesPreviousWeights() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("safe test asset".utf8)
        let digest = Insecure.SHA1.hash(data: Data("blob \(bytes.count)\0".utf8) + bytes).map { String(format: "%02x", $0) }.joined()
        let asset = ModelPreset.Asset(url: base, path: "config.json", size: Int64(bytes.count), sha256: "", gitBlobSHA1: digest)
        let first = ModelPreset(kind: "mt", name: "first", revision: "1", files: [asset])
        let second = ModelPreset(kind: "mt", name: "other", revision: "2", files: [asset], storage: "other")
        let diar = ModelPreset(kind: "diarization", name: "speakers", revision: "3", files: [asset], storage: "speakers")
        let ocr = ModelPreset(kind: "ocr", name: "reader", revision: "4", files: [asset], storage: "reader")
        let library = ModelLibrary(directory: root, catalog: [first, second, diar, ocr]) { url in
            let temp = root.appending(path: UUID().uuidString)
            try bytes.write(to: temp)
            return (temp, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        for model in [first, second, diar, ocr] { await library.download(model).value }
        XCTAssertNil(library.error)
        XCTAssertEqual(library.installed, ["mt", "other", "speakers", "reader"])
        XCTAssertNil(ModelLibrary.selectedDiarizer(in: root))
        XCTAssertNil(ModelLibrary.selectedOCR(in: root))
        library.select(second)
        library.select(diar)
        library.select(ocr)
        let restored = ModelLibrary(directory: root, catalog: [first, second, diar, ocr])
        XCTAssertEqual(ModelLibrary.selectedURL(for: "mt", in: root).lastPathComponent, "other")
        XCTAssertEqual(ModelLibrary.selectedDiarizer(in: root)?.lastPathComponent, "speakers")
        XCTAssertEqual(ModelLibrary.selectedOCR(in: root)?.lastPathComponent, "reader")
        XCTAssertEqual(restored.ready, ["mt", "diarization", "ocr"])
        library.disableOptionalModel("diarization")
        library.disableOptionalModel("ocr")
        XCTAssertNil(ModelLibrary.selectedOCR(in: root))
        library.remove(second.id)
        XCTAssertEqual(library.installed, ["mt", "speakers", "reader"])
        XCTAssertTrue(library.isSelected(first))
        XCTAssertEqual(try Data(contentsOf: ModelLibrary.selectedURL(for: "mt", in: root).appending(path: asset.path)), bytes)
    }
}
