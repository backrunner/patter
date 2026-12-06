import Foundation
import MLX
import MLXAudioCore
import MLXAudioSTT
import MLXFast
import MLXLLM
import MLXLMCommon
import MLXNN

// MARK: - Shared Fused Operator Helpers

enum FusedOps {
    /// Fused SwiGLU kernel: `silu(gate) * up` in one shapeless compiled Metal kernel.
    static let swiglu: @Sendable (MLXArray, MLXArray) -> MLXArray = MLX.compile(shapeless: true) { gate, up in
        (gate * MLX.sigmoid(gate)) * up
    }

    @inline(__always)
    static func gateUpSwiglu(_ gateUpOut: MLXArray) -> MLXArray {
        let half = gateUpOut.dim(-1) / 2
        return swiglu(gateUpOut[.ellipsis, 0..<half], gateUpOut[.ellipsis, half...])
    }

    /// Fused Whisper-style log-Mel normalization (clamping, log10, dynamic range clamp, affine scale).
    static let whisperLogMel: @Sendable (MLXArray) -> MLXArray = MLX.compile(shapeless: true) { mel in
        let clipped = MLX.log10(MLX.maximum(mel, Float(1e-10)))
        let maxVal = clipped.max()
        return (MLX.maximum(clipped, maxVal - Float(8.0)) + Float(4.0)) * Float(0.25)
    }

    static func makeAddRMSNorm(eps: Float) -> @Sendable (MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray) {
        MLX.compile(shapeless: true) { residual, delta, weight in
            let sum = residual + delta
            return (sum, MLXFast.rmsNorm(sum, weight: weight, eps: eps))
        }
    }

    static func canFuse(_ a: Linear, _ b: Linear) -> Bool {
        if let qa = a as? QuantizedLinear, let qb = b as? QuantizedLinear {
            return qa.groupSize == qb.groupSize
                && qa.bits == qb.bits
                && qa.mode == qb.mode
                && (qa.bias == nil) == (qb.bias == nil)
                && (qa.biases == nil) == (qb.biases == nil)
                && qa.globalScale == nil
                && qb.globalScale == nil
        }
        if !(a is QuantizedLinear) && !(b is QuantizedLinear) {
            return (a.bias == nil) == (b.bias == nil)
        }
        return false
    }

    static func fuse(_ layers: [Linear]) -> Linear? {
        guard layers.count >= 2 else { return nil }
        for i in 1..<layers.count {
            guard canFuse(layers[0], layers[i]) else { return nil }
        }
        if let q0 = layers[0] as? QuantizedLinear {
            let qs = layers.compactMap { $0 as? QuantizedLinear }
            guard qs.count == layers.count else { return nil }
            let weight = MLX.concatenated(qs.map(\.weight), axis: 0)
            let scales = MLX.concatenated(qs.map(\.scales), axis: 0)
            let biases: MLXArray? = q0.biases != nil ? MLX.concatenated(qs.compactMap(\.biases), axis: 0) : nil
            let bias: MLXArray? = q0.bias != nil ? MLX.concatenated(qs.compactMap(\.bias), axis: 0) : nil
            eval(weight, scales)
            if let biases { eval(biases) }
            if let bias { eval(bias) }
            return QuantizedLinear(
                weight: weight,
                bias: bias,
                scales: scales,
                biases: biases,
                groupSize: q0.groupSize,
                bits: q0.bits,
                mode: q0.mode,
                globalScale: nil
            )
        } else {
            let weight = MLX.concatenated(layers.map(\.weight), axis: 0)
            let bias: MLXArray? = layers[0].bias != nil ? MLX.concatenated(layers.compactMap(\.bias), axis: 0) : nil
            eval(weight)
            if let bias { eval(bias) }
            return Linear(weight: weight, bias: bias)
        }
    }

    /// Releases replaced original weight buffers from the parent Module so weight fusion adds 0 MiB steady-state RAM.
    static func releaseReplaced(_ layers: [Linear]) {
        let empty = MLXArray([Float]())
        for layer in layers {
            var dict: [String: MLXArray] = ["weight": empty]
            if layer.bias != nil { dict["bias"] = empty }
            if let q = layer as? QuantizedLinear {
                dict["scales"] = empty
                if q.biases != nil { dict["biases"] = empty }
            }
            _ = layer.update(parameters: ModuleParameters.unflattened(dict))
        }
    }

    static func childModule(_ parent: Module, key: String) -> Module? {
        guard case .value(let item) = parent.children()[key] else { return nil }
        return item
    }

    static func childArray(_ parent: Module, key: String) -> [Module]? {
        guard case .array(let items) = parent.children()[key] else { return nil }
        var out = [Module]()
        out.reserveCapacity(items.count)
        for item in items {
            guard case .value(let mod) = item else { return nil }
            out.append(mod)
        }
        return out
    }
}

// MARK: - Fast Text Translation Runner Protocol & Factory

/// Shared interface for zero-extra-RAM fused & compiled text translation runners
/// (`FastHunyuanRunner` for Hy-MT3 / HY-MT, `FastQwen3TextRunner` for Qwen3).
protocol FastTextTranslationRunner: AnyObject, Sendable {
    var layerCount: Int { get }
    /// Populates KV cache for a static prompt prefix WITHOUT running the large vocab `lm_head`.
    func prefillOnly(_ tokens: MLXArray, cache: [any MLXLMCommon.KVCache])
    /// Prefills suffix tokens and projects ONLY the final token through `lm_head` -> greedy token `[1]`.
    func prefillAndFirstToken(_ tokens: MLXArray, cache: [any MLXLMCommon.KVCache]) -> MLXArray
    /// Single-token compiled autoregressive decode step -> greedy next token `[1]`.
    func decodeNextToken(_ tokenArr: MLXArray, cache: [any MLXLMCommon.KVCache]) -> MLXArray
    /// Batched prefill over left-padded suffix tokens `[B, L]` with shared prefix KV -> greedy tokens `[B]`.
    func prefillAndFirstTokensBatch(
        _ paddedTokens: MLXArray,
        cache: [any MLXLMCommon.KVCache],
        ropeOffset: MLXArray,
        mask: MLXArray
    ) -> MLXArray
    /// Batched single-token decode step `[B]` with per-row RoPE offsets `[B]` and padding mask -> greedy tokens `[B]`.
    func decodeNextTokensBatch(
        _ tokens: MLXArray,
        cache: [any MLXLMCommon.KVCache],
        ropeOffset: MLXArray,
        mask: MLXArray
    ) -> MLXArray
}

enum FastTextRunnerFactory {
    static func make(wrapping model: any MLXLMCommon.LanguageModel) -> (any FastTextTranslationRunner)? {
        if let hunyuan = FastHunyuanRunner(wrapping: model) { return hunyuan }
        if let qwen3 = FastQwen3TextRunner(wrapping: model) { return qwen3 }
        return nil
    }
}

