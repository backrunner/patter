import CryptoKit
import Darwin
import Foundation

/// One instance belongs to one explicitly opened Chrome document session.
@MainActor
final class BrowserDocumentTranslationCache {
    struct LocalVersion: Equatable {
        let directory: URL
        let device: Int32
        let inode: UInt64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init?(directory: URL) {
            // Imports have revision-addressed paths. Built-ins install by atomically replacing their directory.
            var info = stat()
            guard stat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            self.directory = directory
            device = info.st_dev
            inode = info.st_ino
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
        }
    }
    enum Engine: Equatable {
        case local(LocalVersion)
        case remote(UUID, URL, String, String?, Data)

        init?(route: TextTranslationRoute) {
            if let endpoint = route.endpoint {
                let p = endpoint.profile
                self = .remote(p.id, p.baseURL, p.mtModel, p.pin, endpoint.credentialFingerprint)
            } else if let directory = route.model.mt, let version = LocalVersion(directory: directory) {
                self = .local(version)
            } else { return nil }
        }
    }
    private struct Scope: Equatable {
        let target: String
        let engine: Engine
    }

    private let maxEntries: Int
    private let maxBytes: Int
    private var usedBytes = 0
    private var order: [Data] = []
    private var entries: [Data: String] = [:]
    private var scope: Scope?
    private var generation: UInt64 = 0

    init(maxEntries: Int = 4_096, maxBytes: Int = 4 * 1024 * 1024) {
        self.maxEntries = maxEntries
        self.maxBytes = maxBytes
    }

    func clear() {
        generation &+= 1
        scope = nil
        order.removeAll()
        entries.removeAll()
        usedBytes = 0
    }

    func translate(_ text: String, target: String, engine: Engine?,
                   perform: () async throws -> String) async throws -> String {
        try await translate([text], target: target, engine: engine) { _ in [try await perform()] }[0]
    }

    /// Translates each distinct passage once and returns results in the caller's order.
    func translate(_ texts: [String], target: String, engine: Engine?,
                   perform: ([String]) async throws -> [String]) async throws -> [String] {
        try Task.checkCancellation()
        if let engine {
            let next = Scope(target: target, engine: engine)
            if next != scope { clear(); scope = next }
        } else { clear() }
        let keys = texts.map { Data(SHA256.hash(data: Data($0.utf8))) }
        var known: [Data: String] = [:]
        var missing: [(key: Data, text: String)] = []
        for (key, text) in zip(keys, texts) where known[key] == nil {
            if let value = entries[key] { known[key] = value } else { known[key] = ""; missing.append((key, text)) }
        }
        if !missing.isEmpty {
            let started = generation
            let results = try await perform(missing.map(\.text))
            try Task.checkCancellation()
            guard results.count == missing.count else { throw PatterError(l("The translation is incomplete.", "译文不完整。")) }
            for (item, result) in zip(missing, results) {
                known[item.key] = result
                if engine != nil, generation == started { store(result, for: item.key) }
            }
        }
        return keys.map { known[$0]! }
    }

    /// FIFO eviction bounds both retained payload and metadata.
    private func store(_ result: String, for key: Data) {
        let cost = key.count + result.utf8.count
        guard !result.isEmpty, cost <= maxBytes, maxEntries > 0, entries[key] == nil else { return }
        while order.count >= maxEntries || usedBytes + cost > maxBytes {
            let oldest = order.removeFirst()
            if let value = entries.removeValue(forKey: oldest) { usedBytes -= oldest.count + value.utf8.count }
        }
        order.append(key)
        entries[key] = result
        usedBytes += cost
    }
}
