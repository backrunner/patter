import XCTest
@testable import Patter

final class RegisteredModelTests: XCTestCase {
    @MainActor func testProductImportsArchitectureFromPackagedRegistry() async throws {
        guard let path = ProcessInfo.processInfo.environment["PATTER_TEST_HUB_WORKER"] else {
            throw XCTSkip("Set PATTER_TEST_HUB_WORKER for a pinned public LFM2 import.")
        }
        let worker = URL(fileURLWithPath: path)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = ModelLibrary(directory: root, catalog: [], validationWorker: worker)
        let reference = "mlx-community/LFM2-350M-4bit@18dc72abf3b2337f9123cfd6eeeb58dfa7947066"
        let model = try await library.addRepository(reference)
        XCTAssertEqual(model.kind, "mt")
        await library.download(model).value
        XCTAssertNil(library.error)
        XCTAssertTrue(library.installed.contains(model.id))
        library.select(model)
        XCTAssertEqual(ModelLibrary.selectedURL(for: "mt", in: root).lastPathComponent, model.id)
        XCTAssertFalse(try HubModels.registeredTextModel(Data(#"{"model_type":"unknown_fixture"}"#.utf8), worker: worker))
        print("MLX registry import", model.name, model.revision, model.size)
    }

    func testRankingHeadOnRegisteredLanguageArchitectureIsRejected() throws {
        let config = Data(#"{"model_type":"qwen3","architectures":["JinaForRanking"]}"#.utf8)
        let metadata = HubModels.Metadata(sha: String(repeating: "a", count: 40), siblings: [])
        XCTAssertThrowsError(try HubModels.manifest(repo: "fixture/reranker", metadata: metadata, config: config,
                                                   base: URL(fileURLWithPath: "/")))
        { XCTAssertTrue($0.localizedDescription.contains("文本评分") || $0.localizedDescription.contains("scores text")) }
    }
}