private enum SharedQKVProjection: @unchecked Sendable {
    case fusedQKV(Linear, qDim: Int, kDim: Int)
    case fusedQKAndV(qk: Linear, v: Linear, qDim: Int)
    case separate(q: Linear, k: Linear, v: Linear)

    @inline(__always)
    func project(_ x: MLXArray) -> (MLXArray, MLXArray, MLXArray) {
        switch self {
        case .fusedQKV(let proj, let qDim, let kDim):
            let qkv = proj(x)
            return (
                qkv[.ellipsis, 0..<qDim],
                qkv[.ellipsis, qDim..<(qDim + kDim)],
                qkv[.ellipsis, (qDim + kDim)...]
            )
        case .fusedQKAndV(let qkProj, let vProj, let qDim):
            let qk = qkProj(x)
            return (
                qk[.ellipsis, 0..<qDim],
                qk[.ellipsis, qDim...],
                vProj(x)
            )
        case .separate(let wq, let wk, let wv):
            return (wq(x), wk(x), wv(x))
        }
    }
}

private func extractPrivateMLXArray(_ object: Any, named target: String) -> MLXArray? {
    var mirror: Mirror? = Mirror(reflecting: object)
    while let current = mirror {
        for child in current.children where child.label == target {
            if let arr = child.value as? MLXArray { return arr }
        }
        mirror = current.superclassMirror
    }
    return nil
}

// MARK: - Fast Fused Hunyuan (Hy-MT3) Runner

/// Zero-extra-RAM fused inference runner tailored for `HunyuanModel` (`Hy-MT3-1.8B` / `Hy-MT3-7B`):
/// 1. Last-token-only `lm_head` projection during prefill (and zero `lm_head` during prefix cache warmup).
/// 2. Fused `gate_proj + up_proj` quantized matmul + single-kernel JIT `gateUpSwiglu` across all 32 layers.
/// 3. Fused `q_proj + k_proj + v_proj` (uniform 4/8-bit layers) or `q_proj + k_proj` (mixed 4/6-bit layers).
/// 4. Shared evaluated Dynamic-NTK RoPE frequency table across all 32 layers + scalar-offset `mlx_fast_rope`.
/// 5. Zero-transpose `L=1` head reshaping + direct `KVCacheSimple` SDPA (`mask: .none`) for single-token decode.
/// 6. True batched prefill & decode (`[B, L]` / `[B, 1]`) over shared prefix KV for multi-chunk & screen OCR workloads.
final class FastHunyuanRunner: FastTextTranslationRunner, @unchecked Sendable {
    private struct Layer: @unchecked Sendable {
        let inputNormW: MLXArray
        let postNormW: MLXArray
        let qkv: SharedQKVProjection
        let wo: Linear
        let queryNormW: MLXArray?
        let keyNormW: MLXArray?
        let rope: DynamicNTKAlphaRoPE
        let numHeads: Int
        let numKvHeads: Int
        let headDim: Int
        let scale: Float
        let gateUp: Linear
        let down: Linear
    }

    private let embedTokens: Embedding
    private let lmHead: Linear?
    private let finalNormW: MLXArray
    private let eps: Float
    private let sharedRopeFreqs: MLXArray?
    private let addRMSNorm: @Sendable (MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray)
    private let layers: [Layer]

    var layerCount: Int { layers.count }

    init?(wrapping model: any MLXLMCommon.LanguageModel) {
        guard let hunyuan = model as? HunyuanModel else { return nil }
        let inner = hunyuan.model
        guard let embed = FusedOps.childModule(inner, key: "embed_tokens") as? Embedding,
              let finalNorm = FusedOps.childModule(inner, key: "norm") as? RMSNorm,
              let rawLayers = FusedOps.childArray(inner, key: "layers"),
              !rawLayers.isEmpty,
              rawLayers.count == hunyuan.kvHeads.count else { return nil }

        let head = FusedOps.childModule(hunyuan, key: "lm_head") as? Linear
        let epsVal = finalNorm.eps
        var built = [Layer]()
        built.reserveCapacity(rawLayers.count)
        var replaced = [Linear]()

        for (i, blk) in rawLayers.enumerated() {
            guard let inNorm = FusedOps.childModule(blk, key: "input_layernorm") as? RMSNorm,
                  let postNorm = FusedOps.childModule(blk, key: "post_attention_layernorm") as? RMSNorm,
                  let attn = FusedOps.childModule(blk, key: "self_attn"),
                  let mlp = FusedOps.childModule(blk, key: "mlp"),
                  let wq = FusedOps.childModule(attn, key: "q_proj") as? Linear,
                  let wk = FusedOps.childModule(attn, key: "k_proj") as? Linear,
                  let wv = FusedOps.childModule(attn, key: "v_proj") as? Linear,
                  let wo = FusedOps.childModule(attn, key: "o_proj") as? Linear,
                  let rope = FusedOps.childModule(attn, key: "rope") as? DynamicNTKAlphaRoPE,
                  let gate = FusedOps.childModule(mlp, key: "gate_proj") as? Linear,
                  let up = FusedOps.childModule(mlp, key: "up_proj") as? Linear,
                  let down = FusedOps.childModule(mlp, key: "down_proj") as? Linear,
                  let gateUp = FusedOps.fuse([gate, up]) else {
                return nil
            }
            guard abs(inNorm.eps - epsVal) < 1e-12 && abs(postNorm.eps - epsVal) < 1e-12 else { return nil }

            let qNorm = FusedOps.childModule(attn, key: "query_layernorm") as? RMSNorm
            let kNorm = FusedOps.childModule(attn, key: "key_layernorm") as? RMSNorm
            if let qNorm, abs(qNorm.eps - epsVal) >= 1e-12 { return nil }
            if let kNorm, abs(kNorm.eps - epsVal) >= 1e-12 { return nil }

            let kvHeads = hunyuan.kvHeads[i]
            let qDim = wq.shape.0
            let kDim = wk.shape.0
            guard kvHeads > 0, kDim % kvHeads == 0 else { return nil }
            let headDim = kDim / kvHeads
            guard headDim > 0, qDim % headDim == 0 else { return nil }
            let numHeads = qDim / headDim

            let qkv: SharedQKVProjection
            if let fusedAll = FusedOps.fuse([wq, wk, wv]) {
                qkv = .fusedQKV(fusedAll, qDim: qDim, kDim: kDim)
                replaced.append(contentsOf: [wq, wk, wv])
            } else if let fusedQK = FusedOps.fuse([wq, wk]) {
                qkv = .fusedQKAndV(qk: fusedQK, v: wv, qDim: qDim)
                replaced.append(contentsOf: [wq, wk])
            } else {
                qkv = .separate(q: wq, k: wk, v: wv)
            }
            replaced.append(contentsOf: [gate, up])

            built.append(Layer(
                inputNormW: inNorm.weight,
                postNormW: postNorm.weight,
                qkv: qkv,
                wo: wo,
                queryNormW: qNorm?.weight,
                keyNormW: kNorm?.weight,
                rope: rope,
                numHeads: numHeads,
                numKvHeads: kvHeads,
                headDim: headDim,
                scale: pow(Float(headDim), -0.5),
                gateUp: gateUp,
                down: down
            ))
        }

        // Evaluate shared Dynamic-NTK RoPE frequencies once across all 32 layers.
        let extractedFreqs = extractPrivateMLXArray(built[0].rope, named: "_freqs")
        if let extractedFreqs {
            eval(extractedFreqs)
        }

        // All layers succeeded: release replaced unfused buffers to keep active memory unchanged.
        FusedOps.releaseReplaced(replaced)
        Memory.clearCache()

        self.embedTokens = embed
        self.lmHead = head
        self.finalNormW = finalNorm.weight
        self.eps = epsVal
        self.sharedRopeFreqs = extractedFreqs
        self.addRMSNorm = FusedOps.makeAddRMSNorm(eps: epsVal)
        self.layers = built
    }

