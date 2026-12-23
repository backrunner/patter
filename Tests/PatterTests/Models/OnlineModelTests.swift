import XCTest
@testable import Patter

final class OnlineModelTests: XCTestCase {
    private let models = ["gpt-large", "gpt-small", "text-embedding-3", "whisper-1", "gpt-transcribe", "tts-1", "gpt-image"]

    func testAServiceListShowsWhatFitsTheTask() {
        XCTAssertEqual(OnlineModelList.search("", in: models, for: "mt"), ["gpt-large", "gpt-small"])
        XCTAssertEqual(OnlineModelList.search("", in: models, for: "asr"), ["gpt-transcribe", "whisper-1"])
        XCTAssertEqual(OnlineModelList.search("small GPT", in: models, for: "mt"), ["gpt-small"])
        XCTAssertEqual(OnlineModelList.search("tts", in: models, for: "mt"), ["tts-1"], "a search covers the whole list")
        XCTAssertEqual(OnlineModelList.search("", in: ["b", "a"], for: "asr"), ["a", "b"], "unfamiliar names are still offered")
    }

    func testOneDevicePerTaskAndRemovalReturnsEverythingToThisMac() {
        let cloud = RemoteProfile(name: "Cloud", baseURL: URL(string: "https://example.com/v1")!)
        let other = RemoteProfile(name: "Other", baseURL: URL(string: "https://example.org/v1")!)
        var config = RemoteConfiguration(devices: [cloud, other])
        XCTAssertNil(config.device(for: "mt"))
        config.use(cloud.id, for: "mt")
        config.use(other.id, for: "asr")
        config.overrides["app"] = StageLocations(asr: cloud.id, mt: other.id)
        XCTAssertEqual(config.device(for: "mt")?.name, "Cloud")
        XCTAssertEqual(config.device(for: "asr")?.name, "Other")
        config.remove(cloud.id)
        XCTAssertNil(config.device(for: "mt"))
        XCTAssertEqual(config.device(for: "asr")?.name, "Other")
        XCTAssertEqual(config.overrides["app"], StageLocations(asr: nil, mt: other.id))
    }

    func testAModelIsKeptPerTask() {
        var profile = RemoteProfile(name: "Cloud", baseURL: URL(string: "https://example.com/v1")!, asrModel: "", mtModel: "")
        profile.setModel("small", for: "mt")
        XCTAssertEqual(profile.model(for: "mt"), "small")
        XCTAssertEqual(profile.model(for: "asr"), "")
    }
}
