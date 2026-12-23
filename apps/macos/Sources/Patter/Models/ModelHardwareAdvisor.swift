import Foundation

/// What suits this Mac, judged by its memory.
enum ModelHardwareAdvisor {
    static let machineMemoryGB = max(8, Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)))

    /// The model to suggest first for a task on this Mac.
    static func recommendedFamily(for kind: String, machineMemoryGB: Int = machineMemoryGB) -> String? {
        switch kind {
        case "asr": machineMemoryGB > 16 ? "qwen3-asr-17b" : "qwen3-asr-06b"
        case "mt": "hy-mt3-18b"
        case "voiceprint": "wespeaker-resnet34-lm"
        default: nil
        }
    }

    static func recommendedVariantID(in variants: [ModelPreset], machineMemoryGB: Int) -> String? {
        if machineMemoryGB >= 64,
           let unquantized = variants.first(where: { $0.quantizationBits == 16 }),
           Double(unquantized.estimatedMemoryBytes) / 1_000_000_000.0 <= Double(machineMemoryGB) * 0.35 {
            return unquantized.id
        }
        if machineMemoryGB >= 32,
           let eightBit = variants.first(where: { $0.quantizationBits == 8 }),
           Double(eightBit.estimatedMemoryBytes) / 1_000_000_000.0 <= Double(machineMemoryGB) * 0.32,
           eightBit.familyKey == "vibevoice-asr" {
            return eightBit.id
        }
        if let fourBit = variants.first(where: { $0.quantizationBits == 4 }) {
            return fourBit.id
        }
        return variants.first?.id
    }

    static func guidance(
        for variant: ModelPreset,
        machineMemoryGB: Int,
        isActiveDraftMT: Bool = false,
        hasFourBitAlternative: Bool = true
    ) -> (String, Bool) {
        let memGB = Double(variant.estimatedMemoryBytes) / 1_000_000_000.0
        let memLabel = String(format: "%.1f GB", memGB)
        let ratio = memGB / Double(max(8, machineMemoryGB))
        let isTightOnMemory = ratio > 0.45

        let needs = l("Needs about \(memLabel) of memory.", "约需 \(memLabel) 内存。")
        if isActiveDraftMT {
            return (l("Drafts live captions for your main model, using about \(memLabel) of memory.", "正在为主模型生成实时草稿，约占 \(memLabel) 内存。"), false)
        }
        // The largest versions leave less room for a second model, so they warn a little later.
        guard variant.quantizationBits == 4 || variant.quantizationBits == 16 ? ratio > 0.55 : isTightOnMemory else { return (needs, false) }
        let advice = variant.quantizationBits == 4
            ? l("That is tight on this \(machineMemoryGB) GB Mac; a smaller model will run better.", "本机 \(machineMemoryGB) GB 内存偏紧，建议选择更小的模型。")
            : hasFourBitAlternative
                ? l("That is tight on this \(machineMemoryGB) GB Mac; choose 4-bit.", "本机 \(machineMemoryGB) GB 内存偏紧，建议选择 4-bit。")
                : l("That is tight on this \(machineMemoryGB) GB Mac and may be slow.", "本机 \(machineMemoryGB) GB 内存偏紧，运行可能变慢。")
        return (needs + l(" ", "") + advice, true)
    }
}