    @inline(__always)
    private func applyRoPE(_ x: MLXArray, layer: Layer, offset: MLXLMCommon.RoPEOffset) -> MLXArray {
        if let freqs = sharedRopeFreqs {
            switch offset {
            case .scalar(let v):
                return MLXFast.RoPE(x, dimensions: layer.headDim, traditional: false, base: nil, scale: 1.0, offset: v, freqs: freqs)
            case .batch(let arr):
                return MLXFast.RoPE(x, dimensions: layer.headDim, traditional: false, base: nil, scale: 1.0, offset: arr, freqs: freqs)
            }
        }
        return applyRotaryPosition(layer.rope, to: x, offset: offset)
    }

    private func backbone(
        _ tokens: MLXArray,
        cache: [any MLXLMCommon.KVCache],
        explicitRoPEOffset: MLXLMCommon.RoPEOffset? = nil,
        explicitMask: MLXFast.ScaledDotProductAttentionMaskMode? = nil
    ) -> MLXArray {
        var h = embedTokens(tokens)
        let b = h.dim(0)
        let l = h.dim(1)
        let mask = explicitMask ?? (l == 1 ? .none : MLXLMCommon.createAttentionMask(h: h, cache: cache.first))
        let sharedScalarOffset: Int? = (explicitRoPEOffset == nil && l == 1) ? cache[0].offset : nil
        var normed = MLXFast.rmsNorm(h, weight: layers[0].inputNormW, eps: eps)

        for i in 0..<layers.count {
            let layer = layers[i]
            let layerCache = cache[i]

            let (qRaw, kRaw, vRaw) = layer.qkv.project(normed)
            var q: MLXArray
            var k: MLXArray
            let v: MLXArray
            if l == 1 {
                // Zero-transpose fast layout for any batch size when L == 1.
                q = qRaw.reshaped(b, layer.numHeads, 1, layer.headDim)
                k = kRaw.reshaped(b, layer.numKvHeads, 1, layer.headDim)
                v = vRaw.reshaped(b, layer.numKvHeads, 1, layer.headDim)
            } else {
                q = qRaw.reshaped(b, l, layer.numHeads, layer.headDim).transposed(0, 2, 1, 3)
                k = kRaw.reshaped(b, l, layer.numKvHeads, layer.headDim).transposed(0, 2, 1, 3)
                v = vRaw.reshaped(b, l, layer.numKvHeads, layer.headDim).transposed(0, 2, 1, 3)
            }

            let offset: MLXLMCommon.RoPEOffset
            if let scalar = sharedScalarOffset {
                offset = .scalar(scalar)
            } else {
                offset = explicitRoPEOffset ?? layerCache.ropeOffset
            }
            q = applyRoPE(q, layer: layer, offset: offset)
            k = applyRoPE(k, layer: layer, offset: offset)

            if let qW = layer.queryNormW, let kW = layer.keyNormW {
                q = MLXFast.rmsNorm(q, weight: qW, eps: eps)
                k = MLXFast.rmsNorm(k, weight: kW, eps: eps)
            }

            let rawAttn: MLXArray
            if let simple = layerCache as? MLXLMCommon.KVCacheSimple {
                let (ck, cv) = simple.update(keys: k, values: v)
                rawAttn = MLXFast.scaledDotProductAttention(
                    queries: q, keys: ck, values: cv, scale: layer.scale, mask: mask
                )
            } else {
                rawAttn = MLXLMCommon.attentionWithCacheUpdate(
                    queries: q, keys: k, values: v, cache: layerCache, scale: layer.scale, mask: mask
                )
            }
            let attnOut = l == 1
                ? rawAttn.reshaped(b, 1, -1)
                : rawAttn.transposed(0, 2, 1, 3).reshaped(b, l, -1)

            let rAttn = layer.wo(attnOut)
            let (hAfterAttn, postNormed) = addRMSNorm(h, rAttn, layer.postNormW)
            let mlpOut = layer.down(FusedOps.gateUpSwiglu(layer.gateUp(postNormed)))

            if i + 1 < layers.count {
                let (hNext, nextNormed) = addRMSNorm(hAfterAttn, mlpOut, layers[i + 1].inputNormW)
                h = hNext
                normed = nextNormed
            } else {
                let (hFinal, finalNormed) = addRMSNorm(hAfterAttn, mlpOut, finalNormW)
                h = hFinal
                normed = finalNormed
            }
        }
        return normed
    }

    private func projectLastToken(_ hidden: MLXArray) -> MLXArray {
        let last = hidden.dim(1) == 1 ? hidden : hidden[0..., (hidden.dim(1) - 1)..., 0...]
        let logits: MLXArray
        if let lmHead {
            logits = lmHead(last)
        } else {
            logits = embedTokens.asLinear(last)
        }
        return logits[0..., -1, 0...].argMax(axis: -1)
    }

    /// Populates KV cache for a static prompt prefix WITHOUT running the 128k-vocab `lm_head`.
    func prefillOnly(_ tokens: MLXArray, cache: [any MLXLMCommon.KVCache]) {
        _ = backbone(tokens.expandedDimensions(axis: 0), cache: cache)
    }

    /// Prefills suffix tokens and projects ONLY the final token through `lm_head` -> returns greedy token `[1]`.
    func prefillAndFirstToken(_ tokens: MLXArray, cache: [any MLXLMCommon.KVCache]) -> MLXArray {
        let hidden = backbone(tokens.expandedDimensions(axis: 0), cache: cache)
        return projectLastToken(hidden)
    }

