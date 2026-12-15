import Foundation

/// Stages a complete bundle beside its destination before replacing an existing install.
/// A failed copy or commit leaves the previous version available.
enum AppBundleInstallation {
    static func install(source: URL, destination: URL, bundleIdentifier: String,
                        copy: (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }) throws {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        guard identifier(at: source) == bundleIdentifier else { throw InstallationError.invalidSource }
        if fm.fileExists(atPath: destination.path), identifier(at: destination) != bundleIdentifier {
            throw InstallationError.unrelatedDestination
        }
        let stage = parent.appendingPathComponent(".Patter-stage-\(UUID().uuidString).app")
        let backup = parent.appendingPathComponent(".Patter-backup-\(UUID().uuidString).app")
        defer { try? fm.removeItem(at: stage) }
        try copy(source, stage)
        guard identifier(at: stage) == bundleIdentifier else { throw InstallationError.invalidSource }
        let replacing = fm.fileExists(atPath: destination.path)
        if replacing { try fm.moveItem(at: destination, to: backup) }
        do {
            try fm.moveItem(at: stage, to: destination)
        } catch {
            if replacing { try fm.moveItem(at: backup, to: destination) }
            throw error
        }
        if replacing { try? fm.removeItem(at: backup) }
    }

    private static func identifier(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        return plist["CFBundleIdentifier"] as? String
    }

    enum InstallationError: LocalizedError {
        case invalidSource, unrelatedDestination

        var errorDescription: String? {
            switch self {
            case .invalidSource:
                return l("The application bundle is incomplete and cannot be installed. Please download it again.",
                         "应用程序不完整，无法安装。请重新下载。")
            case .unrelatedDestination:
                return l("Another application with the same name already exists at the destination. Patter will not overwrite it. Please check in Finder first.",
                         "目标位置存在另一个同名应用，Patter 不会覆盖它。请先在访达中检查。")
            }
        }
    }
}
