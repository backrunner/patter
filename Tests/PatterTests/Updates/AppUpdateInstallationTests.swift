import AppKit
import Foundation
import XCTest
@testable import Patter

final class AppUpdateInstallationTests: XCTestCase {
    private func createFakeBundle(at url: URL, bundleIdentifier: String, marker: String) throws {
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": bundleIdentifier]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        try Data(marker.utf8).write(to: contents.appendingPathComponent("marker.txt"))
    }

    func testTransactionalInstallReplacesExistingAndRollsBackOnCopyFailure() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("patter-install-unit-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let oldApp = root.appendingPathComponent("Patter.app")
        let newSource = root.appendingPathComponent("Candidate.app")
        try createFakeBundle(at: oldApp, bundleIdentifier: "app.patter.mac", marker: "old")
        try createFakeBundle(at: newSource, bundleIdentifier: "app.patter.mac", marker: "new")

        // A failing copy must leave the previous installation untouched.
        struct CopyBoom: Error {}
        XCTAssertThrowsError(
            try AppBundleInstallation.install(source: newSource, destination: oldApp, bundleIdentifier: "app.patter.mac") { _, _ in
                throw CopyBoom()
            }
        )
        XCTAssertEqual(try String(contentsOf: oldApp.appendingPathComponent("Contents/marker.txt")), "old")

        // A valid copy replaces atomically and leaves no leftover stage/backup directories.
        try AppBundleInstallation.install(source: newSource, destination: oldApp, bundleIdentifier: "app.patter.mac")
        XCTAssertEqual(try String(contentsOf: oldApp.appendingPathComponent("Contents/marker.txt")), "new")
        let leftovers = try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".Patter-") }
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testTransactionalInstallRefusesUnrelatedDestinationAndInvalidSource() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("patter-install-guard-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let destination = root.appendingPathComponent("Patter.app")
        let goodSource = root.appendingPathComponent("Good.app")
        let badSource = root.appendingPathComponent("Bad.app")
        try createFakeBundle(at: destination, bundleIdentifier: "com.unrelated.app", marker: "other")
        try createFakeBundle(at: goodSource, bundleIdentifier: "app.patter.mac", marker: "patter")
        try createFakeBundle(at: badSource, bundleIdentifier: "com.unrelated.app", marker: "bad")

        XCTAssertThrowsError(
            try AppBundleInstallation.install(source: goodSource, destination: destination, bundleIdentifier: "app.patter.mac")
        )
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("Contents/marker.txt")), "other")

        let freshDestination = root.appendingPathComponent("Fresh.app")
        XCTAssertThrowsError(
            try AppBundleInstallation.install(source: badSource, destination: freshDestination, bundleIdentifier: "app.patter.mac")
        )
        XCTAssertFalse(fm.fileExists(atPath: freshDestination.path))
    }

    /// Runs only on the disposable release runner, using two notarized builds of
    /// this source. Never replaces an existing installation on a developer's Mac.
    @MainActor
    func testNotarizedUpdateInstallation() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let fixturePath = env["PATTER_UPDATE_INSTALL_FIXTURE"],
              let dmgPath = env["PATTER_UPDATE_INSTALL_DMG"],
              let manifestPath = env["PATTER_UPDATE_INSTALL_MANIFEST"] else {
            throw XCTSkip("Notarized update installation smoke test only runs on disposable release runners.")
        }
        XCTAssertEqual(env["GITHUB_ACTIONS"], "true")

        let fm = FileManager.default
        let fixture = URL(fileURLWithPath: fixturePath)
        let image = URL(fileURLWithPath: dmgPath)
        let manifest = try JSONDecoder().decode(AppUpdateManifest.self, from: Data(contentsOf: URL(fileURLWithPath: manifestPath)))
        let version = try XCTUnwrap(AppReleaseVersion(manifest.version))
        try manifest.validate(version: version, team: manifest.teamIdentifier, size: manifest.size)

        let destinations = [
            URL(fileURLWithPath: "/Applications/Patter.app"),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Patter.app")
        ]
        for destination in destinations { XCTAssertFalse(fm.fileExists(atPath: destination.path)) }
        XCTAssertTrue(NSRunningApplication.runningApplications(withBundleIdentifier: AppUpdateConstants.bundleIdentifier).isEmpty)

        let work = fm.temporaryDirectory.appendingPathComponent("patter-install-test-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        defer {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: AppUpdateConstants.bundleIdentifier) {
                if let url = app.bundleURL, destinations.contains(where: { $0.path == url.path }) || url.path.hasPrefix(work.path + "/") {
                    app.forceTerminate()
                }
            }
            for destination in destinations { try? fm.removeItem(at: destination) }
            if !fm.fileExists(atPath: work.appendingPathComponent("mount").path) { try? fm.removeItem(at: work) }
        }

        let copiedImage = work.appendingPathComponent("Patter.dmg")
        try fm.copyItem(at: image, to: copiedImage)
        let offer = AppUpdateOffer(
            manifest: manifest,
            downloadURL: URL(string: AppUpdateConstants.assetDownloadURL(tag: "v\(version)", fileName: manifest.fileName))!
        )
        let staged = try await Task.detached {
            try AppUpdatePackage.prepare(image: copiedImage, offer: offer, directory: work, team: manifest.teamIdentifier)
        }.value

        for destination in destinations {
            try await Task.detached {
                try AppUpdatePackage.verifyApp(fixture, version: "0.0.0-beta.1", team: manifest.teamIdentifier)
                try AppBundleInstallation.install(source: fixture, destination: destination, bundleIdentifier: AppUpdateConstants.bundleIdentifier) {
                    try AppUpdatePackage.run("/usr/bin/ditto", [$0.path, $1.path])
                }
            }.value
            let old = try await NSWorkspace.shared.openApplication(at: destination, configuration: NSWorkspace.OpenConfiguration())
            try await waitForCondition { old.isFinishedLaunching && !old.isTerminated }

            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            configuration.arguments = ["--install-update", "--update-destination", destination.path]
            let installer = try await NSWorkspace.shared.openApplication(at: staged, configuration: configuration)
            try await waitForCondition { old.isTerminated && installer.isTerminated }

            let installed = try XCTUnwrap(
                NSRunningApplication.runningApplications(withBundleIdentifier: AppUpdateConstants.bundleIdentifier)
                    .first { $0.bundleURL?.path == destination.path && $0.processIdentifier != old.processIdentifier && !$0.isTerminated }
            )
            try await waitForCondition { installed.isFinishedLaunching && !installed.isTerminated }
            try await Task.detached {
                try AppUpdatePackage.verifyApp(destination, version: manifest.version, build: manifest.buildNumber, team: manifest.teamIdentifier)
            }.value
            try await Task.sleep(for: .seconds(2))
            XCTAssertFalse(installed.isTerminated)
            installed.terminate()
            try await waitForCondition { installed.isTerminated }
            try fm.removeItem(at: destination)
        }
    }

    @MainActor
    private func waitForCondition(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(90)
        while !condition(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertTrue(condition(), "Timed out waiting for the updater installation handoff")
    }
}