    /// Single-token autoregressive decode step -> returns greedy next token `[1]`.
    func decodeNextToken(_ tokenArr: MLXArray, cache: [any MLXLMCommon.KVCache]) -> MLXArray {
        let hidden = backbone(tokenArr.reshaped(1, 1), cache: cache, explicitMask: .none)
        return projectLastToken(hidden)
    }

    func prefillAndFirstTokensBatch(
        _ paddedTokens: MLXArray,
        cache: [any MLXLMCommon.KVCache],
        ropeOffset: MLXArray,
        mask: MLXArray
    ) -> MLXArray {
        let hidden = backbone(
            paddedTokens,
            cache: cache,
            explicitRoPEOffset: .batch(ropeOffset),
            explicitMask: .array(mask)
        )
        return projectLastToken(hidden)
    }

    func decodeNextTokensBatch(
        _ tokens: MLXArray,
        cache: [any MLXLMCommon.KVCache],
        ropeOffset: MLXArray,
        mask: MLXArray
    ) -> MLXArray {
        let hidden = backbone(
            tokens.reshaped(-1, 1),
            cache: cache,
            explicitRoPEOffset: .batch(ropeOffset),
            explicitMask: .array(mask)
        )
        return projectLastToken(hidden)
    }
}

// MARK: - Fast Fused Qwen3 Text Runner

/// Zero-extra-RAM fused inference runner for `Qwen3Model` (e.g. `Qwen3-1.7B-4bit`, `Qwen3-4B-Instruct-2507-4bit`).
/// Matches Qwen3's exact `QK-RMSNorm -> RoPE` ordering, with zero-transpose L=1 decode and batched multi-item decode.
final class FastQwen3TextRunner: FastTextTranslationRunner, @unchecked Sendable {
    private struct Layer: @unchecked Sendable {
        let inputNormW: MLXArray
        let postNormW: MLXArray
        let qkv: SharedQKVProjection
        let wo: Linear
        let qNormW: MLXArray
        let kNormW: MLXArray
        let rope: any MLXLMCommon.RoPELayer
        let numHeads: Int
        let numKvHeads: Int
        let headDim: Int
        let scale: Float
        let gateUp: Linear
        let down: Linear
    }

    private let embedTokens: Embedding
    private let lmHead: Linear?
    private let finalNormW: MLXArray
    private let eps: Float
    private let addRMSNorm: @Sendable (MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray)
    private let layers: [Layer]

    var layerCount: Int { layers.count }

    init?(wrapping model: any MLXLMCommon.LanguageModel) {
        guard let qwen = model as? Qwen3Model else { return nil }
        let inner = qwen.model
        guard let embed = FusedOps.childModule(inner, key: "embed_tokens") as? Embedding,
              let finalNorm = FusedOps.childModule(inner, key: "norm") as? RMSNorm,
              let rawLayers = FusedOps.childArray(inner, key: "layers"),
              !rawLayers.isEmpty,
              rawLayers.count == qwen.kvHeads.count else { return nil }

        // Only wrap full-attention Qwen3 models (no sliding window).
        if let innerMirror = Mirror(reflecting: inner).children.first(where: { $0.label == "slidingWindow" }),
           case Optional<Any>.some(let win) = innerMirror.value,
           win is Int {
            return nil
        }

        let head = FusedOps.childModule(qwen, key: "lm_head") as? Linear
        let epsVal = finalNorm.eps
        var built = [Layer]()
        built.reserveCapacity(rawLayers.count)
        var replaced = [Linear]()

        for (i, blk) in rawLayers.enumerated() {
            guard let inNorm = FusedOps.childModule(blk, key: "input_layernorm") as? RMSNorm,
                  let postNorm = FusedOps.childModule(blk, key: "post_attention_layernorm") as? RMSNorm,
                  let attn = FusedOps.childModule(blk, key: "self_attn"),
                  let mlp = FusedOps.childModule(blk, key: "mlp"),
                  let wq = FusedOps.childModule(attn, key: "q_proj") as? Linear,
                  let wk = FusedOps.childModule(attn, key: "k_proj") as? Linear,
                  let wv = FusedOps.childModule(attn, key: "v_proj") as? Linear,
                  let wo = FusedOps.childModule(attn, key: "o_proj") as? Linear,
                  let qNorm = FusedOps.childModule(attn, key: "q_norm") as? RMSNorm,
                  let kNorm = FusedOps.childModule(attn, key: "k_norm") as? RMSNorm,
                  let rope = (FusedOps.childModule(attn, key: "rope") as? any MLXLMCommon.RoPELayer)
                      ?? (Mirror(reflecting: attn).children.first(where: { $0.label == "rope" })?.value as? any MLXLMCommon.RoPELayer),
                  let gate = FusedOps.childModule(mlp, key: "gate_proj") as? Linear,
                  let up = FusedOps.childModule(mlp, key: "up_proj") as? Linear,
                  let down = FusedOps.childModule(mlp, key: "down_proj") as? Linear,
                  let gateUp = FusedOps.fuse([gate, up]) else {
                return nil
            }
            guard abs(inNorm.eps - epsVal) < 1e-12
                    && abs(postNorm.eps - epsVal) < 1e-12
                    && abs(qNorm.eps - epsVal) < 1e-12
                    && abs(kNorm.eps - epsVal) < 1e-12 else { return nil }

            let kvHeads = qwen.kvHeads[i]
            let qDim = wq.shape.0
            let kDim = wk.shape.0
            guard kvHeads > 0, kDim % kvHeads == 0 else { return nil }
            let headDim = kDim / kvHeads
            guard headDim > 0, qDim % headDim == 0 else { return nil }
            let numHeads = qDim / headDim

            let qkv: SharedQKVProjection
            if let fusedAll = FusedOps.fuse([wq, wk, wv]) {
                qkv = .fusedQKV(fusedAll, qDim: qDim, kDim: kDim)
                replaced.append(contentsOf: [wq, wk, wv])
            } else if let fusedQK = FusedOps.fuse([wq, wk]) {
                qkv = .fusedQKAndV(qk: fusedQK, v: wv, qDim: qDim)
                replaced.append(contentsOf: [wq, wk])
            } else {
                qkv = .separate(q: wq, k: wk, v: wv)
            }
            replaced.append(contentsOf: [gate, up])

            built.append(Layer(
                inputNormW: inNorm.weight,
                postNormW: postNorm.weight,
                qkv: qkv,
                wo: wo,
                qNormW: qNorm.weight,
                kNormW: kNorm.weight,
                rope: rope,
                numHeads: numHeads,
                numKvHeads: kvHeads,
                headDim: headDim,
                scale: pow(Float(headDim), -0.5),
                gateUp: gateUp,
                down: down
            ))
        }

        FusedOps.releaseReplaced(replaced)
        Memory.clearCache()

        self.embedTokens = embed
        self.lmHead = head
        self.finalNormW = finalNorm.weight
        self.eps = epsVal
        self.addRMSNorm = FusedOps.makeAddRMSNorm(eps: epsVal)
        self.layers = built
    }

