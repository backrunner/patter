import Foundation
import MLX
import MLXAudioCore
import MLXAudioSTT
import MLXFast
import MLXNN
import Tokenizers

/// Quantized projection fusion changes N. In the pinned MLX backend that can change
/// both the matrix/vector crossover and the split-K reduction order. Keep the original
/// views for those shapes. Recheck this policy when upgrading MLX (quantized.cpp).
struct CohereProjection {
    let packed: Linear
    let original: [Linear]
    let widths: [Int]
    let group: Int

    static func canFuse(rows: Int, input: Int, widths: [Int], group: Int) -> Bool {
        // All supported GPUs use vector kernels below six rows. Between 6 and 32
        // the crossover depends on the GPU generation and matrix dimensions.
        if rows < 6 { return true }
        if rows < 33 { return false }
        func partitions(_ width: Int) -> Int {
            let groups = ((rows + 31) / 32) * ((width + 31) / 32)
            let alignment = max(group, 32)
            var count = min(512 / groups, input / alignment)
            while count > 1 && input % (count * alignment) != 0 { count -= 1 }
            return max(1, count)
        }
        let merged = partitions(widths.reduce(0, +))
        return widths.allSatisfy { partitions($0) == merged }
    }

    func packedIfFusable(_ x: MLXArray) -> MLXArray? {
        guard Self.canFuse(rows: x.dim(1), input: x.dim(-1), widths: widths, group: group) else {
            return nil
        }
        return packed(x)
    }

    func callAsFunction(_ x: MLXArray) -> [MLXArray] {
        guard let y = packedIfFusable(x) else {
            return original.map { $0(x) }
        }
        if widths.count == 2 { return split(y, parts: 2, axis: -1) }
        return split(y, indices: [widths[0], widths[0] + widths[1]], axis: -1)
    }
}

/// Single-utterance inference for the MLX Conformer + GQA decoder. The loader,
/// prompt format, alignment and multi-chunk decoding stay with mlx-audio-swift.
final class FastCohereRunner {
    private let tokenizer: Tokenizers.Tokenizer
    private let config: CohereTranscribe2Config
    private let dither: Float
    private let filters: MLXArray
    private let window: MLXArray
    private let dtype: DType
    private let subsampler: [UnaryLayer]
    private let input: Linear
    private let encoder: [EncoderBlock]
    private let outNorm: RMSNorm
    private let bridge: Linear
    private let embedding: Embedding
    private let decoder: [DecoderBlock]
    private let norm: RMSNorm
    private let decoderAddRMSNorm: (@Sendable (MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray))?
    private let output: Linear?

    private enum Unsupported: Error { case layout, missing(String) }

    private struct Modules {
        let layers: [String: Module]

        func get<T>(_ path: String) throws -> T {
            guard let layer = layers[path] as? T else { throw Unsupported.missing(path) }
            return layer
        }

        /// Keep the original model usable for CTC alignment. All weight rows, including
        /// quantization scales, become views into the packed projection's storage.
        func pack(_ root: String, _ names: [String]) throws -> CohereProjection {
            let parts: [Linear] = try names.map { try get(root + "." + $0) }
            guard let packed = FusedOps.fuse(parts) as? QuantizedLinear, packed.mode == .affine else {
                throw Unsupported.layout
            }
            let parameters = Dictionary(uniqueKeysWithValues: packed.parameters().flattened())
            var start = 0
            for part in parts {
                let end = start + part.weight.dim(0)
                let views = parameters.mapValues { $0[start..<end] }
                eval(Array(views.values))
                _ = part.update(parameters: ModuleParameters.unflattened(views))
                start = end
            }
            return CohereProjection(packed: packed, original: parts, widths: parts.map { $0.weight.dim(0) },
                                    group: packed.groupSize)
        }
    }

