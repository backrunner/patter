import CryptoKit
import Foundation
import XCTest
@testable import Patter

final class AppUpdatesTests: XCTestCase {
    func testReleaseOrderingHandlesBetaNumbersPromotionsAndFutureBetas() throws {
        let ordered = [
            "0.1.0-beta.1", "0.1.0-beta.2", "0.1.0-beta.10", "0.1.0",
            "0.1.1-beta.1", "0.2.0", "1.0.0-beta.1", "1.0.0"
        ]
        let versions = try ordered.map { try XCTUnwrap(AppReleaseVersion($0)) }
        XCTAssertEqual(versions.sorted(), versions)
        for (left, right) in zip(versions, versions.dropFirst()) {
            XCTAssertLessThan(left, right)
        }
        XCTAssertEqual(AppReleaseVersion("0.1.0-beta.10")?.description, "0.1.0-beta.10")
    }

    func testMalformedVersionsAreRejected() {
        let invalid = [
            "v0.1.0", "0.1", "0.1.0.4", "01.1.0", "0.01.0",
            "0.1.0-beta.0", "0.1.0-beta.01", "0.1.0-beta.-1",
            "0.1.0-beta.1-extra", "0.1.0-nightly.1", "0.1.0+metadata",
            "0.1.0-rc.1", "0.1.0\n", "0.1.999999999999999999999999999999999999"
        ]
        for value in invalid {
            XCTAssertNil(AppReleaseVersion(value), "Expected \(value) to be rejected")
        }
    }

    private func makeRelease(
        _ version: String,
        draft: Bool = false,
        prerelease: Bool? = nil,
        urlPrefix: String = "https://github.com/backrunner/patter",
        manifest: Bool = true
    ) throws -> GitHubAppRelease {
        let tag = "v\(version)"
        let names = ["Patter-\(version)-arm64.dmg"] + (manifest ? ["Patter-update.json"] : [])
        let data = try JSONSerialization.data(withJSONObject: [
            "tag_name": tag,
            "draft": draft,
            "prerelease": prerelease ?? version.contains("-"),
            "assets": names.map {
                [
                    "name": $0,
                    "size": 100,
                    "state": "uploaded",
                    "browser_download_url": "\(urlPrefix)/releases/download/\(tag)/\($0)"
                ]
            }
        ])
        return try JSONDecoder().decode(GitHubAppRelease.self, from: data)
    }

    func testUpdateChannelsIsolateBetaAndNeverDowngrade() throws {
        let releases = try [
            makeRelease("0.1.0-beta.2"),
            makeRelease("0.0.9"),
            makeRelease("0.1.0-beta.10"),
            makeRelease("0.1.0"),
            makeRelease("0.2.0-beta.1")
        ]
        let current = try XCTUnwrap(AppReleaseVersion("0.1.0-beta.2"))
        XCTAssertEqual(
            GitHubAppRelease.candidates(releases, newerThan: current, channel: .stable).map(\.tagName),
            ["v0.1.0"]
        )
        XCTAssertEqual(
            GitHubAppRelease.candidates(releases, newerThan: current, channel: .beta).map(\.tagName),
            ["v0.2.0-beta.1", "v0.1.0", "v0.1.0-beta.10"]
        )
        let newerBeta = try XCTUnwrap(AppReleaseVersion("0.2.0-beta.1"))
        XCTAssertTrue(GitHubAppRelease.candidates(releases, newerThan: newerBeta, channel: .stable).isEmpty)
    }

    func testDraftsMismatchedChannelsMissingManifestsAndForeignAssetsAreIgnored() throws {
        let releases = try [
            makeRelease("1.0.0", draft: true),
            makeRelease("1.1.0-beta.1", prerelease: false),
            makeRelease("1.2.0", prerelease: true),
            makeRelease("1.3.0", manifest: false),
            makeRelease("1.4.0", urlPrefix: "https://github.com/another/project")
        ]
        let current = try XCTUnwrap(AppReleaseVersion("0.1.0"))
        XCTAssertTrue(GitHubAppRelease.candidates(releases, newerThan: current, channel: .beta).isEmpty)
    }