    private func backbone(
        _ tokens: MLXArray,
        cache: [any MLXLMCommon.KVCache],
        explicitRoPEOffset: MLXLMCommon.RoPEOffset? = nil,
        explicitMask: MLXFast.ScaledDotProductAttentionMaskMode? = nil
    ) -> MLXArray {
        var h = embedTokens(tokens)
        let b = h.dim(0)
        let l = h.dim(1)
        let mask = explicitMask ?? (l == 1 ? .none : MLXLMCommon.createAttentionMask(h: h, cache: cache.first))
        let sharedScalarOffset: Int? = (explicitRoPEOffset == nil && l == 1) ? cache[0].offset : nil
        var normed = MLXFast.rmsNorm(h, weight: layers[0].inputNormW, eps: eps)

        for i in 0..<layers.count {
            let layer = layers[i]
            let layerCache = cache[i]
            let (qRaw, kRaw, vRaw) = layer.qkv.project(normed)
            var q: MLXArray
            var k: MLXArray
            let v: MLXArray
            if l == 1 {
                q = MLXFast.rmsNorm(qRaw.reshaped(b, layer.numHeads, 1, layer.headDim), weight: layer.qNormW, eps: eps)
                k = MLXFast.rmsNorm(kRaw.reshaped(b, layer.numKvHeads, 1, layer.headDim), weight: layer.kNormW, eps: eps)
                v = vRaw.reshaped(b, layer.numKvHeads, 1, layer.headDim)
            } else {
                q = MLXFast.rmsNorm(qRaw.reshaped(b, l, layer.numHeads, layer.headDim), weight: layer.qNormW, eps: eps).transposed(0, 2, 1, 3)
                k = MLXFast.rmsNorm(kRaw.reshaped(b, l, layer.numKvHeads, layer.headDim), weight: layer.kNormW, eps: eps).transposed(0, 2, 1, 3)
                v = vRaw.reshaped(b, l, layer.numKvHeads, layer.headDim).transposed(0, 2, 1, 3)
            }

            let offset: MLXLMCommon.RoPEOffset
            if let scalar = sharedScalarOffset {
                offset = .scalar(scalar)
            } else {
                offset = explicitRoPEOffset ?? layerCache.ropeOffset
            }
            q = applyRotaryPosition(layer.rope, to: q, offset: offset)
            k = applyRotaryPosition(layer.rope, to: k, offset: offset)

            let rawAttn: MLXArray
            if let simple = layerCache as? MLXLMCommon.KVCacheSimple {
                let (ck, cv) = simple.update(keys: k, values: v)
                rawAttn = MLXFast.scaledDotProductAttention(
                    queries: q, keys: ck, values: cv, scale: layer.scale, mask: mask
                )
            } else {
                rawAttn = MLXLMCommon.attentionWithCacheUpdate(
                    queries: q, keys: k, values: v, cache: layerCache, scale: layer.scale, mask: mask
                )
            }
            let attnOut = l == 1
                ? rawAttn.reshaped(b, 1, -1)
                : rawAttn.transposed(0, 2, 1, 3).reshaped(b, l, -1)

            let rAttn = layer.wo(attnOut)
            let (hAfterAttn, postNormed) = addRMSNorm(h, rAttn, layer.postNormW)
            let mlpOut = layer.down(FusedOps.gateUpSwiglu(layer.gateUp(postNormed)))

            if i + 1 < layers.count {
                let (hNext, nextNormed) = addRMSNorm(hAfterAttn, mlpOut, layers[i + 1].inputNormW)
                h = hNext
                normed = nextNormed
            } else {
                let (hFinal, finalNormed) = addRMSNorm(hAfterAttn, mlpOut, finalNormW)
                h = hFinal
                normed = finalNormed
            }
        }
        return normed
    }

    private func projectLastToken(_ hidden: MLXArray) -> MLXArray {
        let last = hidden.dim(1) == 1 ? hidden : hidden[0..., (hidden.dim(1) - 1)..., 0...]
        let logits: MLXArray
        if let lmHead {
            logits = lmHead(last)
        } else {
            logits = embedTokens.asLinear(last)
        }
        return logits[0..., -1, 0...].argMax(axis: -1)
    }

    func prefillOnly(_ tokens: MLXArray, cache: [any MLXLMCommon.KVCache]) {
        _ = backbone(tokens.expandedDimensions(axis: 0), cache: cache)
    }

    func prefillAndFirstToken(_ tokens: MLXArray, cache: [any MLXLMCommon.KVCache]) -> MLXArray {
        let hidden = backbone(tokens.expandedDimensions(axis: 0), cache: cache)
        return projectLastToken(hidden)
    }

    func decodeNextToken(_ tokenArr: MLXArray, cache: [any MLXLMCommon.KVCache]) -> MLXArray {
        let hidden = backbone(tokenArr.reshaped(1, 1), cache: cache, explicitMask: .none)
        return projectLastToken(hidden)
    }

    func prefillAndFirstTokensBatch(
        _ paddedTokens: MLXArray,
        cache: [any MLXLMCommon.KVCache],
        ropeOffset: MLXArray,
        mask: MLXArray
    ) -> MLXArray {
        let hidden = backbone(
            paddedTokens,
            cache: cache,
            explicitRoPEOffset: .batch(ropeOffset),
            explicitMask: .array(mask)
        )
        return projectLastToken(hidden)
    }

    func decodeNextTokensBatch(
        _ tokens: MLXArray,
        cache: [any MLXLMCommon.KVCache],
        ropeOffset: MLXArray,
        mask: MLXArray
    ) -> MLXArray {
        let hidden = backbone(
            tokens.reshaped(-1, 1),
            cache: cache,
            explicitRoPEOffset: .batch(ropeOffset),
            explicitMask: .array(mask)
        )
        return projectLastToken(hidden)
    }
}

// MARK: - Fast Fused Qwen3-ASR Runner

/// Zero-sync, zero-extra-RAM fused runner for `Qwen3ASRModel`:
/// 1. Cached Hanning window + Slaney Mel filterbank + JIT log-Mel (zero intermediate `eval` syncs).
/// 2. Pre-embedded static prompt prefix & suffix + direct GPU concatenation (eliminates all 3 GPU->CPU syncs in audio merge).
/// 3. Last-token-only 151k-vocab `lm_head` projection during prefill (~100x fewer prefill lm_head FLOPs).
/// 4. Fused `qkv` + `gate_proj/up_proj` + JIT `gateUpSwiglu` + JIT `addRMSNorm` across all 28 decoder layers.
final class FastQwen3ASRRunner: @unchecked Sendable {
    private enum QKVProjection {
        case fusedQKV(Linear, qDim: Int, kDim: Int)
        case fusedQKAndV(qk: Linear, v: Linear, qDim: Int)
        case separate(q: Linear, k: Linear, v: Linear)
    }