    init(_ model: CohereTranscribe2Model) throws {
        let fields = Mirror(reflecting: model).children
        let c = model.config
        let e = c.encoder
        let d = c.decoder
        guard let tokenizer = fields.first(where: { $0.label == "tokenizer" })?.value as? Tokenizers.Tokenizer,
              let dither = fields.first(where: { $0.label == "dither" })?.value as? Float,
              e.subsamplingFactor == 8, e.subsamplingConvStride == 2, e.subsamplingConvKernelSize == 3
        else { throw Unsupported.layout }
        self.tokenizer = tokenizer
        self.dither = dither
        config = c
        filters = CohereFrontend.melFilterbank(numMels: e.numMelBins)
        window = CohereFrontend.window()
        let m = Modules(layers: Dictionary(uniqueKeysWithValues: model.namedModules()))
        let sub = "model.encoder.subsampler"
        let first: Conv2d = try m.get(sub + ".layers.0")
        dtype = first.weight.dtype
        subsampler = try (0..<8).map { try m.get(sub + ".layers.\($0)") }
        input = try m.get(sub + ".linear")
        encoder = try (0..<e.numHiddenLayers).map { try EncoderBlock(m, "model.encoder.layers.\($0)", e) }
        outNorm = try m.get("model.encoder.out_norm")
        bridge = try m.get("model.decoder.proj")
        embedding = try m.get("model.decoder.embed_tokens")
        decoder = try (0..<d.numHiddenLayers).map { try DecoderBlock(m, "model.decoder.layers.\($0)", d) }
        norm = try m.get("model.decoder.norm")
        let decEps = norm.eps
        let uniformDecoderEps = decoder.allSatisfy {
            abs($0.beforeSelf.eps - decEps) < 1e-12
                && abs($0.beforeCross.eps - decEps) < 1e-12
                && abs($0.beforeMLP.eps - decEps) < 1e-12
        }
        decoderAddRMSNorm = uniformDecoderEps ? FusedOps.makeAddRMSNorm(eps: decEps) : nil
        output = c.tieWordEmbeddings ? nil : try m.get("proj_out")
        eval(filters, window)
    }

    private struct FeedForward {
        let gateUp: CohereProjection
        let down: Linear
        init(_ m: Modules, _ path: String) throws {
            gateUp = try m.pack(path, ["gate_proj", "up_proj"])
            down = try m.get(path + ".down_proj")
        }

        func callAsFunction(_ x: MLXArray) -> MLXArray {
            if let merged = gateUp.packedIfFusable(x) {
                return down(FusedOps.gateUpSwiglu(merged))
            }
            let parts = gateUp(x)
            return down(FusedOps.swiglu(parts[0], parts[1]))
        }
    }

    private struct Attention {
        let projection: CohereProjection
        let query: Linear?
        let qNorm: RMSNorm
        let kNorm: RMSNorm
        let out: Linear
        let heads: Int
        let kvHeads: Int
        let dim: Int
        let scale: Float
        let rope: RoPE
        let invFreq: MLXArray?

        init(_ m: Modules, _ path: String, heads: Int, kv: Int, dim: Int, theta: Float, cross: Bool = false) throws {
            self.heads = heads
            kvHeads = kv
            self.dim = dim
            scale = pow(Float(dim), -0.5)
            rope = RoPE(dimensions: dim, traditional: false, base: theta)
            query = cross ? try m.get(path + ".q_proj") : nil
            projection = try m.pack(path, cross ? ["k_proj", "v_proj"] : ["q_proj", "k_proj", "v_proj"])
            qNorm = try m.get(path + ".q_norm")
            kNorm = try m.get(path + ".k_norm")
            out = try m.get(path + ".o_proj")
            if !cross, abs(qNorm.eps - kNorm.eps) < 1e-12, dim == 64 || dim == 128 || dim == 256 {
                invFreq = FusedMetalKernels.makeInvFreq(headDim: dim, base: theta)
            } else {
                invFreq = nil
            }
        }

        func memory(_ x: MLXArray) -> (MLXArray, MLXArray) {
            let kv = projection(x)
            return (kNorm(kv[0].reshaped(1, -1, heads, dim)).transposed(0, 2, 1, 3),
                    kv[1].reshaped(1, -1, heads, dim).transposed(0, 2, 1, 3))
        }

