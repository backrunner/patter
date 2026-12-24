import Foundation
import MLX
import MLXFast
import MLXLMCommon
import MLXNN

/// Native Swift MLX implementation of PaddleOCR-VL 1.5 / 1.6 / 1.8 (Apache-2.0, PaddlePaddle), which share one
/// architecture: a SigLIP-style vision tower with 2D rotary positions, a 2x2 patch-merging projector and an
/// 18-layer ERNIE-4.5 decoder with three-axis rotary positions. Module names match the MLX checkpoints.
struct PaddleOCRVLConfig: Decodable {
    struct Vision: Decodable {
        let hiddenSize: Int, intermediateSize: Int, layers: Int, heads: Int
        let imageSize: Int, patchSize: Int, mergeSize: Int, normEps: Float
        enum CodingKeys: String, CodingKey {
            case hiddenSize = "hidden_size", intermediateSize = "intermediate_size", layers = "num_hidden_layers"
            case heads = "num_attention_heads", imageSize = "image_size", patchSize = "patch_size"
            case mergeSize = "spatial_merge_size", normEps = "layer_norm_eps"
        }
    }
    struct Rope: Decodable {
        let sections: [Int]
        enum CodingKeys: String, CodingKey { case sections = "mrope_section" }
    }
    struct Quantization: Decodable {
        let groupSize: Int, bits: Int
        enum CodingKeys: String, CodingKey { case groupSize = "group_size", bits }
    }
    let modelType: String
    let hiddenSize: Int, intermediateSize: Int, layers: Int, heads: Int, keyValueHeads: Int, headDim: Int
    let vocabularySize: Int, normEps: Float, ropeTheta: Float, rope: Rope
    let endToken: Int, imageToken: Int
    let vision: Vision
    let quantization: Quantization?
    enum CodingKeys: String, CodingKey {
        case modelType = "model_type", hiddenSize = "hidden_size", intermediateSize = "intermediate_size"
        case layers = "num_hidden_layers", heads = "num_attention_heads", keyValueHeads = "num_key_value_heads"
        case headDim = "head_dim", vocabularySize = "vocab_size", normEps = "rms_norm_eps", ropeTheta = "rope_theta"
        case rope = "rope_scaling", endToken = "eos_token_id", imageToken = "image_token_id"
        case vision = "vision_config", quantization
    }
}

/// Image size in 14-pixel patches. Both sides are even, because the projector merges 2x2 patches into one token.
struct PatchGrid: Hashable {
    let height: Int, width: Int
    var patches: Int { height * width }
    var tokens: Int { patches / 4 }
}

/// How a layer turns its queries and keys to their positions.
private enum Rotation {
    /// One angle per position and frequency, for image tokens with separate rows and columns.
    case angles(cos: MLXArray, sin: MLXArray)
    /// The next position of each row in the batch. All axes agree after the image, so MLX's own rotary kernel applies.
    case text(offsets: MLXArray, base: Float)

    init(angles: MLXArray) { self = .angles(cos: MLX.cos(angles), sin: MLX.sin(angles)) }

    /// Rotates in float32, which bfloat16 angles are too coarse for, and keeps the input's own type.
    private static let turn: @Sendable ([MLXArray]) -> [MLXArray] = compile(shapeless: true) { inputs in
        let (first, second, cos, sin) = (inputs[0], inputs[1], inputs[2], inputs[3])
        return [(first * cos - second * sin).asType(first.dtype), (second * cos + first * sin).asType(first.dtype)]
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        switch self {
        case .angles(let cos, let sin):
            let halves = x.split(parts: 2, axis: -1)
            return concatenated(Self.turn([halves[0], halves[1], cos, sin]), axis: -1)
        case .text(let offsets, let base):
            return MLXFast.RoPE(x, dimensions: x.dim(-1), traditional: false, base: base, scale: 1, offset: offsets)
        }
    }
}

// MARK: - Vision

