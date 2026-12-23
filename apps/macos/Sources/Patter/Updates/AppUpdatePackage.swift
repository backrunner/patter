import CryptoKit
import Darwin
import Foundation
import Security

enum AppUpdatePackage {
    static func teamIdentifier(at app: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let team = (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              team.count == 10, team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }) else { return nil }
        return team
    }

    private static func detachMount(_ mount: URL) throws {
        for attempt in 0..<3 {
            if (try? run("/usr/bin/hdiutil", ["detach", mount.path], failureError: .unavailable, cancellable: false)) != nil {
                return
            }
            if attempt < 2 {
                Thread.sleep(forTimeInterval: 0.15 * Double(attempt + 1))
            }
        }
        try run("/usr/bin/hdiutil", ["detach", "-force", mount.path], failureError: .unavailable, cancellable: false)
    }

    /// Called off the main actor. Verify the image before mounting, then copy
    /// out and verify the app so installation never depends on a mounted DMG.
    static func prepare(image: URL, offer: AppUpdateOffer, directory: URL, team: String) throws -> URL {
        let file = try FileHandle(forReadingFrom: image)
        defer { try? file.close() }
        guard try file.seekToEnd() == offer.manifest.size else { throw AppUpdateError.checksumMismatch }
        try file.seek(toOffset: 0)
        var hash = SHA256()
        while let bytes = try file.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == offer.manifest.sha256 else {
            throw AppUpdateError.checksumMismatch
        }
        try verifySignature(image, team: team, identifier: nil)
        try verifyNotarization(image, app: false)
        try Task.checkCancellation()

        defer { try? FileManager.default.removeItem(at: image) }
        let staged = directory.appendingPathComponent(AppUpdateConstants.appName)
        try withMountedImage(image, in: directory) { mount in
            let source = mount.appendingPathComponent(AppUpdateConstants.appName)
            try verifyApp(source, manifest: offer.manifest, team: team)
            try Task.checkCancellation()
            try run("/usr/bin/ditto", [source.path, staged.path], failureError: .unavailable)
            try verifyApp(staged, manifest: offer.manifest, team: team)
        }
        return staged
    }

    // Detach must still run if a channel switch cancels a verification in progress.
    static func withMountedImage(_ image: URL, in directory: URL, inspect: (URL) throws -> Void) throws {
        let mount = directory.appendingPathComponent("mount", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
        // Cleanup removes only an empty mountpoint; it never traverses a volume.
        // An attach that reports failure can still have mounted the volume.
        var needsDetach = true
        defer {
            if needsDetach { try? detachMount(mount) }
            _ = mount.path.withCString { Darwin.rmdir($0) }
        }
        try run("/usr/bin/hdiutil", ["attach", image.path, "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path],
                failureError: .unavailable)
        try inspect(mount)
        try detachMount(mount)
        needsDetach = false
    }

    static func verifyApp(_ app: URL, manifest: AppUpdateManifest, team: String) throws {
        try verifyApp(app, version: manifest.version, build: manifest.buildNumber,
                      minimumSystemVersion: manifest.minimumSystemVersion, team: team)
    }

    static func verifyApp(_ app: URL, version: String, build: String? = nil,
                          minimumSystemVersion: String? = nil, team: String) throws {
        try verifySignature(app, team: team, identifier: AppUpdateConstants.bundleIdentifier)
        let helpers = app.appendingPathComponent("Contents/Helpers", isDirectory: true)
        for (name, identifier) in [("patter-host", "\(AppUpdateConstants.bundleIdentifier).host"),
                                   ("patter-mlx-worker", "\(AppUpdateConstants.bundleIdentifier).mlx-worker")] {
            let helper = helpers.appendingPathComponent(name)
            guard FileManager.default.isExecutableFile(atPath: helper.path) else {
                throw AppUpdateError.invalidRelease
            }
            try verifySignature(helper, team: team, identifier: identifier)
        }
        let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == AppUpdateConstants.bundleIdentifier,
              info[AppUpdateConstants.releaseVersionKey] as? String == version,
              build == nil || info["CFBundleVersion"] as? String == build,
              let minimum = info["LSMinimumSystemVersion"] as? String,
              minimumSystemVersion == nil || minimum == minimumSystemVersion,
              let required = AppUpdateManifest.systemVersion(minimum),
              ProcessInfo.processInfo.isOperatingSystemAtLeast(required) else {
            throw AppUpdateError.invalidRelease
        }
        try verifyNotarization(app, app: true)
    }

    private static func verifySignature(_ target: URL, team: String, identifier: String?) throws {
        guard team.count == 10, team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }) else {
            throw AppUpdateError.invalidSignature
        }
        var requirement = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        if let identifier { requirement += " and identifier \"\(identifier)\"" }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "--all-architectures", "-R", "=" + requirement, target.path],
                failureError: .invalidSignature)
    }

    private static func verifyNotarization(_ target: URL, app: Bool) throws {
        var arguments = ["--assess", "--raw", "--type", app ? "execute" : "open"]
        if !app { arguments += ["--context", "context:primary-signature"] }
        arguments.append(target.path)
        let output = try run("/usr/sbin/spctl", arguments, failureError: .invalidSignature)
        guard let assessment = try PropertyListSerialization.propertyList(from: output, format: nil) as? [String: Any],
              assessment["assessment:verdict"] as? Bool == true,
              let authority = assessment["assessment:authority"] as? [String: Any],
              authority["assessment:authority:source"] as? String == "Notarized Developer ID" else {
            throw AppUpdateError.invalidSignature
        }
    }

    /// System tools only: installed apps do not require Xcode or notarytool.
    @discardableResult
    static func run(_ executable: String, _ arguments: [String], failureError: AppUpdateError = .invalidSignature,
                    cancellable: Bool = true) throws -> Data {
        if cancellable { try Task.checkCancellation() }
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("patter-update-command-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw AppUpdateError.unavailable
        }
        let output = try FileHandle(forUpdating: outputURL)
        defer { try? output.close(); try? FileManager.default.removeItem(at: outputURL) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = Date().addingTimeInterval(120)
        while process.isRunning && Date() < deadline && !(cancellable && Task.isCancelled) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.terminate()
            let grace = Date().addingTimeInterval(2)
            while process.isRunning && Date() < grace { Thread.sleep(forTimeInterval: 0.05) }
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            if cancellable { try Task.checkCancellation() }
            throw AppUpdateError.unavailable
        }
        process.waitUntilExit()
        if cancellable { try Task.checkCancellation() }
        guard process.terminationStatus == 0 else { throw failureError }
        try output.seek(toOffset: 0)
        let data = try output.read(upToCount: 1024 * 1024 + 1) ?? Data()
        guard data.count <= 1024 * 1024 else { throw AppUpdateError.unavailable }
        return data
    }
}