        func callAsFunction(
            _ x: MLXArray, mask: MLXFast.ScaledDotProductAttentionMaskMode,
            cache: KVCacheSimple? = nil, memory: (MLXArray, MLXArray)? = nil
        ) -> MLXArray {
            let t = x.dim(1)
            let y: MLXArray
            if let memory, let query {
                let q = t == 1
                    ? MLXFast.rmsNorm(query(x).reshaped(1, heads, 1, dim), weight: qNorm.weight, eps: qNorm.eps)
                    : qNorm(query(x).reshaped(1, t, heads, dim)).transposed(0, 2, 1, 3)
                y = MLXFast.scaledDotProductAttention(queries: q, keys: memory.0, values: memory.1, scale: scale, mask: mask)
            } else {
                let offset = cache?.offset ?? 0
                let q: MLXArray
                let k: MLXArray
                let v: MLXArray
                if let invFreq,
                   let fusedQKV = projection.packedIfFusable(x),
                   let split = FusedMetalKernels.qkvSplitNormRoPE(
                       fusedQKV,
                       qWeight: qNorm.weight,
                       kWeight: kNorm.weight,
                       invFreq: invFreq,
                       offset: offset,
                       eps: qNorm.eps,
                       numHeads: heads,
                       numKvHeads: kvHeads,
                       headDim: dim,
                       normFirst: true
                   ) {
                    (q, k, v) = split
                } else {
                    let qkv = projection(x)
                    if t == 1 {
                        q = rope(MLXFast.rmsNorm(qkv[0].reshaped(1, heads, 1, dim), weight: qNorm.weight, eps: qNorm.eps), offset: offset)
                        k = rope(MLXFast.rmsNorm(qkv[1].reshaped(1, kvHeads, 1, dim), weight: kNorm.weight, eps: kNorm.eps), offset: offset)
                        v = qkv[2].reshaped(1, kvHeads, 1, dim)
                    } else {
                        q = rope(qNorm(qkv[0].reshaped(1, t, heads, dim)).transposed(0, 2, 1, 3), offset: offset)
                        k = rope(kNorm(qkv[1].reshaped(1, t, kvHeads, dim)).transposed(0, 2, 1, 3), offset: offset)
                        v = qkv[2].reshaped(1, t, kvHeads, dim).transposed(0, 2, 1, 3)
                    }
                }
                if let cache {
                    let (ck, cv) = cache.update(keys: k, values: v)
                    y = MLXFast.scaledDotProductAttention(queries: q, keys: ck, values: cv, scale: scale, mask: mask)
                } else {
                    y = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale, mask: mask)
                }
            }
            let outIn = t == 1 ? y.reshaped(1, 1, -1) : y.transposed(0, 2, 1, 3).reshaped(1, t, -1)
            return out(outIn)
        }
    }

    private struct EncoderBlock {
        let first, second: FeedForward
        let attention: Attention
        let beforeFirst, beforeSecond, beforeAttention, beforeConv: RMSNorm
        let expand, depthwise, contract: Conv1d
        let bnScale, bnShift: MLXArray

        init(_ m: Modules, _ path: String, _ c: CohereTranscribe2EncoderConfig) throws {
            first = try FeedForward(m, path + ".feed_forward1")
            second = try FeedForward(m, path + ".feed_forward2")
            attention = try Attention(m, path + ".self_attn", heads: c.numAttentionHeads, kv: c.numAttentionHeads,
                                      dim: c.headDim, theta: c.ropeTheta)
            beforeFirst = try m.get(path + ".norm_feed_forward1")
            beforeSecond = try m.get(path + ".norm_feed_forward2")
            beforeAttention = try m.get(path + ".norm_self_att")
            beforeConv = try m.get(path + ".norm_conv")
            expand = try m.get(path + ".conv.pointwise_conv1")
            depthwise = try m.get(path + ".conv.depthwise_conv")
            contract = try m.get(path + ".conv.pointwise_conv2")
            let norm: BatchNorm = try m.get(path + ".conv.norm")
            let params = Dictionary(uniqueKeysWithValues: norm.parameters().flattened())
            guard let mean = params["running_mean"], let variance = params["running_var"],
                  let weight = params["weight"], let bias = params["bias"] else { throw Unsupported.layout }
            let invStd = rsqrt(variance.asType(.float32) + Float(1e-5))
            let scaleF32 = weight.asType(.float32) * invStd
            let shiftF32 = bias.asType(.float32) - mean.asType(.float32) * scaleF32
            bnScale = scaleF32.asType(weight.dtype)
            bnShift = shiftF32.asType(weight.dtype)
            eval(bnScale, bnShift)
        }

        func callAsFunction(_ x: MLXArray, mask: MLXArray, valid: MLXArray) -> MLXArray {
            var x = FastCohereRunner.halfResidual(x, first(beforeFirst(x)))
            x = x + attention(beforeAttention(x), mask: .array(mask))
            let parts = split(expand(beforeConv(x)), parts: 2, axis: -1)
            let gated = FastCohereRunner.maskedGLU(parts[0], parts[1], valid)
            let activated = FastCohereRunner.foldedBatchNormSiLU(depthwise(gated), bnScale, bnShift)
            x = x + contract(activated)
            return FastCohereRunner.halfResidual(x, second(beforeSecond(x)))
        }
    }

    private static let halfResidual: @Sendable (MLXArray, MLXArray) -> MLXArray =
        MLX.compile(shapeless: true) { x, delta in x + Float(0.5) * delta }

    private static let maskedGLU: @Sendable (MLXArray, MLXArray, MLXArray) -> MLXArray =
        MLX.compile(shapeless: true) { signal, gate, valid in signal * sigmoid(gate) * valid }

    private static let foldedBatchNormSiLU: @Sendable (MLXArray, MLXArray, MLXArray) -> MLXArray =
        MLX.compile(shapeless: true) { x, scale, shift in
            let y = x * scale + shift
            return y * sigmoid(y)
        }

    private struct DecoderBlock {
        let attention, cross: Attention
        let beforeSelf, beforeCross, beforeMLP: RMSNorm
        let mlp: FeedForward

        init(_ m: Modules, _ path: String, _ c: CohereTranscribe2DecoderConfig) throws {
            attention = try Attention(m, path + ".self_attn", heads: c.numAttentionHeads, kv: c.numKeyValueHeads,
                                      dim: c.headDim, theta: c.ropeTheta)
            cross = try Attention(m, path + ".encoder_attn", heads: c.numAttentionHeads, kv: c.numAttentionHeads,
                                  dim: c.headDim, theta: c.ropeTheta, cross: true)
            beforeSelf = try m.get(path + ".input_layernorm")
            beforeCross = try m.get(path + ".post_attention_layernorm")
            beforeMLP = try m.get(path + ".final_layernorm")
            mlp = try FeedForward(m, path + ".mlp")
        }
    }

    private func encode(_ audio: MLXArray) throws -> (MLXArray, MLXArray) {
        let (features, frames) = CohereFrontend.features(audio, filters: filters, window: window, dither: dither)
        var x = features.asType(dtype).expandedDimensions(axis: -1)
        var count = frames
        for (layer, stride) in zip(subsampler, [2, 0, 2, 1, 0, 2, 1, 0]) {
            x = layer(x)
            if stride == 2 { count = (count + 1) / 2 }
            if stride > 0 && count < x.dim(1) {
                let keep = MLXArray(0 ..< Int32(x.dim(1))) .< Int32(count)
                x = x * keep.reshaped(1, -1, 1, 1).asType(x.dtype)
            }
        }
        x = input(x.transposed(0, 1, 3, 2).reshaped(1, x.dim(1), -1))
        let keep = MLXArray(0 ..< Int32(x.dim(1))) .< Int32(count)
        let mask = keep.reshaped(1, 1, 1, -1)
        let valid = keep.reshaped(1, -1, 1).asType(x.dtype)
        // Submit groups of layers without a CPU/GPU barrier between adjacent blocks.
        for (i, layer) in encoder.enumerated() {
            try Task.checkCancellation()
            x = layer(x, mask: mask, valid: valid)
            if i % 4 == 3 { asyncEval(x) }
        }
        return (bridge(outNorm(x)), mask)
    }

    func decode(_ audio: MLXArray, prompt: [Int], limit: Int, onPartial: ((String) -> Void)?) throws -> String {
        let budget = min(limit, config.decoder.maxPositionEmbeddings - prompt.count)
        guard budget > 0 else { throw Unsupported.layout }
        let (memory, mask) = try encode(audio)
        // One cache per layer per invocation. No audio, speaker or partial state crosses sources.
        let cross = decoder.map { $0.cross.memory(memory) }
        let caches = decoder.map { _ in
            let cache = KVCacheSimple()
            cache.step = 64
            return cache
        }
        func predict(_ ids: MLXArray) -> MLXArray {
            var x = embedding(ids)
            let selfMask: MLXFast.ScaledDotProductAttentionMaskMode = ids.dim(1) > 1 ? .causal : .none
            let crossMask: MLXFast.ScaledDotProductAttentionMaskMode = .array(mask)
            let hidden: MLXArray
            if let addNorm = decoderAddRMSNorm, !decoder.isEmpty {
                var normed = decoder[0].beforeSelf(x)
                for i in 0..<decoder.count {
                    let layer = decoder[i]
                    let selfDelta = layer.attention(normed, mask: selfMask, cache: caches[i])
                    let (afterSelf, crossNormed) = addNorm(x, selfDelta, layer.beforeCross.weight)
                    let crossDelta = layer.cross(crossNormed, mask: crossMask, memory: cross[i])
                    let (afterCross, mlpNormed) = addNorm(afterSelf, crossDelta, layer.beforeMLP.weight)
                    let mlpDelta = layer.mlp(mlpNormed)
                    let nextW = (i + 1 < decoder.count) ? decoder[i + 1].beforeSelf.weight : norm.weight
                    (x, normed) = addNorm(afterCross, mlpDelta, nextW)
                }
                hidden = normed
            } else {
                for (i, layer) in decoder.enumerated() {
                    x = x + layer.attention(layer.beforeSelf(x), mask: selfMask, cache: caches[i])
                    x = x + layer.cross(layer.beforeCross(x), mask: crossMask, memory: cross[i])
                    x = x + layer.mlp(layer.beforeMLP(x))
                }
                hidden = norm(x)
            }
            // Project ONLY the final token through the vocabulary head (eliminates ~prompt.count x prefill lm_head FLOPs).
            let last = hidden.dim(1) == 1 ? hidden : hidden[0..., (hidden.dim(1) - 1)..., 0...]
            let logits = output.map { $0(last) } ?? embedding.asLinear(last)
            return argMax(logits[0..., -1, 0...].asType(.float32), axis: -1)
        }
        var tokens: [Int] = []
        var lastEmitCount = 0
        var next = predict(MLXArray(prompt.map(Int32.init)).reshaped(1, -1))
        asyncEval(next)
        for i in 0..<budget {
            try Task.checkCancellation()
            // Queue the dependent token while the GPU finishes the current one.
            let current = next
            if i + 1 < budget {
                next = predict(current.reshaped(1, 1))
                asyncEval(next)
            }
            let token = current.item(Int.self)
            if token == config.eosTokenId { break }
            tokens.append(token)
            if let onPartial, lastEmitCount == 0 || tokens.count - lastEmitCount >= 3 {
                let text = tokenizer.decode(tokens: tokens, skipSpecialTokens: true)
                if !text.isEmpty, !text.hasSuffix("\u{FFFD}") {
                    lastEmitCount = tokens.count
                    onPartial(text)
                }
            }
        }
        return tokenizer.decode(tokens: tokens, skipSpecialTokens: true)
    }
}
