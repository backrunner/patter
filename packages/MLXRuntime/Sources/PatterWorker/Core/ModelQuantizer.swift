import Foundation
import MLX
import MLXAudioCore
import MLXAudioSTT
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import MLXNN
import Tokenizers

/// On-demand local Apple Silicon MLX quantizer (`--quantize KIND INPUT_DIR OUTPUT_DIR BITS [GROUP_SIZE]`)
/// enabling users to convert any unquantized BF16/FP16 ASR or MT checkpoint (including Hugging Face
/// imports such as `microsoft/VibeVoice-ASR-Streaming-1.5B`) into a compact local 4-bit or 8-bit MLX model.
enum ModelQuantizer {
    enum QuantizerError: LocalizedError {
        case invalidArguments(String)
        case alreadyQuantized
        case unsupportedModel(String)

        var errorDescription: String? {
            switch self {
            case .invalidArguments(let msg): return msg
            case .alreadyQuantized: return "Model weights are already quantized."
            case .unsupportedModel(let msg): return msg
            }
        }
    }

    private static let excludedAssetExtensions: Set<String> = [
        "safetensors", "bin", "pt", "pth", "ckpt", "onnx", "gguf",
    ]

    private static let excludedAssetNames: Set<String> = [
        "config.json",
        "model.safetensors.index.json",
        "pytorch_model.bin.index.json",
    ]

    static func quantize(
        kind: String,
        inputDirectory: URL,
        outputDirectory: URL,
        bits: Int,
        groupSize: Int = 64
    ) async throws {
        guard bits == 4 || bits == 8 else {
            throw QuantizerError.invalidArguments("Supported quantization bit widths are 4 and 8.")
        }
        guard groupSize == 32 || groupSize == 64 || groupSize == 128 else {
            throw QuantizerError.invalidArguments("Supported group sizes are 32, 64, and 128.")
        }

        let configURL = inputDirectory.appending(path: "config.json")
        let configData = try Data(contentsOf: configURL)
        guard var configJSON = try JSONSerialization.jsonObject(with: configData) as? [String: Any] else {
            throw QuantizerError.unsupportedModel("Invalid config.json.")
        }
        if configJSON["quantization"] != nil || configJSON["quantization_config"] != nil {
            throw QuantizerError.alreadyQuantized
        }

        let fm = FileManager.default
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let outWeightsURL = outputDirectory.appending(path: "model.safetensors")
        switch kind {
        case "asr":
            let quantizedWeights: [String: MLXArray]
            let asrKind = ASRModelKind.detect(fromConfigData: configData) ?? .qwen3ASR
            switch asrKind {
            case .cohere2:
                // The CTC and word boundary heads must stay in float32.
                throw QuantizerError.unsupportedModel("Use a pre-quantized Cohere Transcribe 2 MLX checkpoint.")
            case .qwen3ASR:
                let model = try await Qwen3ASRModel.fromModelDirectory(inputDirectory)
                MLXNN.quantize(model: model) { path, mod in
                    guard Self.canQuantizeLayer(mod, groupSize: groupSize),
                          !path.contains("norm"),
                          !path.contains("conv"),
                          !path.contains("audio_tower") else { return nil }
                    return (groupSize, bits, .affine)
                }
                quantizedWeights = Self.flattenParameters(model)
            case .voxtralRealtime:
                let model = try VoxtralRealtimeModel.fromDirectory(inputDirectory)
                MLXNN.quantize(model: model) { path, mod in
                    guard Self.canQuantizeLayer(mod, groupSize: groupSize),
                          !path.contains("norm"),
                          !path.contains("ada_rms_norm"),
                          !path.contains("conv_layers"),
                          !path.contains("audio_language_projection") else { return nil }
                    return (groupSize, bits, .affine)
                }
                quantizedWeights = Self.flattenParameters(model)
            case .vibeVoice:
                let model = try await VibeVoiceASRModel.fromModelDirectory(inputDirectory)
                MLXNN.quantize(model: model) { path, mod in
                    guard path.hasPrefix("language_model."),
                          Self.canQuantizeLayer(mod, groupSize: groupSize) else { return nil }
                    return (groupSize, bits, .affine)
                }
                quantizedWeights = Self.flattenParameters(model)
            }
            eval(Array(quantizedWeights.values))
            try MLX.save(arrays: quantizedWeights, url: outWeightsURL)
        case "mt":
            let container = try await LLMModelFactory.shared.loadContainer(
                from: inputDirectory,
                using: #huggingFaceTokenizerLoader()
            )
            try await container.perform { context in
                MLXNN.quantize(model: context.model) { path, mod in
                    guard Self.canQuantizeLayer(mod, groupSize: groupSize),
                          !path.contains("norm") else { return nil }
                    return (groupSize, bits, .affine)
                }
                let quantizedWeights = Self.flattenParameters(context.model)
                eval(Array(quantizedWeights.values))
                try MLX.save(arrays: quantizedWeights, url: outWeightsURL)
            }
        default:
            throw QuantizerError.unsupportedModel("Quantization is supported for ASR and MT models only.")
        }

        let quantEntry: [String: Any] = [
            "group_size": groupSize,
            "bits": bits,
            "mode": "affine",
        ]
        configJSON["quantization"] = quantEntry
        let updatedConfig = try JSONSerialization.data(withJSONObject: configJSON, options: [.prettyPrinted, .sortedKeys])
        try updatedConfig.write(to: outputDirectory.appending(path: "config.json"), options: .atomic)

        // Copy all auxiliary tokenizer / processor / adapter assets cleanly (skip weights, indices, and hidden files).
        if let entries = try? fm.contentsOfDirectory(
            at: inputDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for src in entries {
                let name = src.lastPathComponent
                let ext = src.pathExtension.lowercased()
                if Self.excludedAssetNames.contains(name)
                    || Self.excludedAssetExtensions.contains(ext)
                    || name.hasSuffix(".safetensors.index.json")
                {
                    continue
                }
                let values = try? src.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values?.isRegularFile == true, (values?.fileSize ?? 0) <= 50_000_000 else { continue }
                let dst = outputDirectory.appending(path: name)
                if fm.fileExists(atPath: dst.path) { try? fm.removeItem(at: dst) }
                try fm.copyItem(at: src, to: dst)
            }
        }
        Memory.clearCache()
    }

    private static func canQuantizeLayer(_ module: Module, groupSize: Int) -> Bool {
        if let linear = module as? Linear, !(linear is QuantizedLinear) {
            return linear.weight.ndim == 2 && linear.weight.dim(-1) % groupSize == 0
        }
        if let emb = module as? Embedding, !(emb is QuantizedEmbedding) {
            return emb.weight.ndim == 2 && emb.weight.dim(-1) % groupSize == 0
        }
        return false
    }

    private static func flattenParameters(_ module: Module) -> [String: MLXArray] {
        Dictionary(uniqueKeysWithValues: module.parameters().flattened())
    }
}