    private struct Layer {
        let inputNormW: MLXArray
        let postNormW: MLXArray
        let qkv: QKVProjection
        let wo: Linear
        let qNormW: MLXArray
        let kNormW: MLXArray
        let rope: RoPE
        let numHeads: Int
        let numKvHeads: Int
        let headDim: Int
        let scale: Float
        let gateUp: Linear
        let down: Linear
    }

    private struct EncoderLayer {
        let attnNorm: LayerNorm
        let qkv: Linear
        let outProj: Linear
        let finalNorm: LayerNorm
        let fc1: Linear
        let fc2: Linear
        let numHeads: Int
        let headDim: Int
        let scale: Float
    }

    private struct FusedAudioEncoder {
        let conv2d1: Conv2d
        let conv2d2: Conv2d
        let conv2d3: Conv2d
        let convOut: Linear
        let posEmb: MLXArray
        let layers: [EncoderLayer]
        let lnPost: LayerNorm
        let proj1: Linear
        let proj2: Linear
        let chunkSize: Int
        let nWindowInfer: Int
        let dModel: Int

        private static func lengthAfterConv(_ inputLength: Int) -> Int {
            (0..<3).reduce(inputLength) { length, _ in (length + 1) / 2 }
        }

        /// Zero-sync audio encoder: runs Conv2d -> 24-layer fused-QKV ViT -> projection
        /// in one unbroken Metal graph with ZERO intermediate CPU/GPU sync barriers.
        func encode(_ melSpec: MLXArray) -> MLXArray {
            let totalFrames = melSpec.dim(0)
            var windows = [MLXArray]()
            var startFrame = 0
            while startFrame < totalFrames {
                let endFrame = min(startFrame + nWindowInfer, totalFrames)
                windows.append(encodeWindow(melSpec[startFrame..<endFrame]))
                startFrame = endFrame
            }
            return windows.count == 1 ? windows[0] : MLX.concatenated(windows, axis: 0)
        }

        private func encodeWindow(_ melFrames: MLXArray) -> MLXArray {
            let numFrames = melFrames.dim(0)
            let numChunks = (numFrames + chunkSize - 1) / chunkSize
            var paddedChunks = [MLXArray]()
            var chunkLengths = [Int]()
            paddedChunks.reserveCapacity(numChunks)
            chunkLengths.reserveCapacity(numChunks)

            for j in 0..<numChunks {
                let start = j * chunkSize
                let end = min(start + chunkSize, numFrames)
                let clen = end - start
                let transposed = melFrames[start..<end].transposed(1, 0) // [nMels, clen]
                if clen < chunkSize {
                    paddedChunks.append(MLX.padded(transposed, widths: [IntOrPair((0, 0)), IntOrPair((0, chunkSize - clen))]))
                } else {
                    paddedChunks.append(transposed)
                }
                chunkLengths.append(clen)
            }

            var x = MLX.stacked(paddedChunks, axis: 0).expandedDimensions(axis: -1)
            x = gelu(conv2d1(x))
            x = gelu(conv2d2(x))
            x = gelu(conv2d3(x))

            let f = x.dim(1), t = x.dim(2), c = x.dim(3)
            x = x.transposed(0, 2, 3, 1).reshaped(numChunks, t, c * f)
            x = convOut(x) + posEmb[0..<t].expandedDimensions(axis: 0)

            var hiddenParts = [MLXArray]()
            hiddenParts.reserveCapacity(numChunks)
            for i in 0..<numChunks {
                let validLen = Self.lengthAfterConv(chunkLengths[i])
                hiddenParts.append(x[i, 0..<validLen])
            }
            var h = MLX.concatenated(hiddenParts, axis: 0).expandedDimensions(axis: 0) // [1, L, dModel]
            let seqLen = h.dim(1)

            for layer in layers {
                let normed = layer.attnNorm(h)
                let qkvOut = layer.qkv(normed)
                let q = qkvOut[.ellipsis, 0..<dModel]
                    .reshaped(1, seqLen, layer.numHeads, layer.headDim).transposed(0, 2, 1, 3)
                let k = qkvOut[.ellipsis, dModel..<(2 * dModel)]
                    .reshaped(1, seqLen, layer.numHeads, layer.headDim).transposed(0, 2, 1, 3)
                let v = qkvOut[.ellipsis, (2 * dModel)...]
                    .reshaped(1, seqLen, layer.numHeads, layer.headDim).transposed(0, 2, 1, 3)
                let attn = MLXFast.scaledDotProductAttention(
                    queries: q, keys: k, values: v, scale: layer.scale, mask: .none
                ).transposed(0, 2, 1, 3).reshaped(1, seqLen, dModel)
                h = h + layer.outProj(attn)
                h = h + layer.fc2(gelu(layer.fc1(layer.finalNorm(h))))
            }

            let flat = h.squeezed(axis: 0)
            return proj2(gelu(proj1(lnPost(flat))))
        }
    }

    private let audioTower: Qwen3ASRAudioEncoder
    private let fusedEncoder: FusedAudioEncoder?
    private let embedTokens: Embedding
    private let lmHead: Linear?
    private let finalNormW: MLXArray
    private let eps: Float
    private let addRMSNorm: @Sendable (MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray)
    private let layers: [Layer]
    private let nWindowInfer: Int

    // Precomputed static DSP & prompt tensors (evaluated once at load time).
    private let hannWindow: MLXArray
    private let melFilterbank: MLXArray
    private let prefixEmbeds: MLXArray
    private let suffixEmbeds: MLXArray

