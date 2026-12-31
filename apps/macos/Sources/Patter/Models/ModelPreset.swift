import Foundation

func l(_ english: String, _ chinese: String) -> String {
    Locale.preferredLanguages.first?.hasPrefix("zh") == true ? chinese : english
}

struct PatterError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ModelPreset: Codable, Identifiable {
    struct Asset: Codable {
        let url: URL
        let path: String
        let size: Int64
        let sha256: String
        var gitBlobSHA1: String? = nil
        var digest: String { gitBlobSHA1 ?? sha256 }
    }
    let kind: String
    let name: String
    let revision: String
    let files: [Asset]
    var storage: String? = nil
    var family: String? = nil
    var familyName: String? = nil
    var quantization: String? = nil
    var repository: String? = nil
    var license: String? = nil
    var adapter: String? = nil
    var architecture: String? = nil
    var isCohere: Bool { architecture == "cohere_asr_v2" || id.hasPrefix("cohere-transcribe-2-") }
    var id: String { storage ?? kind }
    var familyKey: String { family ?? id }
    var displayTitle: String { familyName ?? name }
    var quantizationLabel: String? {
        if let quantization, !quantization.isEmpty { return quantization }
        let lower = name.lowercased()
        if lower.contains("4bit") || lower.contains("4-bit") { return "4-bit" }
        if lower.contains("5bit") || lower.contains("5-bit") { return "5-bit" }
        if lower.contains("6bit") || lower.contains("6-bit") { return "6-bit" }
        if lower.contains("8bit") || lower.contains("8-bit") { return "8-bit" }
        if lower.contains("bf16") { return "BF16" }
        if lower.contains("fp16") { return "FP16" }
        if lower.contains("fp32") { return "FP32" }
        return nil
    }
    var quantizationBits: Int? {
        guard let label = quantizationLabel?.lowercased() else { return nil }
        if label.hasPrefix("4") { return 4 }
        if label.hasPrefix("5") { return 5 }
        if label.hasPrefix("6") { return 6 }
        if label.hasPrefix("8") { return 8 }
        if label.contains("16") { return 16 }
        if label.contains("32") { return 32 }
        return nil
    }
    /// Rough steady-state unified memory footprint (weights + KV cache / runtime overhead).
    var estimatedMemoryBytes: Int64 {
        if size < 100_000_000 {
            return Int64(Double(size) * 1.5) + 16_000_000
        }
        return Int64(Double(size) * 1.25) + 300_000_000
    }
    var size: Int64 { files.reduce(0) { $0 + $1.size } }
    var hubRepository: String? {
        if let repository { return repository }
        guard let url = (files.first(where: { $0.path == "config.json" }) ?? files.first)?.url,
              url.host == "huggingface.co" else { return nil }
        let path = url.pathComponents
        guard path.count >= 5, path[3] == "resolve" else { return nil }
        return path[1] + "/" + path[2]
    }
}
