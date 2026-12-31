import Foundation
import MLX

/// Adaptive MLX GPU memory & Metal wired-memory coordinator tailored for Patter's
/// multi-model workload (concurrent ASR + MT + diarization + separation + voiceprint).
///
/// - Uses `WiredMemoryTicket` (`mlx-swift 0.33`) to keep active model weights wired strictly
///   during live inference bursts and automatically release wired memory back to macOS when idle.
/// - Scales `Memory.cacheLimit` between 64–256 MiB while active (stopping Metal allocator thrashing
///   on 4B/7B/BF16 models) and trims back to 32 MiB when idle or under memory pressure.
final class MLXMemoryTuning {
    private var folderSizeCache: [String: Int64] = [:]
    private let policy = WiredSumPolicy()
    private let idleCacheLimit = 32 * 1024 * 1024 // 32 MiB

    /// Returns total bytes of `.safetensors` weights inside `directory` (cached per path).
    func weightsBytes(in directory: URL?) -> Int64 {
        guard let directory else { return 0 }
        let key = directory.standardizedFileURL.path
        if let cached = folderSizeCache[key] { return cached }
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        let total = items.reduce(Int64(0)) { sum, url in
            guard url.pathExtension == "safetensors" else { return sum }
            let sz = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return sum + Int64(sz)
        }
        folderSizeCache[key] = total
        return total
    }

    /// Computes optimal active `Memory.cacheLimit` for the currently resident weight footprint and device RAM.
    static func activeCacheLimit(activeWeightBytes: Int64, physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int {
        let gib: Int64 = 1024 * 1024 * 1024
        let memGB = physicalMemory / UInt64(gib)
        if activeWeightBytes >= 8 * gib && memGB >= 32 {
            return 256 * 1024 * 1024 // 256 MiB: eliminates allocator churn on 7B BF16 / 8-bit
        }
        if activeWeightBytes >= 3 * gib {
            return memGB >= 24 ? 128 * 1024 * 1024 : 96 * 1024 * 1024
        }
        return 64 * 1024 * 1024 // 64 MiB for 0.6B–2B models
    }

    /// Computes safe wired-memory request capped at 60% of physical RAM so macOS stays responsive.
    static func desiredWiredBytes(activeWeightBytes: Int64, physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int {
        let cap = Int(Double(physicalMemory) * 0.60)
        let demand = Int(min(Int64(cap), activeWeightBytes + 512 * 1024 * 1024))
        return max(256 * 1024 * 1024, min(cap, demand))
    }

    func applyIdleLimits() {
        if Memory.cacheLimit != idleCacheLimit {
            Memory.cacheLimit = idleCacheLimit
        }
    }

    /// Runs an active inference operation with a scoped `WiredMemoryTicket` and scaled `Memory.cacheLimit`.
    func withActiveInference<R>(
        activeWeightBytes: Int64,
        _ body: () async throws -> R
    ) async rethrows -> R {
        let targetCache = Self.activeCacheLimit(activeWeightBytes: activeWeightBytes)
        if Memory.cacheLimit != targetCache {
            Memory.cacheLimit = targetCache
        }
        #if os(iOS)
        // iOS controls residency. A desktop wired-memory budget is inappropriate here.
        return try await body()
        #else
        let wiredSize = Self.desiredWiredBytes(activeWeightBytes: activeWeightBytes)
        let ticket = WiredMemoryTicket(size: wiredSize, policy: policy, kind: .active)
        return try await ticket.withWiredLimit {
            try await body()
        }
        #endif
    }
}
