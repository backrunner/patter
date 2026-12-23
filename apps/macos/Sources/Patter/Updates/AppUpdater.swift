import AppKit
import Foundation

@MainActor
final class AppUpdater: ObservableObject {
    private struct PreparedUpdate: Codable {
        let directory: UUID
        let manifest: AppUpdateManifest
    }

    enum State: Equatable {
        case idle
        case checking
        case current
        case available(String)
        case downloading(String, progress: Double?)
        case ready(String)
        case installing
        case failed(String)

        var busy: Bool {
            switch self {
            case .checking, .downloading, .installing: return true
            default: return false
            }
        }

        var hasPendingUpdate: Bool {
            switch self {
            case .available, .ready: return true
            default: return false
            }
        }
    }

    private let defaults: UserDefaults
    private let client = AppUpdateClient()
    private let team: String?
    private let installed: Bool
    private var operation: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var generation = UUID()
    private var offer: AppUpdateOffer?
    private var stagedApp: URL?
    private var lastAttempt: Date?

    @Published private(set) var state: State = .idle
    @Published private(set) var channel: AppUpdateChannel
    @Published private(set) var automaticallyChecks: Bool
    @Published private(set) var automaticallyDownloads: Bool
    let currentVersion: String
    let currentBuild: String

    init(enabled: Bool = false, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let bundle = Bundle.main
        currentVersion = bundle.object(forInfoDictionaryKey: AppUpdateConstants.releaseVersionKey) as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        currentBuild = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        channel = defaults.string(forKey: "updateChannel").flatMap(AppUpdateChannel.init(rawValue:))
            ?? (AppReleaseVersion(currentVersion)?.beta == nil ? .stable : .beta)
        automaticallyChecks = defaults.object(forKey: "automaticallyCheckUpdates") as? Bool ?? true
        automaticallyDownloads = defaults.object(forKey: "automaticallyDownloadUpdates") as? Bool ?? true
        installed = enabled && bundle.bundleURL.lastPathComponent == AppUpdateConstants.appName
            && AppInstaller.isInstalled(bundle.bundleURL)
        team = enabled ? AppUpdatePackage.teamIdentifier(at: bundle.bundleURL) : nil
        if installed && team != nil {
            // Persist the first install's channel so a beta-to-stable promotion
            // does not silently unsubscribe the user from future betas.
            defaults.set(channel.rawValue, forKey: "updateChannel")
            restorePreparedUpdate()
            let retainedDirectory = stagedApp?.deletingLastPathComponent()
            Task.detached { Self.pruneCache(retaining: retainedDirectory) }
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                while !Task.isCancelled {
                    if self?.automaticallyChecks == true { self?.check(manual: false) }
                    do { try await Task.sleep(for: .seconds(3600)) } catch { return }
                }
            }
        }
    }

    var isSupported: Bool { installed && team != nil }
    var canCheck: Bool { isSupported && !state.busy }
    var releaseURL: URL? { offer?.releaseURL }
    var isInstalledInApplications: Bool { installed }
    var isSignedWithDeveloperID: Bool { team != nil }

    var lastCheckedAt: Date? {
        defaults.object(forKey: "lastUpdateCheck.\(channel.rawValue)") as? Date
    }

    func setChannel(_ value: AppUpdateChannel) {
        guard channel != value, state != .installing else { return }
        generation = UUID()
        operation?.cancel()
        operation = nil
        discardPreparedUpdate()
        offer = nil
        channel = value
        defaults.set(value.rawValue, forKey: "updateChannel")
        state = .idle
        lastAttempt = nil
        if isSupported { check(manual: true) }
    }

    func setAutomaticallyChecks(_ value: Bool) {
        automaticallyChecks = value
        defaults.set(value, forKey: "automaticallyCheckUpdates")
    }

    func setAutomaticallyDownloads(_ value: Bool) {
        automaticallyDownloads = value
        defaults.set(value, forKey: "automaticallyDownloadUpdates")
    }

    func check(manual: Bool = true) {
        guard canCheck, let current = AppReleaseVersion(currentVersion), let team else { return }
        // Keep a prepared update until installation or a channel change.
        if case .ready = state { return }
        if let lastAttempt, Date().timeIntervalSince(lastAttempt) < 60 {
            if manual && !state.hasPendingUpdate {
                state = .failed(l("Updates were checked just now. Please try again in a moment.",
                                  "刚刚检查过更新，请稍后重试。"))
            }
            return
        }
        if !manual, let last = lastCheckedAt, Date().timeIntervalSince(last) < 24 * 3600 { return }
        lastAttempt = .now
        let token = generation
        let selectedChannel = channel
        state = .checking
        operation = Task { [weak self, client] in
            do {
                let result = try await client.check(current: current, channel: selectedChannel, team: team)
                try Task.checkCancellation()
                guard let self, token == self.generation else { return }
                self.defaults.set(Date(), forKey: "lastUpdateCheck.\(selectedChannel.rawValue)")
                self.offer = result
                if let result {
                    self.state = .available(result.manifest.version)
                    if self.automaticallyDownloads { self.download() }
                } else {
                    self.state = .current
                }
            } catch is CancellationError {
            } catch {
                guard let self, token == self.generation else { return }
                self.state = .failed(error.localizedDescription)
            }
        }
    }

    func download() {
        guard !state.busy, let offer, let team else { return }
        let token = generation
        let version = offer.manifest.version
        state = .downloading(version, progress: 0)
        operation = Task { [weak self, client] in
            var directory: URL?
            do {
                let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("\(AppUpdateConstants.bundleIdentifier)/updates", isDirectory: true)
                let work = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                directory = work
                let image = work.appendingPathComponent("Patter.dmg")
                try await client.download(offer, to: image) { [weak self] received, total in
                    let fraction = total > 0 ? min(1, max(0, Double(received) / Double(total))) : nil
                    Task { @MainActor [weak self] in
                        guard let self, token == self.generation, case .downloading = self.state else { return }
                        self.state = .downloading(version, progress: fraction)
                    }
                }
                await MainActor.run { [weak self] in
                    guard let self, token == self.generation else { return }
                    self.state = .downloading(version, progress: nil)
                }
                let task = Task.detached { try AppUpdatePackage.prepare(image: image, offer: offer, directory: work, team: team) }
                let app = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                try Task.checkCancellation()
                guard let self, token == self.generation else { throw CancellationError() }
                self.stagedApp = app
                if let name = UUID(uuidString: work.lastPathComponent),
                   let data = try? JSONEncoder().encode(PreparedUpdate(directory: name, manifest: offer.manifest)) {
                    self.defaults.set(data, forKey: "preparedAppUpdate")
                }
                self.state = .ready(version)
            } catch {
                // A failed detach may leave a volume here. Never recurse through it.
                if let directory, !FileManager.default.fileExists(atPath: directory.appendingPathComponent("mount").path) {
                    try? FileManager.default.removeItem(at: directory)
                }
                guard let self, token == self.generation, !(error is CancellationError) else { return }
                self.state = .failed(error.localizedDescription)
            }
        }
    }

    func install() async {
        guard case .ready = state, let stagedApp, let offer, let team, channel.accepts(offer.version) else { return }
        state = .installing
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = ["--install-update", "--update-destination", Bundle.main.bundleURL.path]
        do {
            // Cached code must be revalidated immediately before it is launched.
            try await Task.detached {
                try AppUpdatePackage.verifyApp(stagedApp, manifest: offer.manifest, team: team)
            }.value
            let installer = try await NSWorkspace.shared.openApplication(at: stagedApp, configuration: configuration)
            while !installer.isTerminated { try await Task.sleep(for: .seconds(1)) }
            // Success terminates this old process. If it is still running, the
            // installer was cancelled or failed and checking can be retried.
            throw AppUpdateError.installationFailed
        } catch {
            discardPreparedUpdate()
            self.offer = nil
            state = .failed(error.localizedDescription)
        }
    }

    func shutdown() {
        timer?.cancel()
        operation?.cancel()
    }

    private func discardPreparedUpdate() {
        defaults.removeObject(forKey: "preparedAppUpdate")
        if let stagedApp { Self.removeCacheDirectory(stagedApp.deletingLastPathComponent()) }
        stagedApp = nil
    }

    nonisolated private static func removeCacheDirectory(_ directory: URL) {
        guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent("mount").path) else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    nonisolated private static func pruneCache(retaining retained: URL?) {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("\(AppUpdateConstants.bundleIdentifier)/updates", isDirectory: true)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys)) else { return }
        for entry in entries {
            guard entry != retained, UUID(uuidString: entry.lastPathComponent) != nil,
                  let values = try? entry.resourceValues(forKeys: keys),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let modified = values.contentModificationDate,
                  Date().timeIntervalSince(modified) > 7 * 24 * 3600 else { continue }
            removeCacheDirectory(entry)
        }
    }

    private func restorePreparedUpdate() {
        guard let data = defaults.data(forKey: "preparedAppUpdate"),
              let cached = try? JSONDecoder().decode(PreparedUpdate.self, from: data),
              let version = AppReleaseVersion(cached.manifest.version),
              let current = AppReleaseVersion(currentVersion),
              version > current, channel.accepts(version), let team,
              (try? cached.manifest.validate(version: version, team: team, size: cached.manifest.size)) != nil else {
            defaults.removeObject(forKey: "preparedAppUpdate")
            return
        }
        let app = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("\(AppUpdateConstants.bundleIdentifier)/updates/\(cached.directory.uuidString)/\(AppUpdateConstants.appName)")
        guard FileManager.default.fileExists(atPath: app.path) else {
            defaults.removeObject(forKey: "preparedAppUpdate")
            return
        }
        let downloadURL = URL(string: AppUpdateConstants.assetDownloadURL(tag: "v\(version)", fileName: cached.manifest.fileName))!
        offer = AppUpdateOffer(manifest: cached.manifest, downloadURL: downloadURL)
        stagedApp = app
        state = .ready(version.description)
    }
}