    private func makeManifest(_ changes: [String: Any] = [:]) throws -> AppUpdateManifest {
        var fields: [String: Any] = [
            "schemaVersion": 1,
            "version": "0.1.0-beta.2",
            "channel": "beta",
            "buildNumber": "2.1",
            "bundleIdentifier": "app.patter.mac",
            "teamIdentifier": "ABCDEFGHIJ",
            "architecture": "arm64",
            "minimumSystemVersion": "14.2",
            "fileName": "Patter-0.1.0-beta.2-arm64.dmg",
            "size": 100,
            "sha256": String(repeating: "a", count: 64)
        ]
        fields.merge(changes) { _, value in value }
        return try JSONDecoder().decode(AppUpdateManifest.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    func testManifestValidationEnforcesIdentitySizeAndChannel() throws {
        let version = try XCTUnwrap(AppReleaseVersion("0.1.0-beta.2"))
        try makeManifest().validate(version: version, team: "ABCDEFGHIJ", size: 100)

        let badMutations: [[String: Any]] = [
            ["schemaVersion": 2],
            ["version": "0.1.0"],
            ["channel": "stable"],
            ["teamIdentifier": "WRONGTEAM1"],
            ["bundleIdentifier": "com.other.app"],
            ["architecture": "x86_64"],
            ["fileName": "../other.dmg"],
            ["size": 101],
            ["size": 0],
            ["sha256": "bad"],
            ["minimumSystemVersion": "14.2.0.1"],
            ["buildNumber": ""]
        ]
        for mutation in badMutations {
            let candidate = try makeManifest(mutation)
            XCTAssertThrowsError(try candidate.validate(version: version, team: "ABCDEFGHIJ", size: 100),
                                 "Expected mutation \(mutation) to throw")
        }
    }

    func testChecksumMismatchIsRejectedBeforeMounting() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let image = directory.appendingPathComponent("Patter.dmg")
        try Data(repeating: 0, count: 100).write(to: image)
        let offer = AppUpdateOffer(
            manifest: try makeManifest(),
            downloadURL: URL(string: "https://github.com/backrunner/patter")!
        )
        XCTAssertThrowsError(try AppUpdatePackage.prepare(image: image, offer: offer, directory: directory, team: "ABCDEFGHIJ"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("mount").path))
    }

    func testUnsignedAppIsRejected() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: app) }
        XCTAssertThrowsError(try AppUpdatePackage.verifyApp(app, version: "0.1.0-beta.2", team: "ABCDEFGHIJ"))
    }

    func testPackagedImageMountAndCancellationCleanup() async throws {
        guard let path = ProcessInfo.processInfo.environment["PATTER_TEST_PACKAGED_DMG"] else {
            throw XCTSkip("Requires the locally built CI disk image.")
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            if !fm.fileExists(atPath: root.appendingPathComponent("mount").path) {
                try? fm.removeItem(at: root)
            }
        }
        let task = Task.detached {
            try AppUpdatePackage.withMountedImage(URL(fileURLWithPath: path), in: root) { mount in
                let app = mount.appendingPathComponent(AppUpdateConstants.appName)
                XCTAssertTrue(fm.isExecutableFile(atPath: app.appendingPathComponent("Contents/MacOS/Patter").path))
                try AppUpdatePackage.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
            }
        }
        do {
            try await task.value
            XCTFail("Expected cancellation during inspection")
        } catch is CancellationError {}
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("mount").path))
    }

    func testPublishedDMGStaging() throws {
        guard let dmgPath = ProcessInfo.processInfo.environment["PATTER_UPDATER_TEST_DMG"],
              let manifestPath = ProcessInfo.processInfo.environment["PATTER_UPDATER_TEST_MANIFEST"] else {
            throw XCTSkip("Set PATTER_UPDATER_TEST_DMG and PATTER_UPDATER_TEST_MANIFEST to run real DMG staging.")
        }
        let source = URL(fileURLWithPath: dmgPath)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("patter-update-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            if !FileManager.default.fileExists(atPath: directory.appendingPathComponent("mount").path) {
                try? FileManager.default.removeItem(at: directory)
            }
        }
        let image = directory.appendingPathComponent("Patter.dmg")
        try FileManager.default.copyItem(at: source, to: image)
        let contents = try Data(contentsOf: image)
        let descriptor = try JSONDecoder().decode(AppUpdateManifest.self, from: Data(contentsOf: URL(fileURLWithPath: manifestPath)))
        let version = try XCTUnwrap(AppReleaseVersion(descriptor.version))
        try descriptor.validate(version: version, team: descriptor.teamIdentifier, size: Int64(contents.count))
        let offer = AppUpdateOffer(
            manifest: descriptor,
            downloadURL: URL(string: AppUpdateConstants.assetDownloadURL(tag: "v\(version)", fileName: descriptor.fileName))!
        )
        let app = try AppUpdatePackage.prepare(image: image, offer: offer, directory: directory, team: descriptor.teamIdentifier)
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/MacOS/Patter").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/Helpers/patter-mlx-worker").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("mount").path))
    }
}
