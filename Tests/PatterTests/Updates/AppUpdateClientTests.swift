import CryptoKit
import Foundation
import XCTest
@testable import Patter

private final class UpdateResponse: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let image = Data("Patter disk image".utf8)
        let name = "Patter-1.0.0-arm64.dmg"
        let base = "https://github.com/backrunner/patter/releases/download/v1.0.0/"
        let manifest = AppUpdateManifest(
            schemaVersion: 1, version: "1.0.0", channel: .stable, buildNumber: "20.1",
            bundleIdentifier: "app.patter.mac", teamIdentifier: "ABCDEFGHIJ", architecture: "arm64",
            minimumSystemVersion: "14.2", fileName: name, size: Int64(image.count),
            sha256: SHA256.hash(data: image).map { String(format: "%02x", $0) }.joined()
        )
        let metadata = try! JSONEncoder().encode(manifest)
        let bytes: Data
        switch url.absoluteString {
        case "https://api.github.com/repos/backrunner/patter/releases?per_page=100&page=1":
            let release: [String: Any] = [
                "tag_name": "v1.0.0", "prerelease": false, "draft": false,
                "assets": [["name": name, "browser_download_url": base + name, "state": "uploaded", "size": image.count],
                           ["name": "Patter-update.json", "browser_download_url": base + "Patter-update.json",
                            "state": "uploaded", "size": metadata.count]]
            ]
            bytes = try! JSONSerialization.data(withJSONObject: [release])
        case base + "Patter-update.json": bytes = metadata
        case base + name: bytes = image
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes.prefix(2))
        client?.urlProtocol(self, didLoad: bytes.dropFirst(2))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class AppUpdateClientTests: XCTestCase {
    func testReleaseDiscoveryThroughStreamedDownload() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UpdateResponse.self]
        let client = AppUpdateClient(configuration: configuration)
        let current = try XCTUnwrap(AppReleaseVersion("0.9.0"))
        let result = try await client.check(current: current, channel: .stable, team: "ABCDEFGHIJ")
        let offer = try XCTUnwrap(result)
        XCTAssertEqual(offer.version.description, "1.0.0")
        let image = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: image) }
        try await client.download(offer, to: image)
        XCTAssertEqual(try Data(contentsOf: image), Data("Patter disk image".utf8))
        do {
            _ = try await client.check(current: current, channel: .stable, team: "WRONGTEAM1")
            XCTFail("Expected a team mismatch")
        } catch AppUpdateError.invalidRelease {}
    }

    func testRedirectsRequireGitHubHTTPSOrigins() {
        XCTAssertTrue(AppUpdateClient.allowedURL(URL(string: "https://release-assets.githubusercontent.com/file")!))
        for url in ["http://github.com/", "https://github.com:444/", "https://github.com.example/",
                    "https://other.example/", "https://user@github.com/"] {
            XCTAssertFalse(AppUpdateClient.allowedURL(URL(string: url)!))
        }
    }

    /// Uses the same unauthenticated catalog, redirects, download and Gatekeeper path as an installed app.
    func testPublicReleaseUpdate() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let tag = env["PATTER_PUBLIC_RELEASE_TAG"] else {
            throw XCTSkip("Runs after a GitHub Release is published.")
        }
        let team = try XCTUnwrap(env["APPLE_TEAM_ID"])
        let client = AppUpdateClient()
        let catalog = try await client.releases()
        let version = try XCTUnwrap(AppReleaseVersion(String(tag.dropFirst())))
        let channel: AppUpdateChannel = version.beta == nil ? .stable : .beta
        let baseline = try XCTUnwrap(AppReleaseVersion("0.0.0-beta.1"))
        let candidates = GitHubAppRelease.candidates(catalog, newerThan: baseline, channel: channel)
        let release = try XCTUnwrap(candidates.first { $0.tagName == tag }, "Release is missing or ineligible for \(channel)")
        let offer = try await client.offer(for: release, team: team)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            if !fm.fileExists(atPath: root.appendingPathComponent("mount").path) {
                try? fm.removeItem(at: root)
            }
        }
        let image = root.appendingPathComponent(offer.manifest.fileName)
        try await client.download(offer, to: image)
        try AppUpdatePackage.run("/usr/bin/xcrun", ["stapler", "validate", image.path])
        let app = try AppUpdatePackage.prepare(image: image, offer: offer, directory: root, team: team)
        try AppUpdatePackage.run("/usr/bin/xcrun", ["stapler", "validate", app.path])

        let checksum = try XCTUnwrap(release.asset(named: offer.manifest.fileName + ".sha256"))
        let data = try await client.fetch(checksum.browserDownloadURL, limit: 1024)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "\(offer.manifest.sha256)  \(offer.manifest.fileName)\n")
        let latestStable = catalog.compactMap(\.releaseVersion).filter { $0.beta == nil }.max()
        let result = "version=\(version)\nsha256=\(offer.manifest.sha256)\nlatest_stable=\(version == latestStable)\n"
        if let path = env["PATTER_VERIFIED_RELEASE"] {
            try result.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}
