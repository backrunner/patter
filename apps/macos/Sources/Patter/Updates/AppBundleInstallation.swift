import Darwin
import Foundation

/// Stages a complete bundle beside its destination before replacing an existing install.
/// A failed copy or commit leaves the previous version available.
enum AppBundleInstallation {
    typealias Copy = (URL, URL) throws -> Void

    struct Backup: Sendable {
        let previous: URL
        let destination: URL

        func discard() { try? FileManager.default.removeItem(at: previous) }

        func restore() throws {
            // If rollback fails, leave the previous app available for recovery.
            try rename(previous, destination, flags: RENAME_SWAP)
            discard()
        }
    }

    static func install(source: URL, destination: URL, bundleIdentifier: String, replaceExisting: Bool = true,
                        copy: Copy = { try FileManager.default.copyItem(at: $0, to: $1) }) throws {
        try commit(source: source, destination: destination, bundleIdentifier: bundleIdentifier,
                   replaceExisting: replaceExisting, copy: copy)?.discard()
    }

    /// Keep the old bundle until Launch Services has accepted the new one.
    static func commit(source: URL, destination: URL, bundleIdentifier: String, replaceExisting: Bool,
                       copy: Copy) throws -> Backup? {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        guard identifier(at: source) == bundleIdentifier else { throw InstallationError.invalidSource }
        let stage = parent.appendingPathComponent(".Patter-stage-\(UUID().uuidString).app")
        do {
            try copy(source, stage)
            guard identifier(at: stage) == bundleIdentifier else { throw InstallationError.invalidSource }
            if fm.fileExists(atPath: destination.path) {
                guard replaceExisting, (try destination.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink == false,
                      identifier(at: destination) == bundleIdentifier else { throw InstallationError.unrelatedDestination }
                try rename(stage, destination, flags: RENAME_SWAP)
                return Backup(previous: stage, destination: destination)
            }
            try rename(stage, destination, flags: RENAME_EXCL)
            return nil
        } catch {
            try? fm.removeItem(at: stage)
            throw error
        }
    }

    private static func rename(_ from: URL, _ to: URL, flags: Int32) throws {
        guard renamex_np(from.path, to.path, UInt32(flags)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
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
