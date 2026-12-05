import Foundation
import XCTest
import CAudioBuffer
@testable import CaptureKit

final class SystemSourcePolicyTests: XCTestCase {
    private func source(_ id: UInt32, bundle: String = "test.Player", active: Bool = true) -> AudioProcessSource {
        AudioProcessSource(objectID: id, pid: Int32(id) + 10, processStart: 42,
                           bundleID: bundle, name: "Fixture", isRunningOutput: active)
    }

    func testOutermostBundleAndUnattributedExecutables() {
        let helper = URL(fileURLWithPath: "/Applications/Conference.app/Contents/Frameworks/Renderer.app/Contents/MacOS/Renderer")
        XCTAssertEqual(AudioSourceCatalog.outerApplication(containing: helper)?.path, "/Applications/Conference.app")
        for path in ["/usr/bin/afplay", "/tmp/App.app-helper/Contents/tool", "/tmp/Game.app/data/bin"] {
            XCTAssertNil(AudioSourceCatalog.outerApplication(containing: URL(fileURLWithPath: path)))
        }
    }

    func testLiveNestedHelperBelongsToOuterAppAndStaleIdentityIsRejected() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let app = root.appendingPathComponent("Player.app")
        let helper = app.appendingPathComponent("Contents/Helpers/Audio.app/Contents/MacOS/Audio")
        try files.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        let info = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": "test.patter.fixture.player", "CFBundlePackageType": "APPL"
        ], format: .xml, options: 0)
        try info.write(to: app.appendingPathComponent("Contents/Info.plist"))
        try files.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: helper)
        let child = try Process.run(helper, arguments: ["20"])
        defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }
        let pid = child.processIdentifier
        let start = PatterProcessStart(pid)
        XCTAssertNotEqual(start, 0)
        func identity(start: UInt64) -> AudioProcessSource {
            AudioProcessSource(objectID: 77, pid: pid, processStart: start,
                               bundleID: "test.patter.fixture.helper", name: "Fixture", isRunningOutput: true)
        }
        XCTAssertEqual(AudioSourceCatalog.owningBundleIdentifier(of: pid), "test.patter.fixture.player")
        XCTAssertNil(AudioSourceCatalog.owningBundleIdentifier(of: -1))
        XCTAssertEqual(AudioSourceCatalog.policyIdentity(identity(start: start)), "test.patter.fixture.player")
        XCTAssertNil(AudioSourceCatalog.policyIdentity(identity(start: start + 1)))
    }

    func testPositiveSelectionRejectsBlockedClaimedIdleUnknownSharedAndOwnSources() {
        let sources = [
            source(1), source(1), source(2), source(3, active: false), source(4), source(5),
            source(6, bundle: "com.apple.WebKit.GPU"), source(7, bundle: "app.patter.mac.helper"),
            source(8, bundle: "test.Secrets.Helper"), source(9, bundle: "test.SecretsNotebook"), source(10),
            source(11, bundle: "com.apple.notificationcenterui")
        ]
        let selected = AudioSourceCatalog.systemSelection(from: sources, excluding: ["test.Secrets"],
                                                          claimed: [2]) { source in
            switch source.id {
            case 4: return nil
            case 5: return "test.Secrets"
            case 10: return "com.apple.AUHostingService"
            default: return "test.Owner"
            }
        }
        XCTAssertEqual(selected.map(\.id), [1, 9])
    }

    func testProcessRuleIsScopedToLifetime() {
        let fixture = source(17)
        XCTAssertTrue(AudioSourceCatalog.isBlocked(fixture, owner: nil, by: ["pid:27@42"]))
        XCTAssertFalse(AudioSourceCatalog.isBlocked(fixture, owner: nil, by: ["pid:27@41"]))
    }
}