    init?(wrapping model: Qwen3ASRModel, prefixTokens: [Int32], suffixTokens: [Int32]) {
        guard let tower = FusedOps.childModule(model, key: "audio_tower") as? Qwen3ASRAudioEncoder,
              let textModel = FusedOps.childModule(model, key: "model") as? Qwen3ASRTextModel,
              let embed = FusedOps.childModule(textModel, key: "embed_tokens") as? Embedding,
              let finalNorm = FusedOps.childModule(textModel, key: "norm") as? RMSNorm,
              let rawLayers = FusedOps.childArray(textModel, key: "layers"),
              !rawLayers.isEmpty else { return nil }

        let head = FusedOps.childModule(model, key: "lm_head") as? Linear
        let textCfg = model.config.textConfig
        let epsVal = finalNorm.eps
        var built = [Layer]()
        built.reserveCapacity(rawLayers.count)
        var replaced = [Linear]()

        for blk in rawLayers {
            guard let inNorm = FusedOps.childModule(blk, key: "input_layernorm") as? RMSNorm,
                  let postNorm = FusedOps.childModule(blk, key: "post_attention_layernorm") as? RMSNorm,
                  let attn = FusedOps.childModule(blk, key: "self_attn"),
                  let mlp = FusedOps.childModule(blk, key: "mlp"),
                  let wq = FusedOps.childModule(attn, key: "q_proj") as? Linear,
                  let wk = FusedOps.childModule(attn, key: "k_proj") as? Linear,
                  let wv = FusedOps.childModule(attn, key: "v_proj") as? Linear,
                  let wo = FusedOps.childModule(attn, key: "o_proj") as? Linear,
                  let qNorm = FusedOps.childModule(attn, key: "q_norm") as? RMSNorm,
                  let kNorm = FusedOps.childModule(attn, key: "k_norm") as? RMSNorm,
                  let rope = FusedOps.childModule(attn, key: "rope") as? RoPE,
                  let gate = FusedOps.childModule(mlp, key: "gate_proj") as? Linear,
                  let up = FusedOps.childModule(mlp, key: "up_proj") as? Linear,
                  let down = FusedOps.childModule(mlp, key: "down_proj") as? Linear,
                  let gateUp = FusedOps.fuse([gate, up]) else {
                return nil
            }
            guard abs(inNorm.eps - epsVal) < 1e-12
                    && abs(postNorm.eps - epsVal) < 1e-12
                    && abs(qNorm.eps - epsVal) < 1e-12
                    && abs(kNorm.eps - epsVal) < 1e-12 else { return nil }

            let qDim = textCfg.numAttentionHeads * textCfg.headDim
            let kDim = textCfg.numKeyValueHeads * textCfg.headDim
            guard wq.shape.0 == qDim && wk.shape.0 == kDim else { return nil }

            let qkv: QKVProjection
            if let fusedAll = FusedOps.fuse([wq, wk, wv]) {
                qkv = .fusedQKV(fusedAll, qDim: qDim, kDim: kDim)
                replaced.append(contentsOf: [wq, wk, wv])
            } else if let fusedQK = FusedOps.fuse([wq, wk]) {
                qkv = .fusedQKAndV(qk: fusedQK, v: wv, qDim: qDim)
                replaced.append(contentsOf: [wq, wk])
            } else {
                qkv = .separate(q: wq, k: wk, v: wv)
            }
            replaced.append(contentsOf: [gate, up])

            built.append(Layer(
                inputNormW: inNorm.weight,
                postNormW: postNorm.weight,
                qkv: qkv,
                wo: wo,
                qNormW: qNorm.weight,
                kNormW: kNorm.weight,
                rope: rope,
                numHeads: textCfg.numAttentionHeads,
                numKvHeads: textCfg.numKeyValueHeads,
                headDim: textCfg.headDim,
                scale: pow(Float(textCfg.headDim), -0.5),
                gateUp: gateUp,
                down: down
            ))
        }

        // Try building fused zero-sync AudioEncoder (fuses QKV across all 18-24 ViT layers & drops 2 eval syncs).
        var builtEncoder: FusedAudioEncoder?
        var encoderReplaced = [Linear]()
        let audioCfg = model.config.audioConfig
        if let c1 = FusedOps.childModule(tower, key: "conv2d1") as? Conv2d,
           let c2 = FusedOps.childModule(tower, key: "conv2d2") as? Conv2d,
           let c3 = FusedOps.childModule(tower, key: "conv2d3") as? Conv2d,
           let cOut = FusedOps.childModule(tower, key: "conv_out") as? Linear,
           let rawEncLayers = FusedOps.childArray(tower, key: "layers"),
           let lnPost = FusedOps.childModule(tower, key: "ln_post") as? LayerNorm,
           let p1 = FusedOps.childModule(tower, key: "proj1") as? Linear,
           let p2 = FusedOps.childModule(tower, key: "proj2") as? Linear,
           !rawEncLayers.isEmpty,
           audioCfg.dModel % audioCfg.encoderAttentionHeads == 0 {
            let eHeads = audioCfg.encoderAttentionHeads
            let eHeadDim = audioCfg.dModel / eHeads
            let eScale = pow(Float(eHeadDim), -0.5)
            var eLayers = [EncoderLayer]()
            eLayers.reserveCapacity(rawEncLayers.count)
            var ok = true
            for eBlk in rawEncLayers {
                guard let aNorm = FusedOps.childModule(eBlk, key: "self_attn_layer_norm") as? LayerNorm,
                      let fNorm = FusedOps.childModule(eBlk, key: "final_layer_norm") as? LayerNorm,
                      let eAttn = FusedOps.childModule(eBlk, key: "self_attn"),
                      let eq = FusedOps.childModule(eAttn, key: "q_proj") as? Linear,
                      let ek = FusedOps.childModule(eAttn, key: "k_proj") as? Linear,
                      let ev = FusedOps.childModule(eAttn, key: "v_proj") as? Linear,
                      let eo = FusedOps.childModule(eAttn, key: "out_proj") as? Linear,
                      let fc1 = FusedOps.childModule(eBlk, key: "fc1") as? Linear,
                      let fc2 = FusedOps.childModule(eBlk, key: "fc2") as? Linear,
                      eq.shape.0 == audioCfg.dModel, ek.shape.0 == audioCfg.dModel, ev.shape.0 == audioCfg.dModel,
                      let qkv = FusedOps.fuse([eq, ek, ev]) else {
                    ok = false
                    break
                }
                encoderReplaced.append(contentsOf: [eq, ek, ev])
                eLayers.append(EncoderLayer(
                    attnNorm: aNorm, qkv: qkv, outProj: eo, finalNorm: fNorm,
                    fc1: fc1, fc2: fc2, numHeads: eHeads, headDim: eHeadDim, scale: eScale
                ))
            }
            if ok {
                let halfC = audioCfg.dModel / 2
                let logInc = log(Float(10_000.0)) / Float(halfC - 1)
                let invT = MLX.exp(-logInc * MLXArray(0..<halfC).asType(.float32))
                let pos = MLXArray(0..<audioCfg.maxSourcePositions).asType(.float32).reshaped(-1, 1)
                let scaled = pos * invT.reshaped(1, -1)
                let pe = MLX.concatenated([MLX.sin(scaled), MLX.cos(scaled)], axis: 1)
                eval(pe)
                builtEncoder = FusedAudioEncoder(
                    conv2d1: c1, conv2d2: c2, conv2d3: c3, convOut: cOut, posEmb: pe,
                    layers: eLayers, lnPost: lnPost, proj1: p1, proj2: p2,
                    chunkSize: audioCfg.nWindow * 2, nWindowInfer: audioCfg.nWindowInfer, dModel: audioCfg.dModel
                )
            }
        }

        let hann = MLXAudioCore.hanningWindow(size: 400, periodic: true)
        let filters = MLXAudioCore.melFilters(
            sampleRate: 16_000,
            nFft: 400,
            nMels: model.config.audioConfig.numMelBins,
            norm: "slaney",
            melScale: .slaney
        )
        let pEmb = embed(MLXArray(prefixTokens).expandedDimensions(axis: 0))
        let sEmb = embed(MLXArray(suffixTokens).expandedDimensions(axis: 0))
        eval(hann, filters, pEmb, sEmb)

        // All layers & precomputed buffers succeeded: release replaced unfused weights.
        FusedOps.releaseReplaced(replaced)
        if builtEncoder != nil { FusedOps.releaseReplaced(encoderReplaced) }
        Memory.clearCache()

        self.audioTower = tower
        self.fusedEncoder = builtEncoder
        self.embedTokens = embed
        self.lmHead = head
        self.finalNormW = finalNorm.weight
        self.eps = epsVal
        self.addRMSNorm = FusedOps.makeAddRMSNorm(eps: epsVal)
        self.layers = built
        self.nWindowInfer = model.config.audioConfig.nWindowInfer
        self.hannWindow = hann
        self.melFilterbank = filters
        self.prefixEmbeds = pEmb
        self.suffixEmbeds = sEmb
    }

