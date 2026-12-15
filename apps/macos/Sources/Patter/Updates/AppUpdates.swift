import Foundation

/// Public release ordering is independent of CI run/build numbers.
struct AppReleaseVersion: Equatable, Comparable, Sendable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int
    let beta: Int?

    init?(_ value: String) {
        let parts = value.components(separatedBy: "-beta.")
        guard parts.count <= 2 else { return nil }
        let core = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        func number(_ text: String) -> Int? {
            guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }),
                  text == "0" || !text.hasPrefix("0") else { return nil }
            return Int(text)
        }
        guard core.count == 3, let major = number(String(core[0])),
              let minor = number(String(core[1])), let patch = number(String(core[2])) else { return nil }
        var beta: Int?
        if parts.count == 2 {
            guard let value = number(parts[1]), value > 0 else { return nil }
            beta = value
        }
        self.major = major
        self.minor = minor
        self.patch = patch
        self.beta = beta
    }

    var description: String {
        "\(major).\(minor).\(patch)" + (beta.map { "-beta.\($0)" } ?? "")
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        switch (lhs.beta, rhs.beta) {
        case let (a?, b?): return a < b
        case (_?, nil): return true
        default: return false
        }
    }
}

enum AppUpdateChannel: String, CaseIterable, Codable, Sendable, Identifiable {
    case stable, beta

    var id: Self { self }

    func accepts(_ version: AppReleaseVersion) -> Bool {
        self == .beta || version.beta == nil
    }

    var title: String {
        switch self {
        case .stable: return l("Stable", "正式版")
        case .beta: return l("Beta", "Beta")
        }
    }
}

enum AppUpdateConstants {
    static let bundleIdentifier = "app.patter.mac"
    static let appName = "Patter.app"
    static let releaseVersionKey = "PatterReleaseVersion"
    static let architecture = "arm64"
    static let repository = "backrunner/patter"
    static let manifestAssetName = "Patter-update.json"
    static let maxManifestBytes = 64 * 1024
    static let maxDownloadBytes: Int64 = 512 * 1024 * 1024

    static func dmgFileName(for version: String) -> String {
        "Patter-\(version)-\(architecture).dmg"
    }

    static func assetDownloadURL(tag: String, fileName: String) -> String {
        "https://github.com/\(repository)/releases/download/\(tag)/\(fileName)"
    }
}

struct AppUpdateManifest: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let version: String
    let channel: AppUpdateChannel
    let buildNumber: String
    let bundleIdentifier: String
    let teamIdentifier: String
    let architecture: String
    let minimumSystemVersion: String
    let fileName: String
    let size: Int64
    let sha256: String

    func validate(version expected: AppReleaseVersion, team: String, size expectedSize: Int64) throws {
        guard schemaVersion == 1,
              version == expected.description,
              channel == (expected.beta == nil ? .stable : .beta),
              bundleIdentifier == AppUpdateConstants.bundleIdentifier,
              teamIdentifier == team,
              architecture == AppUpdateConstants.architecture,
              fileName == AppUpdateConstants.dmgFileName(for: version),
              size == expectedSize,
              size > 0, size <= AppUpdateConstants.maxDownloadBytes,
              sha256.count == 64,
              sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              !buildNumber.isEmpty,
              Self.systemVersion(minimumSystemVersion) != nil else {
            throw AppUpdateError.invalidRelease
        }
    }

    static func systemVersion(_ value: String) -> OperatingSystemVersion? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let numbers = parts.compactMap { Int($0) }
        guard numbers.count == parts.count else { return nil }
        return OperatingSystemVersion(
            majorVersion: numbers[0],
            minorVersion: numbers.count > 1 ? numbers[1] : 0,
            patchVersion: numbers.count > 2 ? numbers[2] : 0
        )
    }
}

struct GitHubAppRelease: Decodable, Sendable {
    struct Asset: Decodable, Sendable {
        let name: String
        let size: Int64
        let state: String
        let browserDownloadURL: URL
        enum CodingKeys: String, CodingKey {
            case name, size, state
            case browserDownloadURL = "browser_download_url"
        }
    }

    let tagName: String
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case draft, prerelease, assets
        case tagName = "tag_name"
    }

    var releaseVersion: AppReleaseVersion? {
        guard tagName.hasPrefix("v"),
              let version = AppReleaseVersion(String(tagName.dropFirst())),
              prerelease == (version.beta != nil),
              !draft else { return nil }
        return version
    }

    func asset(named name: String) -> Asset? {
        let matches = assets.filter { $0.name == name && $0.state == "uploaded" }
        guard matches.count == 1, let asset = matches.first,
              asset.browserDownloadURL.absoluteString == AppUpdateConstants.assetDownloadURL(tag: tagName, fileName: name) else {
            return nil
        }
        return asset
    }

    static func candidates(_ releases: [Self], newerThan current: AppReleaseVersion, channel: AppUpdateChannel) -> [Self] {
        releases.filter {
            guard let version = $0.releaseVersion else { return false }
            return version > current && channel.accepts(version)
                && $0.asset(named: AppUpdateConstants.manifestAssetName) != nil
                && $0.asset(named: AppUpdateConstants.dmgFileName(for: version.description)) != nil
        }.sorted { $0.releaseVersion! > $1.releaseVersion! }
    }
}

struct AppUpdateOffer: Sendable {
    let manifest: AppUpdateManifest
    let downloadURL: URL

    var version: AppReleaseVersion { AppReleaseVersion(manifest.version)! }
    var releaseURL: URL { URL(string: "https://github.com/\(AppUpdateConstants.repository)/releases/tag/v\(manifest.version)")! }
}

enum AppUpdateError: LocalizedError {
    case invalidRelease
    case unavailable
    case rateLimited
    case incompatibleSystem
    case invalidSignature
    case checksumMismatch
    case notInstalled
    case installationFailed

    var errorDescription: String? {
        switch self {
        case .invalidRelease:
            return l("Update metadata is incomplete or mismatched. Please try again later.",
                     "更新信息不完整或不匹配，请稍后重试。")
        case .unavailable:
            return l("Could not check for updates right now. Check your network connection and try again.",
                     "暂时无法检查更新，请检查网络连接后重试。")
        case .rateLimited:
            return l("Update checks are temporarily rate-limited by GitHub. Please try again later.",
                     "更新检查暂时受到服务器限制，请稍后重试。")
        case .incompatibleSystem:
            return l("The newest version requires a newer version of macOS.",
                     "新版本需要更新的 macOS。")
        case .invalidSignature:
            return l("Signature or notarization verification failed for the update package. Please download again.",
                     "更新包的签名或公证验证失败，请重新下载。")
        case .checksumMismatch:
            return l("The downloaded update package was incomplete or corrupted. Please try again.",
                     "更新包下载不完整，请重新下载。")
        case .notInstalled:
            return l("Install Patter into Applications before using automatic updates.",
                     "请先将 Patter 安装到应用程序文件夹。")
        case .installationFailed:
            return l("The update could not be completed. Please retry or install manually.",
                     "更新安装未完成，请重试或手动安装。")
        }
    }
}
