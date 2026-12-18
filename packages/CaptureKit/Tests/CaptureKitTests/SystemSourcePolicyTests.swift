import CoreAudio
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
            "CFBundleIdentifier": "test.patter.fixture.player", "CFBundlePackageType": "APPL",
            "CFBundleName": "Fixture Player", "LSApplicationCategoryType": "public.app-category.video"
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
        let application = try XCTUnwrap(AudioSourceCatalog.application(of: pid, started: start))
        XCTAssertEqual(application.bundleID, "test.patter.fixture.player")
        XCTAssertEqual(application.name, "Fixture Player")
        XCTAssertEqual(application.category, "public.app-category.video")
        XCTAssertEqual(URL(fileURLWithPath: application.path).lastPathComponent, "Player.app")
        XCTAssertNil(AudioSourceCatalog.application(of: pid, started: start + 1))
    }

    func testOnlyTheSystemCopyOfWebKitIsAttributedToItsHostApp() {
        let service = "Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU"
        for root in ["/System/", "/System/Volumes/Preboot/Cryptexes/OS/System/"] {
            XCTAssertTrue(AudioSourceCatalog.isWebKitService(URL(fileURLWithPath: root + service)))
            XCTAssertNil(AudioSourceCatalog.outerApplication(containing: URL(fileURLWithPath: root + service)))
        }
        for path in ["/tmp/" + service, "/System/Library/CoreServices/com.apple.WebKitLookalike", "/usr/libexec/avconferenced"] {
            XCTAssertFalse(AudioSourceCatalog.isWebKitService(URL(fileURLWithPath: path)))
        }
    }

    func testDisplayClaimsNameTheAppThatAsked() {
        let claims: [Int: [[String: Any]]] = [
            // Safari, Chromium, a released claim, an audio-only claim and a service acting for an app.
            11: [["AssertType": "PreventUserIdleDisplaySleep", "AssertLevel": 255]],
            12: [["AssertType": "PreventUserIdleSystemSleep", "AssertLevel": 255], ["AssertType": "NoDisplaySleepAssertion", "AssertLevel": 255]],
            13: [["AssertType": "PreventUserIdleDisplaySleep", "AssertLevel": 0]],
            14: [["AssertType": "NoIdleSleepAssertion", "AssertLevel": 255]],
            15: [["AssertType": "PreventUserIdleDisplaySleep", "AssertLevel": 255, "AssertionOnBehalfOfPID": 16]]
        ]
        XCTAssertEqual(DisplayWake.processes(in: claims), [11, 12, 16])
        XCTAssertTrue(DisplayWake.processes(in: [:]).isEmpty)
    }

    func testRemovedListenerIsNotCalledAgain() throws {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let removed = expectation(description: "removed"), kept = expectation(description: "kept")
        removed.isInverted = true
        kept.assertForOverFulfill = false
        var listener: PropertyListener? = try PropertyListener(system, address(kAudioHardwarePropertyDevices)) { removed.fulfill() }
        let control = try PropertyListener(system, address(kAudioHardwarePropertyDevices)) { kept.fulfill() }
        XCTAssertNotNil(listener)
        listener = nil
        // A private, empty device changes this process's device list and nobody else's.
        var device = AudioObjectID(0)
        let description = [kAudioAggregateDeviceUIDKey: UUID().uuidString, kAudioAggregateDeviceNameKey: "Patter test",
                           kAudioAggregateDeviceIsPrivateKey: true] as [String: Any]
        guard AudioHardwareCreateAggregateDevice(description as CFDictionary, &device) == noErr else {
            throw XCTSkip("This Mac cannot create a private audio device.")
        }
        defer { AudioHardwareDestroyAggregateDevice(device) }
        wait(for: [kept, removed], timeout: 2)
        withExtendedLifetime(control) {}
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
            case 6: return "com.apple.Safari"
            case 10: return "com.apple.AUHostingService"
            default: return "test.Owner"
            }
        }
        XCTAssertEqual(selected.map(\.id), [1, 6, 9])
    }

    func testExcludingABrowserCoversItsSharedWebKitService() {
        let safari = source(6, bundle: "com.apple.WebKit.GPU")
        func selected(excluding rules: Set<String>, owner: String?) -> [UInt32] {
            AudioSourceCatalog.systemSelection(from: [safari], excluding: rules, claimed: []) { _ in owner }.map(\.id)
        }
        XCTAssertEqual(selected(excluding: [], owner: "com.apple.Safari"), [6])
        XCTAssertEqual(selected(excluding: ["com.apple.Safari"], owner: "com.apple.Safari"), [])
        XCTAssertEqual(selected(excluding: ["com.apple.Safari"], owner: "test.Mail"), [6])
        XCTAssertEqual(selected(excluding: ["com.apple.WebKit.GPU"], owner: "com.apple.Safari"), [])
        XCTAssertEqual(selected(excluding: [], owner: nil), [], "Without a known app there is no rule to honor.")
    }

    func testProcessRuleIsScopedToLifetime() {
        let fixture = source(17)
        XCTAssertTrue(AudioSourceCatalog.isBlocked(fixture, owner: nil, by: ["pid:27@42"]))
        XCTAssertFalse(AudioSourceCatalog.isBlocked(fixture, owner: nil, by: ["pid:27@41"]))
    }

    func testPersistentProcessNameRulesAndNormalization() {
        XCTAssertEqual(AudioSourceCatalog.normalizeRuleInput("  com.netease.163music  "), "com.netease.163music")
        XCTAssertEqual(AudioSourceCatalog.normalizeRuleInput("io.mpv"), "io.mpv")
        XCTAssertEqual(AudioSourceCatalog.normalizeRuleInput("QQMusic"), "process:QQMusic")
        XCTAssertEqual(AudioSourceCatalog.normalizeRuleInput("QQMusic.app"), "process:QQMusic")
        XCTAssertEqual(AudioSourceCatalog.normalizeRuleInput("python3.12"), "process:python3.12")
        XCTAssertEqual(AudioSourceCatalog.normalizeRuleInput("/opt/homebrew/bin/mpv"), "process:mpv")
        XCTAssertEqual(AudioSourceCatalog.normalizeRuleInput("process: mpv "), "process:mpv")
        XCTAssertNil(AudioSourceCatalog.normalizeRuleInput("   "))
        XCTAssertNil(AudioSourceCatalog.normalizeRuleInput("process:"))
        XCTAssertEqual(AudioSourceCatalog.processRuleName(from: "process:QQMusic"), "QQMusic")
        XCTAssertNil(AudioSourceCatalog.processRuleName(from: "com.tencent.QQMusicMac"))

        var player = AudioProcessSource(objectID: 18, pid: 28, processStart: 99,
                                        bundleID: "com.example.player.helper", name: "Example Player",
                                        isRunningOutput: true,
                                        application: AudioApplication(bundleID: "com.example.player", name: "Example Player"),
                                        processName: "mpv")
        XCTAssertTrue(AudioSourceCatalog.isBlocked(player, owner: "com.example.player", by: ["process:MPV"]))
        XCTAssertTrue(AudioSourceCatalog.isBlocked(player, owner: "com.example.player", by: ["process:example player"]))
        XCTAssertFalse(AudioSourceCatalog.isBlocked(player, owner: "com.example.player", by: ["process:vlc"]))
        let selected = AudioSourceCatalog.systemSelection(from: [player], excluding: ["process:mpv"], claimed: []) { _ in "com.example.player" }
        XCTAssertTrue(selected.isEmpty)

        player.processName = ""
        XCTAssertTrue(AudioSourceCatalog.isBlocked(player, owner: nil, by: ["process:Example Player"]))
    }
}