private final class VisionAttention: Module {
    let heads: Int
    @ModuleInfo var qkv: Linear
    @ModuleInfo(key: "out_proj") var output: Linear

    init(_ config: PaddleOCRVLConfig.Vision) {
        heads = config.heads
        _qkv.wrappedValue = Linear(config.hiddenSize, config.hiddenSize * 3)
        _output.wrappedValue = Linear(config.hiddenSize, config.hiddenSize)
    }

    func callAsFunction(_ x: MLXArray, rotation: Rotation) -> MLXArray {
        let count = x.dim(0)
        let parts = qkv(x).reshaped(count, 3, heads, -1).transposed(1, 2, 0, 3).split(parts: 3, axis: 0)
        let attended = MLXFast.scaledDotProductAttention(
            queries: rotation(parts[0]), keys: rotation(parts[1]), values: parts[2],
            scale: pow(Float(parts[0].dim(-1)), -0.5), mask: .none)
        return output(attended[0].transposed(1, 0, 2).reshaped(count, -1))
    }
}

private final class VisionMLP: Module, UnaryLayer {
    @ModuleInfo var fc1: Linear
    @ModuleInfo var fc2: Linear

    init(_ config: PaddleOCRVLConfig.Vision) {
        _fc1.wrappedValue = Linear(config.hiddenSize, config.intermediateSize)
        _fc2.wrappedValue = Linear(config.intermediateSize, config.hiddenSize)
    }
    func callAsFunction(_ x: MLXArray) -> MLXArray { fc2(geluApproximate(fc1(x))) }
}

private final class VisionLayer: Module {
    @ModuleInfo(key: "layer_norm1") var attentionNorm: LayerNorm
    @ModuleInfo(key: "layer_norm2") var mlpNorm: LayerNorm
    @ModuleInfo(key: "self_attn") var attention: VisionAttention
    @ModuleInfo var mlp: VisionMLP

    init(_ config: PaddleOCRVLConfig.Vision) {
        _attentionNorm.wrappedValue = LayerNorm(dimensions: config.hiddenSize, eps: config.normEps)
        _mlpNorm.wrappedValue = LayerNorm(dimensions: config.hiddenSize, eps: config.normEps)
        _attention.wrappedValue = VisionAttention(config)
        _mlp.wrappedValue = VisionMLP(config)
    }
    func callAsFunction(_ x: MLXArray, rotation: Rotation) -> MLXArray {
        let h = x + attention(attentionNorm(x), rotation: rotation)
        return h + mlp(mlpNorm(h))
    }
}

private final class VisionEmbeddings: Module {
    @ModuleInfo(key: "patch_embedding") var patches: Conv2d
    @ModuleInfo(key: "position_embedding") var positions: Embedding
    let side: Int

    init(_ config: PaddleOCRVLConfig.Vision) {
        side = config.imageSize / config.patchSize
        _patches.wrappedValue = Conv2d(inputChannels: 3, outputChannels: config.hiddenSize,
                                       kernelSize: .init(config.patchSize), stride: .init(config.patchSize))
        _positions.wrappedValue = Embedding(embeddingCount: side * side, dimensions: config.hiddenSize)
    }

    /// Source rows (or columns) and weights that stretch the learned square of positions over `count` patches.
    private func samples(_ count: Int) -> (low: MLXArray, high: MLXArray, weight: MLXArray) {
        var low = [Int32](), high = [Int32](), weight = [Float]()
        for index in 0..<count {
            let position = (Float(index) + 0.5) * Float(side) / Float(count) - 0.5
            let floor = Int(position.rounded(.down)), base = min(max(floor, 0), side - 1)
            low.append(Int32(base))
            high.append(Int32(min(max(floor + 1, 0), side - 1)))
            weight.append(position - Float(base))
        }
        return (MLXArray(low), MLXArray(high), MLXArray(weight))
    }