    /// Computes exact Whisper-style Slaney log-Mel spectrogram using cached window/filters and zero intermediate syncs.
    func computeMel(_ audio: MLXArray) -> MLXArray {
        let freqs = MLXAudioCore.stft(audio: audio, window: hannWindow, nFft: 400, hopLength: 160)
        let numFrames = freqs.dim(0)
        let kept = numFrames > 1 ? freqs[0..<(numFrames - 1)] : freqs
        let magnitudes = MLX.abs(kept).square()
        let mel = MLX.matmul(magnitudes, melFilterbank)
        return FusedOps.whisperLogMel(mel)
    }

    private func backbone(inputsEmbeds: MLXArray, cache: [any MLXAudioCore.KVCache]) -> MLXArray {
        var h = inputsEmbeds
        let b = h.dim(0)
        let l = h.dim(1)
        let mask = MLXAudioCore.createAttentionMask(h: h, cache: cache.first)
        var normed = MLXFast.rmsNorm(h, weight: layers[0].inputNormW, eps: eps)

        for i in 0..<layers.count {
            let layer = layers[i]
            let layerCache = cache[i]

            var q: MLXArray
            var k: MLXArray
            var v: MLXArray
            switch layer.qkv {
            case .fusedQKV(let proj, let qDim, let kDim):
                let qkv = proj(normed)
                q = qkv[.ellipsis, 0..<qDim]
                k = qkv[.ellipsis, qDim..<(qDim + kDim)]
                v = qkv[.ellipsis, (qDim + kDim)...]
            case .fusedQKAndV(let qkProj, let vProj, let qDim):
                let qk = qkProj(normed)
                q = qk[.ellipsis, 0..<qDim]
                k = qk[.ellipsis, qDim...]
                v = vProj(normed)
            case .separate(let wq, let wk, let wv):
                q = wq(normed)
                k = wk(normed)
                v = wv(normed)
            }

            // Match Qwen3ASRTextAttention exact order: reshape -> Q/K RMSNorm -> transpose -> RoPE.
            q = MLXFast.rmsNorm(q.reshaped(b, l, layer.numHeads, layer.headDim), weight: layer.qNormW, eps: eps)
                .transposed(0, 2, 1, 3)
            k = MLXFast.rmsNorm(k.reshaped(b, l, layer.numKvHeads, layer.headDim), weight: layer.kNormW, eps: eps)
                .transposed(0, 2, 1, 3)
            v = v.reshaped(b, l, layer.numKvHeads, layer.headDim).transposed(0, 2, 1, 3)

            let offset = layerCache.offset
            q = layer.rope(q, offset: offset)
            k = layer.rope(k, offset: offset)

            let attnOut = MLXAudioCore.attentionWithCacheUpdate(
                queries: q,
                keys: k,
                values: v,
                cache: layerCache,
                scale: layer.scale,
                mask: mask
            ).transposed(0, 2, 1, 3).reshaped(b, l, -1)

            let rAttn = layer.wo(attnOut)
            let (hAfterAttn, postNormed) = addRMSNorm(h, rAttn, layer.postNormW)
            let gateUpOut = layer.gateUp(postNormed)
            let half = gateUpOut.dim(-1) / 2
            let mlpOut = layer.down(FusedOps.swiglu(gateUpOut[.ellipsis, 0..<half], gateUpOut[.ellipsis, half...]))

            if i + 1 < layers.count {
                let (hNext, nextNormed) = addRMSNorm(hAfterAttn, mlpOut, layers[i + 1].inputNormW)
                h = hNext
                normed = nextNormed
            } else {
                let (hFinal, finalNormed) = addRMSNorm(hAfterAttn, mlpOut, finalNormW)
                h = hFinal
                normed = finalNormed
            }
        }
        return normed
    }

    private func projectLastToken(_ hidden: MLXArray) -> MLXArray {
        let last = hidden.dim(1) == 1 ? hidden : hidden[0..., (hidden.dim(1) - 1)..., 0...]
        let logits: MLXArray
        if let lmHead {
            logits = lmHead(last)
        } else {
            logits = embedTokens.asLinear(last)
        }
        return logits[0..., -1, 0...].argMax(axis: -1)
    }

    /// Encodes padded 16 kHz audio, splices pre-embedded prompt tensors directly on GPU (0 syncs),
    /// prefills decoder KV cache, and projects ONLY the final token -> greedy first token `[1]`.
    func prefillAudioAndFirstToken(_ paddedAudio: MLXArray, cache: [any MLXAudioCore.KVCache]) -> MLXArray {
        let melSpec = computeMel(paddedAudio) // [numFrames, nMels]
        let audioFeatures: MLXArray
        if let fusedEncoder {
            audioFeatures = fusedEncoder.encode(melSpec)
        } else if melSpec.dim(0) <= nWindowInfer {
            audioFeatures = audioTower.encodeSingleWindow(melSpec)
        } else {
            let inputFeatures = melSpec.transposed(1, 0).expandedDimensions(axis: 0)
            audioFeatures = audioTower(inputFeatures, featureAttentionMask: nil)
        }
        let alignedAudio = audioFeatures.asType(prefixEmbeds.dtype).expandedDimensions(axis: 0)
        let inputsEmbeds = MLX.concatenated([prefixEmbeds, alignedAudio, suffixEmbeds], axis: 1)
        let hidden = backbone(inputsEmbeds: inputsEmbeds, cache: cache)
        return projectLastToken(hidden)
    }

    /// Single-token fused autoregressive decode step -> greedy next token `[1]`.
    func decodeNextToken(_ tokenArr: MLXArray, cache: [any MLXAudioCore.KVCache]) -> MLXArray {
        let embeds = embedTokens(tokenArr.reshaped(1, 1))
        let hidden = backbone(inputsEmbeds: embeds, cache: cache)
        return projectLastToken(hidden)
    }
}