    func callAsFunction(_ pixels: MLXArray, grid: PatchGrid) -> MLXArray {
        let embedded = patches(pixels.asType(patches.weight.dtype)).reshaped(grid.patches, -1)
        let table = positions(MLXArray(0..<Int32(side * side))).reshaped(side, side, -1)
        let row = samples(grid.height), column = samples(grid.width)
        let rowWeight = row.weight.reshaped(-1, 1, 1), columnWeight = column.weight.reshaped(1, -1, 1)
        let rows = table[row.low] * (1 - rowWeight) + table[row.high] * rowWeight
        let resized = rows[0..., column.low] * (1 - columnWeight) + rows[0..., column.high] * columnWeight
        return embedded + resized.reshaped(grid.patches, -1).asType(embedded.dtype)
    }
}

private final class Projector: Module {
    @ModuleInfo(key: "pre_norm") var norm: LayerNorm
    @ModuleInfo(key: "linear_1") var expand: Linear
    @ModuleInfo(key: "linear_2") var project: Linear

    init(_ config: PaddleOCRVLConfig) {
        let merged = config.vision.hiddenSize * config.vision.mergeSize * config.vision.mergeSize
        _norm.wrappedValue = LayerNorm(dimensions: config.vision.hiddenSize, eps: 1e-6)
        _expand.wrappedValue = Linear(merged, merged)
        _project.wrappedValue = Linear(merged, config.hiddenSize)
    }
    func callAsFunction(_ x: MLXArray, grid: PatchGrid) -> MLXArray {
        let blocks = norm(x).reshaped(grid.height / 2, 2, grid.width / 2, 2, -1).transposed(0, 2, 1, 3, 4)
        return project(gelu(expand(blocks.reshaped(grid.tokens, -1))))
    }
}

private final class VisionTower: Module {
    @ModuleInfo var embeddings: VisionEmbeddings
    @ModuleInfo var layers: [VisionLayer]
    @ModuleInfo(key: "post_layernorm") var norm: LayerNorm
    @ModuleInfo var projector: Projector
    private let rotaryDimensions: Int

    init(_ config: PaddleOCRVLConfig) {
        rotaryDimensions = config.vision.hiddenSize / config.vision.heads / 2
        _embeddings.wrappedValue = VisionEmbeddings(config.vision)
        _layers.wrappedValue = (0..<config.vision.layers).map { _ in VisionLayer(config.vision) }
        _norm.wrappedValue = LayerNorm(dimensions: config.vision.hiddenSize, eps: config.vision.normEps)
        _projector.wrappedValue = Projector(config)
    }

    /// One row of `hiddenSize` features per 28x28-pixel block, in reading order.
    func callAsFunction(_ pixels: MLXArray, grid: PatchGrid) -> MLXArray {
        let steps = MLXArray(stride(from: 0, to: Int32(rotaryDimensions), by: 2)).asType(.float32) / Float(rotaryDimensions)
        let frequencies = 1 / MLX.pow(MLXArray(Float(10_000)), steps)
        let y = broadcast(MLXArray(0..<Int32(grid.height)).reshaped(-1, 1), to: [grid.height, grid.width]).reshaped(-1, 1)
        let x = broadcast(MLXArray(0..<Int32(grid.width)).reshaped(1, -1), to: [grid.height, grid.width]).reshaped(-1, 1)
        let rotation = Rotation(angles: concatenated([y * frequencies, x * frequencies], axis: -1).reshaped(1, 1, grid.patches, -1))
        var h = embeddings(pixels, grid: grid)
        for layer in layers { h = layer(h, rotation: rotation) }
        return projector(norm(h), grid: grid)
    }
}

// MARK: - Language

private final class TextAttention: Module {
    let heads: Int, keyValueHeads: Int, scale: Float
    @ModuleInfo(key: "q_proj") var queries: Linear
    @ModuleInfo(key: "k_proj") var keys: Linear
    @ModuleInfo(key: "v_proj") var values: Linear
    @ModuleInfo(key: "o_proj") var output: Linear

    init(_ config: PaddleOCRVLConfig) {
        heads = config.heads
        keyValueHeads = config.keyValueHeads
        scale = pow(Float(config.headDim), -0.5)
        _queries.wrappedValue = Linear(config.hiddenSize, heads * config.headDim, bias: false)
        _keys.wrappedValue = Linear(config.hiddenSize, keyValueHeads * config.headDim, bias: false)
        _values.wrappedValue = Linear(config.hiddenSize, keyValueHeads * config.headDim, bias: false)
        _output.wrappedValue = Linear(heads * config.headDim, config.hiddenSize, bias: false)
    }
    func callAsFunction(_ x: MLXArray, rotation: Rotation, mask: MLXArray?, cache: KVCacheSimple) -> MLXArray {
        let (rows, length) = (x.dim(0), x.dim(1))
        let q = queries(x).reshaped(rows, length, heads, -1).transposed(0, 2, 1, 3)
        let k = keys(x).reshaped(rows, length, keyValueHeads, -1).transposed(0, 2, 1, 3)
        let v = values(x).reshaped(rows, length, keyValueHeads, -1).transposed(0, 2, 1, 3)
        let (allKeys, allValues) = cache.update(keys: rotation(k), values: v)
        let attended = MLXFast.scaledDotProductAttention(
            queries: rotation(q), keys: allKeys, values: allValues, scale: scale, mask: mask)
        return output(attended.transposed(0, 2, 1, 3).reshaped(rows, length, -1))
    }
}

private final class TextMLP: Module, UnaryLayer {
    @ModuleInfo(key: "gate_proj") var gate: Linear
    @ModuleInfo(key: "up_proj") var up: Linear
    @ModuleInfo(key: "down_proj") var down: Linear

    init(_ config: PaddleOCRVLConfig) {
        _gate.wrappedValue = Linear(config.hiddenSize, config.intermediateSize, bias: false)
        _up.wrappedValue = Linear(config.hiddenSize, config.intermediateSize, bias: false)
        _down.wrappedValue = Linear(config.intermediateSize, config.hiddenSize, bias: false)
    }
    func callAsFunction(_ x: MLXArray) -> MLXArray { down(FusedOps.swiglu(gate(x), up(x))) }
}

private final class TextLayer: Module {
    @ModuleInfo(key: "self_attn") var attention: TextAttention
    @ModuleInfo var mlp: TextMLP
    @ModuleInfo(key: "input_layernorm") var attentionNorm: RMSNorm
    @ModuleInfo(key: "post_attention_layernorm") var mlpNorm: RMSNorm

    init(_ config: PaddleOCRVLConfig) {
        _attention.wrappedValue = TextAttention(config)
        _mlp.wrappedValue = TextMLP(config)
        _attentionNorm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.normEps)
        _mlpNorm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.normEps)
    }
    func callAsFunction(_ x: MLXArray, rotation: Rotation, mask: MLXArray?, cache: KVCacheSimple) -> MLXArray {
        let h = x + attention(attentionNorm(x), rotation: rotation, mask: mask, cache: cache)
        return h + mlp(mlpNorm(h))
    }
}

private final class TextModel: Module {
    @ModuleInfo(key: "embed_tokens") var embedding: Embedding
    @ModuleInfo var layers: [TextLayer]
    @ModuleInfo var norm: RMSNorm

    init(_ config: PaddleOCRVLConfig) {
        _embedding.wrappedValue = Embedding(embeddingCount: config.vocabularySize, dimensions: config.hiddenSize)
        _layers.wrappedValue = (0..<config.layers).map { _ in TextLayer(config) }
        _norm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.normEps)
    }
}

private final class LanguageModel: Module {
    @ModuleInfo var model: TextModel
    @ModuleInfo(key: "lm_head") var head: Linear

    init(_ config: PaddleOCRVLConfig) {
        _model.wrappedValue = TextModel(config)
        _head.wrappedValue = Linear(config.hiddenSize, config.vocabularySize, bias: false)
    }
}

// MARK: - Model

final class PaddleOCRVLModel: Module {
    enum LoadError: LocalizedError {
        case unsupported(String)
        var errorDescription: String? { switch self { case .unsupported(let name): "Unsupported OCR model: \(name)" } }
    }

    let config: PaddleOCRVLConfig
    @ModuleInfo private var visual: VisionTower
    @ModuleInfo(key: "language_model") private var language: LanguageModel
    /// Which of the three position axes (time, row, column) drives each rotary frequency.
    /// The underscore keeps these constants out of the module's weights.
    private let _axes: MLXArray
    private let _frequencies: MLXArray

    init(_ config: PaddleOCRVLConfig) {
        self.config = config
        _visual.wrappedValue = VisionTower(config)
        _language.wrappedValue = LanguageModel(config)
        _axes = MLXArray(config.rope.sections.enumerated().flatMap { axis, count in Array(repeating: Int32(axis), count: count) })
        let half = config.headDim / 2
        _frequencies = MLXArray((0..<half).map { pow(config.ropeTheta, -Float($0) / Float(half)) })
    }

    static func load(from directory: URL) throws -> PaddleOCRVLModel {
        let config = try JSONDecoder().decode(PaddleOCRVLConfig.self, from: Data(contentsOf: directory.appending(path: "config.json")))
        guard config.modelType == "paddleocr_vl", config.vision.mergeSize == 2,
              config.rope.sections.count == 3, config.rope.sections.reduce(0, +) * 2 == config.headDim else {
            throw LoadError.unsupported(config.modelType)
        }
        let weights = try loadArrays(url: directory.appending(path: "model.safetensors"))
        let model = PaddleOCRVLModel(config)
        if let quantization = config.quantization {
            quantize(model: model) { path, _ in
                weights[path + ".scales"] == nil ? nil : (quantization.groupSize, quantization.bits, .affine)
            }
        }
        try model.update(parameters: ModuleParameters.unflattened(weights), verify: [.all])
        eval(model)
        return model
    }

    func makeCache() -> [KVCacheSimple] { (0..<config.layers).map { _ in KVCacheSimple() } }
    func features(_ pixels: MLXArray, grid: PatchGrid) -> MLXArray { visual(pixels, grid: grid) }
    func embed(_ tokens: MLXArray) -> MLXArray { language.model.embedding(tokens) }

    /// Scores for the token after a whole prompt. `positions` is [3, rows, length]; a true `mask` entry is visible.
    func prefill(_ embeddings: MLXArray, positions: MLXArray, mask: MLXArray, cache: [KVCacheSimple]) -> MLXArray {
        // [frequencies, rows, length] -> [rows, 1, length, frequencies]
        let angles = (positions[_axes].asType(.float32) * _frequencies.reshaped(-1, 1, 1)).transposed(1, 2, 0)
        return scores(embeddings, rotation: Rotation(angles: angles.expandedDimensions(axis: 1)), mask: mask, cache: cache)
    }

    /// Scores for the token after `tokens`, one per row, each at its row's own position.
    func step(_ tokens: MLXArray, positions: MLXArray, mask: MLXArray?, cache: [KVCacheSimple]) -> MLXArray {
        scores(embed(tokens).expandedDimensions(axis: 1), rotation: .text(offsets: positions, base: config.ropeTheta), mask: mask, cache: cache)
    }

    private func scores(_ embeddings: MLXArray, rotation: Rotation, mask: MLXArray?, cache: [KVCacheSimple]) -> MLXArray {
        var h = embeddings
        for (layer, cache) in zip(language.model.layers, cache) { h = layer(h, rotation: rotation, mask: mask, cache: cache) }
        return language.head(language.model.norm(h[0..., (h.dim(1) - 1)...]))[0..., 0]
    }
}
