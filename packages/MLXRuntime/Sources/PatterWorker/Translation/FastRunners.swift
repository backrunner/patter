import CryptoKit
import Foundation
import MLX
import MLXAudioCore
import MLXAudioSTT
import MLXFast
import MLXLLM
import MLXLMCommon
import MLXNN
import Tokenizers

// MARK: - Shared Fused Operator Helpers

enum FusedOps {
    /// Fused SwiGLU kernel: `silu(gate) * up` in one shapeless compiled Metal kernel.
    static let swiglu: @Sendable (MLXArray, MLXArray) -> MLXArray = MLX.compile(shapeless: true) { gate, up in
        (gate * MLX.sigmoid(gate)) * up
    }

    @inline(__always)
    static func gateUpSwiglu(_ gateUpOut: MLXArray) -> MLXArray {
        if let fused = FusedMetalKernels.gateUpSwiGLU(gateUpOut) {
            return fused
        }
        let half = gateUpOut.dim(-1) / 2
        return swiglu(gateUpOut[.ellipsis, 0..<half], gateUpOut[.ellipsis, half...])
    }

    static let geglu: @Sendable (MLXArray, MLXArray) -> MLXArray = MLX.compile(shapeless: true) { gate, up in
        geluApproximate(gate) * up
    }

    @inline(__always)
    static func gateUpGeglu(_ gateUpOut: MLXArray) -> MLXArray {
        if let fused = FusedMetalKernels.gateUpGeGLU(gateUpOut) {
            return fused
        }
        let half = gateUpOut.dim(-1) / 2
        return geglu(gateUpOut[.ellipsis, 0..<half], gateUpOut[.ellipsis, half...])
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

    static func makeAddLayerNorm(eps: Float) -> @Sendable (MLXArray, MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray) {
        MLX.compile(shapeless: true) { residual, delta, weight, bias in
            let sum = residual + delta
            return (sum, MLXFast.layerNorm(sum, weight: weight, bias: bias, eps: eps))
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
        var pending = [MLXArray]()
        guard let fused = fuseDeferred(layers, pendingEval: &pending) else { return nil }
        if !pending.isEmpty { eval(pending) }
        return fused
    }

    /// Constructs a fused `Linear` / `QuantizedLinear` lazily without committing an immediate
    /// Metal command buffer, allowing callers to batch `eval` across multi-layer chunks.
    static func fuseDeferred(_ layers: [Linear], pendingEval: inout [MLXArray]) -> Linear? {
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
            pendingEval.append(weight)
            pendingEval.append(scales)
            if let biases { pendingEval.append(biases) }
            if let bias { pendingEval.append(bias) }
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
            pendingEval.append(weight)
            if let bias { pendingEval.append(bias) }
            return Linear(weight: weight, bias: bias)
        }
    }

    /// Fuses `[wq, wk, wv]` even when some projections carry an additive bias (`wq, wv`) and others do not (`wk`),
    /// synthesizing a zero bias vector for the bias-free rows (works for both `Linear` and `QuantizedLinear`).
    static func fuseAligningBiases(_ layers: [Linear]) -> Linear? {
        var pending = [MLXArray]()
        guard let fused = fuseAligningBiasesDeferred(layers, pendingEval: &pending) else { return nil }
        if !pending.isEmpty { eval(pending) }
        return fused
    }

    static func fuseAligningBiasesDeferred(_ layers: [Linear], pendingEval: inout [MLXArray]) -> Linear? {
        if let direct = fuseDeferred(layers, pendingEval: &pendingEval) { return direct }
        guard layers.count >= 2,
              let sampleBias = layers.compactMap(\.bias).first else {
            return nil
        }
        let biasDType = sampleBias.dtype
        if let q0 = layers[0] as? QuantizedLinear {
            let qs = layers.compactMap { $0 as? QuantizedLinear }
            guard qs.count == layers.count else { return nil }
            for q in qs.dropFirst() {
                guard q.groupSize == q0.groupSize
                    && q.bits == q0.bits
                    && q.mode == q0.mode
                    && (q.biases == nil) == (q0.biases == nil)
                    && q.globalScale == nil
                    && q0.globalScale == nil else {
                    return nil
                }
            }
            let aligned: [Linear] = qs.map { q in
                if q.bias != nil { return q }
                let zeroB = MLXArray.zeros([q.shape.0], dtype: biasDType)
                return QuantizedLinear(
                    weight: q.weight,
                    bias: zeroB,
                    scales: q.scales,
                    biases: q.biases,
                    groupSize: q.groupSize,
                    bits: q.bits,
                    mode: q.mode,
                    globalScale: nil
                )
            }
            return fuseDeferred(aligned, pendingEval: &pendingEval)
        } else {
            guard layers.allSatisfy({ !($0 is QuantizedLinear) }) else { return nil }
            let aligned: [Linear] = layers.map { l in
                if l.bias != nil { return l }
                let zeroB = MLXArray.zeros([l.weight.dim(0)], dtype: biasDType)
                return Linear(weight: l.weight, bias: zeroB)
            }
            return fuseDeferred(aligned, pendingEval: &pendingEval)
        }
    }

    /// Evaluates deferred fused tensors and releases replaced unfused buffers in bounded 8-layer chunks.
    /// Cuts cold-start Metal command buffer barriers from 128–340 down to 4 while reducing transient peak RAM by 4x.
    static func materializeAndReleaseChunks(
        _ chunks: [(tensors: [MLXArray], replaced: [Linear])],
        groupSize: Int = 8
    ) {
        let step = max(1, groupSize)
        var start = 0
        while start < chunks.count {
            let end = min(start + step, chunks.count)
            var batchEval = [MLXArray]()
            var batchReplaced = [Linear]()
            for idx in start..<end {
                batchEval.append(contentsOf: chunks[idx].tensors)
                batchReplaced.append(contentsOf: chunks[idx].replaced)
            }
            if !batchEval.isEmpty {
                eval(batchEval)
            }
            if !batchReplaced.isEmpty {
                releaseReplaced(batchReplaced)
            }
            start = end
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
    var numQueryHeads: Int { get }
    /// Populates KV cache for a static prompt prefix WITHOUT running the large vocab `lm_head`.
    func prefillOnly(_ tokens: MLXArray, cache: [any MLXLMCommon.KVCache])
    /// Prefills suffix tokens and projects ONLY the final token through `lm_head` -> greedy token `[1]`.
    func prefillAndFirstToken(_ tokens: MLXArray, cache: [any MLXLMCommon.KVCache]) -> MLXArray
    /// Prefills `[promptDelta | specTokens]` in one parallel pass and projects the last `specCount + 1`
    /// positions through `lm_head` -> greedy tokens `[specCount + 1]` for 100%-lossless self-speculative verification.
    func prefillAndSpeculate(_ tokens: MLXArray, specCount: Int, cache: [any MLXLMCommon.KVCache]) -> MLXArray
    /// Single-token compiled autoregressive decode step -> greedy next token `[1]`.
    func decodeNextToken(_ tokenArr: MLXArray, cache: [any MLXLMCommon.KVCache]) -> MLXArray
    /// Batched prefill over left-padded suffix tokens `[B, L]` with shared prefix KV -> greedy tokens `[B]`.
    func prefillAndFirstTokensBatch(
        _ paddedTokens: MLXArray,
        cache: [any MLXLMCommon.KVCache],
        ropeOffset: MLXArray,
        mask: MLXArray
    ) -> MLXArray
    /// Batched single-token decode step `[B]` with per-row RoPE offsets `[B]` and optional padding mask -> greedy tokens `[B]`.
    func decodeNextTokensBatch(
        _ tokens: MLXArray,
        cache: [any MLXLMCommon.KVCache],
        ropeOffset: MLXArray,
        mask: MLXArray?
    ) -> MLXArray
}

enum FastTextRunnerFactory {
    static func make(wrapping model: any MLXLMCommon.LanguageModel) -> (any FastTextTranslationRunner)? {
        if let hunyuan = FastHunyuanRunner(wrapping: model) { return hunyuan }
        if let qwen3 = FastQwen3TextRunner(wrapping: model) { return qwen3 }
        if let standard = FastStandardTransformerRunner(wrapping: model) { return standard }
        if let gemma3 = FastGemma3TextRunner(wrapping: model) { return gemma3 }
        return nil
    }
}

private enum SharedQKVProjection: @unchecked Sendable {
    case fusedQKV(Linear, qDim: Int, kDim: Int)
    case fusedQKAndV(qk: Linear, v: Linear, qDim: Int)
    case separate(q: Linear, k: Linear, v: Linear)

    @inline(__always)
    func projectFused(_ x: MLXArray) -> MLXArray? {
        if case .fusedQKV(let proj, _, _) = self {
            return proj(x)
        }
        return nil
    }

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

/// Extracts `(base, scale, traditional)` from a standard full-headDim `MLXNN.RoPE`
/// and precomputes its `[headDim/2]` float32 inverse frequency vector (deduplicated via `cache`).
private func extractRoPEInvFreqAndStyle(
    from rope: Any,
    headDim: Int,
    cache: inout [String: MLXArray]
) -> (invFreq: MLXArray, traditional: Bool)? {
    guard rope is MLXNN.RoPE, headDim == 64 || headDim == 128 || headDim == 256 else { return nil }
    var dims: Int?
    var traditional: Bool?
    var base: Float?
    var scale: Float?
    for child in Mirror(reflecting: rope).children {
        switch child.label {
        case "dimensions": dims = child.value as? Int
        case "traditional": traditional = child.value as? Bool
        case "base": base = child.value as? Float
        case "scale": scale = child.value as? Float
        default: break
        }
    }
    guard dims == headDim, let traditional, let base, let scale else { return nil }
    let key = "\(headDim)|\(base.bitPattern)|\(scale.bitPattern)"
    if let existing = cache[key] {
        return (existing, traditional)
    }
    let built = FusedMetalKernels.makeInvFreq(headDim: headDim, base: base, scale: scale)
    cache[key] = built
    return (built, traditional)
}

/// Extracts `(base, scale)` from a standard non-traditional full-headDim `MLXNN.RoPE`
/// and precomputes its `[headDim/2]` float32 inverse frequency vector for `FusedMetalKernels.qkNormRoPE`.
private func extractStandardRoPEInvFreq(from rope: Any, headDim: Int) -> MLXArray? {
    var cache = [String: MLXArray]()
    guard let info = extractRoPEInvFreqAndStyle(from: rope, headDim: headDim, cache: &cache), !info.traditional else {
        return nil
    }
    return info.invFreq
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
    private let sharedRopeInvFreq: MLXArray?
    private let addRMSNorm: @Sendable (MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray)
    private let layers: [Layer]

    var layerCount: Int { layers.count }
    var numQueryHeads: Int { layers.first?.numHeads ?? 0 }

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
        var fusionChunks = [(tensors: [MLXArray], replaced: [Linear])]()
        fusionChunks.reserveCapacity(rawLayers.count)

        for (i, blk) in rawLayers.enumerated() {
            var layerEval = [MLXArray]()
            var layerReplaced = [Linear]()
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
                  let gateUp = FusedOps.fuseDeferred([gate, up], pendingEval: &layerEval) else {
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
            if let fusedAll = FusedOps.fuseDeferred([wq, wk, wv], pendingEval: &layerEval) {
                qkv = .fusedQKV(fusedAll, qDim: qDim, kDim: kDim)
                layerReplaced.append(contentsOf: [wq, wk, wv])
            } else if let fusedQK = FusedOps.fuseDeferred([wq, wk], pendingEval: &layerEval) {
                qkv = .fusedQKAndV(qk: fusedQK, v: wv, qDim: qDim)
                layerReplaced.append(contentsOf: [wq, wk])
            } else {
                qkv = .separate(q: wq, k: wk, v: wv)
            }
            layerReplaced.append(contentsOf: [gate, up])
            fusionChunks.append((tensors: layerEval, replaced: layerReplaced))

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
        let extractedInvFreq: MLXArray?
        if let extractedFreqs, extractedFreqs.size == built[0].headDim / 2 {
            eval(extractedFreqs)
            extractedInvFreq = FusedMetalKernels.invFreq(fromRoPEPeriods: extractedFreqs)
        } else {
            extractedInvFreq = nil
        }

        // All layers validated: materialize fused weights and release originals in 8-layer chunks.
        FusedOps.materializeAndReleaseChunks(fusionChunks)
        Memory.clearCache()

        self.embedTokens = embed
        self.lmHead = head
        self.finalNormW = finalNorm.weight
        self.eps = epsVal
        self.sharedRopeFreqs = extractedFreqs
        self.sharedRopeInvFreq = extractedInvFreq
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

            let offset: MLXLMCommon.RoPEOffset
            if let scalar = sharedScalarOffset {
                offset = .scalar(scalar)
            } else {
                offset = explicitRoPEOffset ?? layerCache.ropeOffset
            }

            var q: MLXArray
            var k: MLXArray
            let v: MLXArray

            if let invFreq = sharedRopeInvFreq,
               let fusedQKV = layer.qkv.projectFused(normed),
               let split: (MLXArray, MLXArray, MLXArray) = {
                   switch offset {
                   case .scalar(let s) where b == 1:
                       return FusedMetalKernels.qkvSplitNormRoPE(
                           fusedQKV,
                           qWeight: layer.queryNormW,
                           kWeight: layer.keyNormW,
                           invFreq: invFreq,
                           offset: s,
                           eps: eps,
                           numHeads: layer.numHeads,
                           numKvHeads: layer.numKvHeads,
                           headDim: layer.headDim,
                           normFirst: false
                       )
                   case .batch(let arr):
                       return FusedMetalKernels.qkvSplitNormRoPE(
                           fusedQKV,
                           qWeight: layer.queryNormW,
                           kWeight: layer.keyNormW,
                           invFreq: invFreq,
                           batchOffsets: arr,
                           eps: eps,
                           numHeads: layer.numHeads,
                           numKvHeads: layer.numKvHeads,
                           headDim: layer.headDim,
                           normFirst: false
                       )
                   default:
                       return nil
                   }
               }() {
                (q, k, v) = split
            } else {
                let (qRaw, kRaw, vRaw) = layer.qkv.project(normed)
                if l == 1 {
                    q = qRaw.reshaped(b, layer.numHeads, 1, layer.headDim)
                    k = kRaw.reshaped(b, layer.numKvHeads, 1, layer.headDim)
                    v = vRaw.reshaped(b, layer.numKvHeads, 1, layer.headDim)
                } else {
                    q = qRaw.reshaped(b, l, layer.numHeads, layer.headDim).transposed(0, 2, 1, 3)
                    k = kRaw.reshaped(b, l, layer.numKvHeads, layer.headDim).transposed(0, 2, 1, 3)
                    v = vRaw.reshaped(b, l, layer.numKvHeads, layer.headDim).transposed(0, 2, 1, 3)
                }
                if let qW = layer.queryNormW, let kW = layer.keyNormW, let invFreq = sharedRopeInvFreq {
                    switch offset {
                    case .scalar(let s) where b == 1:
                        if let fq = FusedMetalKernels.qkNormRoPE(q, weight: qW, invFreq: invFreq, offset: s, eps: eps, normFirst: false),
                           let fk = FusedMetalKernels.qkNormRoPE(k, weight: kW, invFreq: invFreq, offset: s, eps: eps, normFirst: false) {
                            q = fq
                            k = fk
                        } else {
                            q = MLXFast.rmsNorm(applyRoPE(q, layer: layer, offset: offset), weight: qW, eps: eps)
                            k = MLXFast.rmsNorm(applyRoPE(k, layer: layer, offset: offset), weight: kW, eps: eps)
                        }
                    case .batch(let arr):
                        if let fq = FusedMetalKernels.qkNormRoPE(q, weight: qW, invFreq: invFreq, batchOffsets: arr, eps: eps, normFirst: false),
                           let fk = FusedMetalKernels.qkNormRoPE(k, weight: kW, invFreq: invFreq, batchOffsets: arr, eps: eps, normFirst: false) {
                            q = fq
                            k = fk
                        } else {
                            q = MLXFast.rmsNorm(applyRoPE(q, layer: layer, offset: offset), weight: qW, eps: eps)
                            k = MLXFast.rmsNorm(applyRoPE(k, layer: layer, offset: offset), weight: kW, eps: eps)
                        }
                    default:
                        q = MLXFast.rmsNorm(applyRoPE(q, layer: layer, offset: offset), weight: qW, eps: eps)
                        k = MLXFast.rmsNorm(applyRoPE(k, layer: layer, offset: offset), weight: kW, eps: eps)
                    }
                } else {
                    q = applyRoPE(q, layer: layer, offset: offset)
                    k = applyRoPE(k, layer: layer, offset: offset)
                    if let qW = layer.queryNormW, let kW = layer.keyNormW {
                        q = MLXFast.rmsNorm(q, weight: qW, eps: eps)
                        k = MLXFast.rmsNorm(k, weight: kW, eps: eps)
                    }
                }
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

    private func projectLastTokens(_ hidden: MLXArray, count: Int) -> MLXArray {
        let l = hidden.dim(1)
        let k = min(l, max(1, count))
        let tail = k == l ? hidden : hidden[0..., (l - k)..., 0...]
        let logits: MLXArray
        if let lmHead {
            logits = lmHead(tail)
        } else {
            logits = embedTokens.asLinear(tail)
        }
        return logits[0, 0..., 0...].argMax(axis: -1).asType(.int32)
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

    /// Prefills `[promptDelta | specTokens]` in one pass and returns greedy predictions `[specCount + 1]`.
    func prefillAndSpeculate(_ tokens: MLXArray, specCount: Int, cache: [any MLXLMCommon.KVCache]) -> MLXArray {
        let hidden = backbone(tokens.expandedDimensions(axis: 0), cache: cache)
        return projectLastTokens(hidden, count: specCount + 1)
    }

    /// Single-token autoregressive decode step -> returns greedy next token `[1]`.
    func decodeNextToken(_ tokenArr: MLXArray, cache: [any MLXLMCommon.KVCache]) -> MLXArray {
        let hidden = backbone(
            tokenArr.reshaped(1, 1),
            cache: cache,
            explicitMask: MLXFast.ScaledDotProductAttentionMaskMode.none
        )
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
        mask: MLXArray?
    ) -> MLXArray {
        let hidden = backbone(
            tokens.reshaped(-1, 1),
            cache: cache,
            explicitRoPEOffset: .batch(ropeOffset),
            explicitMask: mask.map { .array($0) } ?? MLXFast.ScaledDotProductAttentionMaskMode.none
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
    private let sharedRopeInvFreq: MLXArray?
    private let addRMSNorm: @Sendable (MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray)
    private let layers: [Layer]

    var layerCount: Int { layers.count }
    var numQueryHeads: Int { layers.first?.numHeads ?? 0 }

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
        var fusionChunks = [(tensors: [MLXArray], replaced: [Linear])]()
        fusionChunks.reserveCapacity(rawLayers.count)

        for (i, blk) in rawLayers.enumerated() {
            var layerEval = [MLXArray]()
            var layerReplaced = [Linear]()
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
                  let gateUp = FusedOps.fuseDeferred([gate, up], pendingEval: &layerEval) else {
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
            if let fusedAll = FusedOps.fuseDeferred([wq, wk, wv], pendingEval: &layerEval) {
                qkv = .fusedQKV(fusedAll, qDim: qDim, kDim: kDim)
                layerReplaced.append(contentsOf: [wq, wk, wv])
            } else if let fusedQK = FusedOps.fuseDeferred([wq, wk], pendingEval: &layerEval) {
                qkv = .fusedQKAndV(qk: fusedQK, v: wv, qDim: qDim)
                layerReplaced.append(contentsOf: [wq, wk])
            } else {
                qkv = .separate(q: wq, k: wk, v: wv)
            }
            layerReplaced.append(contentsOf: [gate, up])
            fusionChunks.append((tensors: layerEval, replaced: layerReplaced))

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

        let sharedInvFreq = extractStandardRoPEInvFreq(from: built[0].rope, headDim: built[0].headDim)

        FusedOps.materializeAndReleaseChunks(fusionChunks)
        Memory.clearCache()

        self.embedTokens = embed
        self.lmHead = head
        self.finalNormW = finalNorm.weight
        self.eps = epsVal
        self.sharedRopeInvFreq = sharedInvFreq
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
            let offset: MLXLMCommon.RoPEOffset
            if let scalar = sharedScalarOffset {
                offset = .scalar(scalar)
            } else {
                offset = explicitRoPEOffset ?? layerCache.ropeOffset
            }
            var q: MLXArray
            var k: MLXArray
            let v: MLXArray
            if let invFreq = sharedRopeInvFreq,
               let fusedQKV = layer.qkv.projectFused(normed),
               let split: (MLXArray, MLXArray, MLXArray) = {
                   switch offset {
                   case .scalar(let s) where b == 1:
                       return FusedMetalKernels.qkvSplitNormRoPE(
                           fusedQKV,
                           qWeight: layer.qNormW,
                           kWeight: layer.kNormW,
                           invFreq: invFreq,
                           offset: s,
                           eps: eps,
                           numHeads: layer.numHeads,
                           numKvHeads: layer.numKvHeads,
                           headDim: layer.headDim,
                           normFirst: true
                       )
                   case .batch(let arr):
                       return FusedMetalKernels.qkvSplitNormRoPE(
                           fusedQKV,
                           qWeight: layer.qNormW,
                           kWeight: layer.kNormW,
                           invFreq: invFreq,
                           batchOffsets: arr,
                           eps: eps,
                           numHeads: layer.numHeads,
                           numKvHeads: layer.numKvHeads,
                           headDim: layer.headDim,
                           normFirst: true
                       )
                   default:
                       return nil
                   }
               }() {
                (q, k, v) = split
            } else {
                let (qRaw, kRaw, vRaw) = layer.qkv.project(normed)
                let q4: MLXArray
                let k4: MLXArray
                if l == 1 {
                    q4 = qRaw.reshaped(b, layer.numHeads, 1, layer.headDim)
                    k4 = kRaw.reshaped(b, layer.numKvHeads, 1, layer.headDim)
                    v = vRaw.reshaped(b, layer.numKvHeads, 1, layer.headDim)
                } else {
                    q4 = qRaw.reshaped(b, l, layer.numHeads, layer.headDim).transposed(0, 2, 1, 3)
                    k4 = kRaw.reshaped(b, l, layer.numKvHeads, layer.headDim).transposed(0, 2, 1, 3)
                    v = vRaw.reshaped(b, l, layer.numKvHeads, layer.headDim).transposed(0, 2, 1, 3)
                }
                if let invFreq = sharedRopeInvFreq,
                   case .scalar(let s) = offset, b == 1,
                   let fq = FusedMetalKernels.qkNormRoPE(q4, weight: layer.qNormW, invFreq: invFreq, offset: s, eps: eps, normFirst: true),
                   let fk = FusedMetalKernels.qkNormRoPE(k4, weight: layer.kNormW, invFreq: invFreq, offset: s, eps: eps, normFirst: true) {
                    q = fq
                    k = fk
                } else if let invFreq = sharedRopeInvFreq,
                          case .batch(let arr) = offset,
                          let fq = FusedMetalKernels.qkNormRoPE(q4, weight: layer.qNormW, invFreq: invFreq, batchOffsets: arr, eps: eps, normFirst: true),
                          let fk = FusedMetalKernels.qkNormRoPE(k4, weight: layer.kNormW, invFreq: invFreq, batchOffsets: arr, eps: eps, normFirst: true) {
                    q = fq
                    k = fk
                } else {
                    q = applyRotaryPosition(layer.rope, to: MLXFast.rmsNorm(q4, weight: layer.qNormW, eps: eps), offset: offset)
                    k = applyRotaryPosition(layer.rope, to: MLXFast.rmsNorm(k4, weight: layer.kNormW, eps: eps), offset: offset)
                }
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

    private func projectLastTokens(_ hidden: MLXArray, count: Int) -> MLXArray {
        let l = hidden.dim(1)
        let k = min(l, max(1, count))
        let tail = k == l ? hidden : hidden[0..., (l - k)..., 0...]
        let logits: MLXArray
        if let lmHead {
            logits = lmHead(tail)
        } else {
            logits = embedTokens.asLinear(tail)
        }
        return logits[0, 0..., 0...].argMax(axis: -1).asType(.int32)
    }

    func prefillOnly(_ tokens: MLXArray, cache: [any MLXLMCommon.KVCache]) {
        _ = backbone(tokens.expandedDimensions(axis: 0), cache: cache)
    }

    func prefillAndFirstToken(_ tokens: MLXArray, cache: [any MLXLMCommon.KVCache]) -> MLXArray {
        let hidden = backbone(tokens.expandedDimensions(axis: 0), cache: cache)
        return projectLastToken(hidden)
    }

    func prefillAndSpeculate(_ tokens: MLXArray, specCount: Int, cache: [any MLXLMCommon.KVCache]) -> MLXArray {
        let hidden = backbone(tokens.expandedDimensions(axis: 0), cache: cache)
        return projectLastTokens(hidden, count: specCount + 1)
    }

    func decodeNextToken(_ tokenArr: MLXArray, cache: [any MLXLMCommon.KVCache]) -> MLXArray {
        let hidden = backbone(
            tokenArr.reshaped(1, 1),
            cache: cache,
            explicitMask: MLXFast.ScaledDotProductAttentionMaskMode.none
        )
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
        mask: MLXArray?
    ) -> MLXArray {
        let hidden = backbone(
            tokens.reshaped(-1, 1),
            cache: cache,
            explicitRoPEOffset: .batch(ropeOffset),
            explicitMask: mask.map { .array($0) } ?? MLXFast.ScaledDotProductAttentionMaskMode.none
        )
        return projectLastToken(hidden)
    }
}

// MARK: - Fast Fused Llama / Mistral / Qwen2 Runner

/// Zero-extra-RAM fused inference runner for Hub-imported `LlamaModel` (`llama` and `mistral`, e.g.
/// `Seed-X-PPO-7B`, `Tower-Plus`, `Llama-3.2-3B`, `Mistral-Nemo`) and `Qwen2Model` (`Qwen2.5-3B/7B`):
/// - Fuses `q_proj + k_proj + v_proj` (with bias alignment) and `gate_proj + up_proj`, releasing original weights.
/// - Dispatches single-launch `FusedMetalKernels.qkvSplitNormRoPE` (`HAS_NORM = false`, split-half or `traditional: true`)
///   when standard `MLXNN.RoPE` is used, and seamlessly falls back to `applyRotaryPosition` for `Llama3RoPE`.
/// - Supports prefix KV warmup (`prefillOnly`), lossless speculative verification (`prefillAndSpeculate`),
///   zero-transpose `L == 1` decode, and batched multi-item prefill/decode (`Dynamic Active Batch Compaction`).
final class FastStandardTransformerRunner: FastTextTranslationRunner, @unchecked Sendable {
    private struct Layer: @unchecked Sendable {
        let inputNormW: MLXArray
        let postNormW: MLXArray
        let qkv: SharedQKVProjection
        let wo: Linear
        let rope: any MLXLMCommon.RoPELayer
        let ropeInvFreq: MLXArray?
        let ropeTraditional: Bool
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
    var numQueryHeads: Int { layers.first?.numHeads ?? 0 }

    init?(wrapping model: any MLXLMCommon.LanguageModel) {
        let inner: Module
        let kvHeadCounts: [Int]
        if let llama = model as? LlamaModel {
            inner = llama.model
            kvHeadCounts = llama.kvHeads
        } else if let qwen2 = model as? MLXLLM.Qwen2Model {
            inner = qwen2.model
            kvHeadCounts = qwen2.kvHeads
        } else {
            return nil
        }
        guard let rootModule = model as? Module,
              let embed = FusedOps.childModule(inner, key: "embed_tokens") as? Embedding,
              let finalNorm = (FusedOps.childModule(inner, key: "norm") as? RMSNorm)
                  ?? (Mirror(reflecting: inner).children.first(where: { $0.label == "norm" })?.value as? RMSNorm),
              let rawLayers = FusedOps.childArray(inner, key: "layers")
                  ?? (Mirror(reflecting: inner).children.first(where: { $0.label == "layers" })?.value as? [Module]),
              !rawLayers.isEmpty,
              rawLayers.count == kvHeadCounts.count else {
            return nil
        }

        let head = FusedOps.childModule(rootModule, key: "lm_head") as? Linear
        let epsVal = finalNorm.eps
        var built = [Layer]()
        built.reserveCapacity(rawLayers.count)
        var fusionChunks = [(tensors: [MLXArray], replaced: [Linear])]()
        fusionChunks.reserveCapacity(rawLayers.count)
        var ropeFreqCache = [String: MLXArray]()

        for (i, blk) in rawLayers.enumerated() {
            var layerEval = [MLXArray]()
            var layerReplaced = [Linear]()
            guard let inNorm = FusedOps.childModule(blk, key: "input_layernorm") as? RMSNorm,
                  let postNorm = FusedOps.childModule(blk, key: "post_attention_layernorm") as? RMSNorm,
                  let attn = FusedOps.childModule(blk, key: "self_attn"),
                  let mlp = FusedOps.childModule(blk, key: "mlp")
                      ?? (Mirror(reflecting: blk).children.first(where: { $0.label == "mlp" })?.value as? Module),
                  let wq = FusedOps.childModule(attn, key: "q_proj") as? Linear,
                  let wk = FusedOps.childModule(attn, key: "k_proj") as? Linear,
                  let wv = FusedOps.childModule(attn, key: "v_proj") as? Linear,
                  let wo = FusedOps.childModule(attn, key: "o_proj") as? Linear,
                  let rope = (FusedOps.childModule(attn, key: "rope") as? (any MLXLMCommon.RoPELayer))
                      ?? (Mirror(reflecting: attn).children.first(where: { $0.label == "rope" })?.value as? (any MLXLMCommon.RoPELayer)),
                  let gate = FusedOps.childModule(mlp, key: "gate_proj") as? Linear,
                  let up = FusedOps.childModule(mlp, key: "up_proj") as? Linear,
                  let down = FusedOps.childModule(mlp, key: "down_proj") as? Linear,
                  let gateUp = FusedOps.fuseDeferred([gate, up], pendingEval: &layerEval) else {
                return nil
            }
            guard abs(inNorm.eps - epsVal) < 1e-12 && abs(postNorm.eps - epsVal) < 1e-12 else { return nil }

            let kvHeads = kvHeadCounts[i]
            let qDim = wq.shape.0
            let kDim = wk.shape.0
            guard kvHeads > 0, kDim % kvHeads == 0, wv.shape.0 == kDim else { return nil }
            let headDim = kDim / kvHeads
            guard headDim > 0, qDim % headDim == 0 else { return nil }
            let numHeads = qDim / headDim

            let qkv: SharedQKVProjection
            if let fusedAll = FusedOps.fuseAligningBiasesDeferred([wq, wk, wv], pendingEval: &layerEval) {
                qkv = .fusedQKV(fusedAll, qDim: qDim, kDim: kDim)
                layerReplaced.append(contentsOf: [wq, wk, wv])
            } else if let fusedQK = FusedOps.fuseAligningBiasesDeferred([wq, wk], pendingEval: &layerEval) {
                qkv = .fusedQKAndV(qk: fusedQK, v: wv, qDim: qDim)
                layerReplaced.append(contentsOf: [wq, wk])
            } else {
                qkv = .separate(q: wq, k: wk, v: wv)
            }
            layerReplaced.append(contentsOf: [gate, up])
            fusionChunks.append((tensors: layerEval, replaced: layerReplaced))

            let ropeInfo = extractRoPEInvFreqAndStyle(from: rope, headDim: headDim, cache: &ropeFreqCache)
            built.append(Layer(
                inputNormW: inNorm.weight,
                postNormW: postNorm.weight,
                qkv: qkv,
                wo: wo,
                rope: rope,
                ropeInvFreq: ropeInfo?.invFreq,
                ropeTraditional: ropeInfo?.traditional ?? false,
                numHeads: numHeads,
                numKvHeads: kvHeads,
                headDim: headDim,
                scale: pow(Float(headDim), -0.5),
                gateUp: gateUp,
                down: down
            ))
        }

        FusedOps.materializeAndReleaseChunks(fusionChunks)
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

            let offset: MLXLMCommon.RoPEOffset
            if let scalar = sharedScalarOffset {
                offset = .scalar(scalar)
            } else {
                offset = explicitRoPEOffset ?? layerCache.ropeOffset
            }

            let q: MLXArray
            let k: MLXArray
            let v: MLXArray
            if let invFreq = layer.ropeInvFreq,
               let fusedQKV = layer.qkv.projectFused(normed),
               let split: (MLXArray, MLXArray, MLXArray) = {
                   switch offset {
                   case .scalar(let s) where b == 1:
                       return FusedMetalKernels.qkvSplitNormRoPE(
                           fusedQKV,
                           qWeight: nil,
                           kWeight: nil,
                           invFreq: invFreq,
                           offset: s,
                           eps: eps,
                           numHeads: layer.numHeads,
                           numKvHeads: layer.numKvHeads,
                           headDim: layer.headDim,
                           normFirst: true,
                           traditional: layer.ropeTraditional
                       )
                   case .batch(let arr):
                       return FusedMetalKernels.qkvSplitNormRoPE(
                           fusedQKV,
                           qWeight: nil,
                           kWeight: nil,
                           invFreq: invFreq,
                           batchOffsets: arr,
                           eps: eps,
                           numHeads: layer.numHeads,
                           numKvHeads: layer.numKvHeads,
                           headDim: layer.headDim,
                           normFirst: true,
                           traditional: layer.ropeTraditional
                       )
                   default:
                       return nil
                   }
               }() {
                (q, k, v) = split
            } else {
                let (qRaw, kRaw, vRaw) = layer.qkv.project(normed)
                let q4: MLXArray
                let k4: MLXArray
                if l == 1 {
                    q4 = qRaw.reshaped(b, layer.numHeads, 1, layer.headDim)
                    k4 = kRaw.reshaped(b, layer.numKvHeads, 1, layer.headDim)
                    v = vRaw.reshaped(b, layer.numKvHeads, 1, layer.headDim)
                } else {
                    q4 = qRaw.reshaped(b, l, layer.numHeads, layer.headDim).transposed(0, 2, 1, 3)
                    k4 = kRaw.reshaped(b, l, layer.numKvHeads, layer.headDim).transposed(0, 2, 1, 3)
                    v = vRaw.reshaped(b, l, layer.numKvHeads, layer.headDim).transposed(0, 2, 1, 3)
                }
                q = applyRotaryPosition(layer.rope, to: q4, offset: offset)
                k = applyRotaryPosition(layer.rope, to: k4, offset: offset)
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
        let logits = lmHead.map { $0(last) } ?? embedTokens.asLinear(last)
        return logits[0..., -1, 0...].argMax(axis: -1)
    }

    private func projectLastTokens(_ hidden: MLXArray, count: Int) -> MLXArray {
        let l = hidden.dim(1)
        let k = min(l, max(1, count))
        let tail = k == l ? hidden : hidden[0..., (l - k)..., 0...]
        let logits = lmHead.map { $0(tail) } ?? embedTokens.asLinear(tail)
        return logits[0, 0..., 0...].argMax(axis: -1).asType(.int32)
    }

    func prefillOnly(_ tokens: MLXArray, cache: [any MLXLMCommon.KVCache]) {
        _ = backbone(tokens.expandedDimensions(axis: 0), cache: cache)
    }

    func prefillAndFirstToken(_ tokens: MLXArray, cache: [any MLXLMCommon.KVCache]) -> MLXArray {
        projectLastToken(backbone(tokens.expandedDimensions(axis: 0), cache: cache))
    }

    func prefillAndSpeculate(_ tokens: MLXArray, specCount: Int, cache: [any MLXLMCommon.KVCache]) -> MLXArray {
        projectLastTokens(backbone(tokens.expandedDimensions(axis: 0), cache: cache), count: specCount + 1)
    }

    func decodeNextToken(_ tokenArr: MLXArray, cache: [any MLXLMCommon.KVCache]) -> MLXArray {
        projectLastToken(backbone(
            tokenArr.reshaped(1, 1),
            cache: cache,
            explicitMask: MLXFast.ScaledDotProductAttentionMaskMode.none
        ))
    }

    func prefillAndFirstTokensBatch(
        _ paddedTokens: MLXArray,
        cache: [any MLXLMCommon.KVCache],
        ropeOffset: MLXArray,
        mask: MLXArray
    ) -> MLXArray {
        projectLastToken(backbone(
            paddedTokens,
            cache: cache,
            explicitRoPEOffset: .batch(ropeOffset),
            explicitMask: .array(mask)
        ))
    }

    func decodeNextTokensBatch(
        _ tokens: MLXArray,
        cache: [any MLXLMCommon.KVCache],
        ropeOffset: MLXArray,
        mask: MLXArray?
    ) -> MLXArray {
        projectLastToken(backbone(
            tokens.reshaped(-1, 1),
            cache: cache,
            explicitRoPEOffset: .batch(ropeOffset),
            explicitMask: mask.map { .array($0) } ?? MLXFast.ScaledDotProductAttentionMaskMode.none
        ))
    }
}

// MARK: - Fast Fused Gemma 3 / TranslateGemma Runner

/// Zero-extra-RAM fused inference runner for `Gemma3TextModel` (`gemma3_text`, e.g. `TranslateGemma-4B/12B`,
/// `Gemma-3-1B/4B/12B`):
/// 1. Pre-folds `1.0 + weight` across all 6 `Gemma.RMSNorm` tensors per layer + final norm at load time.
/// 2. Fuses `q_proj + k_proj + v_proj` + single-launch `FusedMetalKernels.qkvSplitNormRoPE` (`NORM_FIRST = true`,
///    honoring per-layer local vs global RoPE frequencies!).
/// 3. Fuses `gate_proj + up_proj` + single-launch 4-wide `FusedMetalKernels.gateUpGeGLU` (`geluApproximate(gate) * up`).
/// 4. Compiles 3-way `postNorm + clipResidual + nextPreNorm` into a single Metal kernel (both BF16/FP32 and FP16-clipped).
/// 5. Skips the massive 262k-vocab `lm_head` on prompt prefix warmup and non-terminal prefill tokens.
final class FastGemma3TextRunner: FastTextTranslationRunner, @unchecked Sendable {
    private struct Layer: @unchecked Sendable {
        let inputNormW: MLXArray
        let postAttnNormW: MLXArray
        let preFFNNormW: MLXArray
        let postFFNNormW: MLXArray
        let qkv: SharedQKVProjection
        let wo: Linear
        let qNormW: MLXArray
        let kNormW: MLXArray
        let rope: any MLXLMCommon.RoPELayer
        let ropeInvFreq: MLXArray?
        let ropeTraditional: Bool
        let numHeads: Int
        let numKvHeads: Int
        let headDim: Int
        let scale: Float
        let isSliding: Bool
        let gateUp: Linear
        let down: Linear
    }

    private let embedTokens: Embedding
    private let embedScaleBF16: MLXArray
    private let lmHead: Linear
    private let finalNormW: MLXArray
    private let eps: Float
    private let slidingWindow: Int
    private let slidingWindowPattern: Int
    private let postNormAddPreNorm: @Sendable (MLXArray, MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray)
    private let postNormClipAddPreNormFP16: @Sendable (MLXArray, MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray)
    private let layers: [Layer]

    var layerCount: Int { layers.count }
    var numQueryHeads: Int { layers.first?.numHeads ?? 0 }

    private static func extractGemmaRMSNorm(
        _ mod: Module,
        pendingEval: inout [MLXArray]
    ) -> (foldedWeight: MLXArray, eps: Float)? {
        guard let rawW = extractPrivateMLXArray(mod, named: "weight") else { return nil }
        var eps: Float?
        for child in Mirror(reflecting: mod).children where child.label == "eps" {
            eps = child.value as? Float
        }
        guard let eps else { return nil }
        let folded = 1.0 + rawW
        pendingEval.append(folded)
        return (folded, eps)
    }

    init?(wrapping model: any MLXLMCommon.LanguageModel) {
        guard let gemma3 = model as? Gemma3TextModel else { return nil }
        var rootEval = [MLXArray]()
        let inner = gemma3.model
        guard let embed = FusedOps.childModule(inner, key: "embed_tokens") as? Embedding,
              let finalNormMod = FusedOps.childModule(inner, key: "norm"),
              let (finalW, epsVal) = Self.extractGemmaRMSNorm(finalNormMod, pendingEval: &rootEval),
              let rawLayers = FusedOps.childArray(inner, key: "layers"),
              !rawLayers.isEmpty,
              let head = FusedOps.childModule(gemma3, key: "lm_head") as? Linear else {
            return nil
        }

        var slidingWin: Int?
        var slidingPat: Int?
        for child in Mirror(reflecting: gemma3.config).children {
            switch child.label {
            case "slidingWindow": slidingWin = child.value as? Int
            case "slidingWindowPattern": slidingPat = child.value as? Int
            default: break
            }
        }
        guard let slidingWindow = slidingWin, let slidingWindowPattern = slidingPat,
              slidingWindow > 0, slidingWindowPattern > 0 else {
            return nil
        }

        let scaleBF16 = MLXArray(sqrt(Float(finalW.dim(0))), dtype: .bfloat16)
        rootEval.append(scaleBF16)

        var built = [Layer]()
        built.reserveCapacity(rawLayers.count)
        var fusionChunks = [(tensors: [MLXArray], replaced: [Linear])]()
        fusionChunks.reserveCapacity(rawLayers.count + 1)
        fusionChunks.append((tensors: rootEval, replaced: []))
        var ropeFreqCache = [String: MLXArray]()

        for blk in rawLayers {
            var layerEval = [MLXArray]()
            var layerReplaced = [Linear]()
            guard let inNormMod = FusedOps.childModule(blk, key: "input_layernorm"),
                  let postAttnMod = FusedOps.childModule(blk, key: "post_attention_layernorm"),
                  let preFFNMod = FusedOps.childModule(blk, key: "pre_feedforward_layernorm"),
                  let postFFNMod = FusedOps.childModule(blk, key: "post_feedforward_layernorm"),
                  let (inW, e1) = Self.extractGemmaRMSNorm(inNormMod, pendingEval: &layerEval),
                  let (postAW, e2) = Self.extractGemmaRMSNorm(postAttnMod, pendingEval: &layerEval),
                  let (preFW, e3) = Self.extractGemmaRMSNorm(preFFNMod, pendingEval: &layerEval),
                  let (postFW, e4) = Self.extractGemmaRMSNorm(postFFNMod, pendingEval: &layerEval),
                  abs(e1 - epsVal) < 1e-12, abs(e2 - epsVal) < 1e-12,
                  abs(e3 - epsVal) < 1e-12, abs(e4 - epsVal) < 1e-12,
                  let attn = FusedOps.childModule(blk, key: "self_attn"),
                  let mlp = FusedOps.childModule(blk, key: "mlp"),
                  let wq = FusedOps.childModule(attn, key: "q_proj") as? Linear,
                  let wk = FusedOps.childModule(attn, key: "k_proj") as? Linear,
                  let wv = FusedOps.childModule(attn, key: "v_proj") as? Linear,
                  let wo = FusedOps.childModule(attn, key: "o_proj") as? Linear,
                  let qNormMod = FusedOps.childModule(attn, key: "q_norm"),
                  let kNormMod = FusedOps.childModule(attn, key: "k_norm"),
                  let (qNW, eq) = Self.extractGemmaRMSNorm(qNormMod, pendingEval: &layerEval),
                  let (kNW, ek) = Self.extractGemmaRMSNorm(kNormMod, pendingEval: &layerEval),
                  abs(eq - epsVal) < 1e-12, abs(ek - epsVal) < 1e-12,
                  let rope = FusedOps.childModule(attn, key: "rope") as? (any MLXLMCommon.RoPELayer),
                  let gate = FusedOps.childModule(mlp, key: "gate_proj") as? Linear,
                  let up = FusedOps.childModule(mlp, key: "up_proj") as? Linear,
                  let down = FusedOps.childModule(mlp, key: "down_proj") as? Linear,
                  let gateUp = FusedOps.fuseDeferred([gate, up], pendingEval: &layerEval) else {
                return nil
            }

            var nHeads: Int?
            var nKVHeads: Int?
            var headDim: Int?
            var attnScale: Float?
            var isSliding: Bool?
            for child in Mirror(reflecting: attn).children {
                switch child.label {
                case "nHeads": nHeads = child.value as? Int
                case "nKVHeads": nKVHeads = child.value as? Int
                case "headDim": headDim = child.value as? Int
                case "scale": attnScale = child.value as? Float
                case "isSliding": isSliding = child.value as? Bool
                default: break
                }
            }
            guard let nHeads, let nKVHeads, let headDim, let attnScale, let isSliding else {
                return nil
            }
            let qDim = nHeads * headDim
            let kDim = nKVHeads * headDim
            guard wq.shape.0 == qDim, wk.shape.0 == kDim, wv.shape.0 == kDim else {
                return nil
            }

            let qkv: SharedQKVProjection
            if let fusedAll = FusedOps.fuseAligningBiasesDeferred([wq, wk, wv], pendingEval: &layerEval) {
                qkv = .fusedQKV(fusedAll, qDim: qDim, kDim: kDim)
                layerReplaced.append(contentsOf: [wq, wk, wv])
            } else if let fusedQK = FusedOps.fuseAligningBiasesDeferred([wq, wk], pendingEval: &layerEval) {
                qkv = .fusedQKAndV(qk: fusedQK, v: wv, qDim: qDim)
                layerReplaced.append(contentsOf: [wq, wk])
            } else {
                qkv = .separate(q: wq, k: wk, v: wv)
            }
            layerReplaced.append(contentsOf: [gate, up])
            fusionChunks.append((tensors: layerEval, replaced: layerReplaced))

            let ropeInfo = extractRoPEInvFreqAndStyle(from: rope, headDim: headDim, cache: &ropeFreqCache)
            built.append(Layer(
                inputNormW: inW,
                postAttnNormW: postAW,
                preFFNNormW: preFW,
                postFFNNormW: postFW,
                qkv: qkv,
                wo: wo,
                qNormW: qNW,
                kNormW: kNW,
                rope: rope,
                ropeInvFreq: ropeInfo?.invFreq,
                ropeTraditional: ropeInfo?.traditional ?? false,
                numHeads: nHeads,
                numKvHeads: nKVHeads,
                headDim: headDim,
                scale: attnScale,
                isSliding: isSliding,
                gateUp: gateUp,
                down: down
            ))
        }

        FusedOps.materializeAndReleaseChunks(fusionChunks)
        Memory.clearCache()

        self.embedTokens = embed
        self.embedScaleBF16 = scaleBF16
        self.lmHead = head
        self.finalNormW = finalW
        self.eps = epsVal
        self.slidingWindow = slidingWindow
        self.slidingWindowPattern = slidingWindowPattern
        self.postNormAddPreNorm = MLX.compile(shapeless: true) { residual, delta, postW, nextPreW in
            let sum = residual + MLXFast.rmsNorm(delta, weight: postW, eps: epsVal)
            return (sum, MLXFast.rmsNorm(sum, weight: nextPreW, eps: epsVal))
        }
        self.postNormClipAddPreNormFP16 = MLX.compile(shapeless: true) { residual, delta, postW, nextPreW in
            let normedDelta = MLXFast.rmsNorm(delta, weight: postW, eps: epsVal)
            let bound = Float(65504.0)
            let sum = MLX.clip(residual.asType(.float32) + normedDelta.asType(.float32), min: -bound, max: bound).asType(.float16)
            return (sum, MLXFast.rmsNorm(sum, weight: nextPreW, eps: epsVal))
        }
        self.layers = built
    }

    private func backbone(
        _ tokens: MLXArray,
        cache: [any MLXLMCommon.KVCache],
        explicitRoPEOffset: MLXLMCommon.RoPEOffset? = nil,
        explicitMask: MLXFast.ScaledDotProductAttentionMaskMode? = nil
    ) -> MLXArray {
        var h = embedTokens(tokens)
        h = h * embedScaleBF16.asType(h.dtype)
        let isFP16 = (h.dtype == .float16)
        let b = h.dim(0)
        let l = h.dim(1)

        let globalMask: MLXFast.ScaledDotProductAttentionMaskMode
        let slidingMask: MLXFast.ScaledDotProductAttentionMaskMode
        let totalCols = cache[0].offset + l
        if let explicitMask {
            globalMask = explicitMask
            if slidingWindowPattern <= 1 || totalCols <= slidingWindow {
                slidingMask = explicitMask
            } else if case .array(let baseArr) = explicitMask {
                // Count logical unmasked keys per query row so left-padded batch rows retain their exact
                // `slidingWindow` most recent real tokens rather than losing `pad` shared-prefix tokens.
                let rank = MLX.cumsum(baseArr.asType(.int32), axis: -1)
                let totalValid = rank[.ellipsis, (totalCols - 1)..<totalCols]
                slidingMask = .array(MLX.logicalAnd(baseArr, rank .> (totalValid - Int32(slidingWindow))))
            } else {
                let qStart = totalCols - l
                let qPos = MLXArray(qStart..<totalCols).asType(.int32).reshaped(1, 1, l, 1)
                let kPos = MLXArray(0..<totalCols).asType(.int32).reshaped(1, 1, 1, totalCols)
                let inWin = MLX.logicalAnd(kPos .<= qPos, kPos .>= (qPos - Int32(slidingWindow - 1)))
                slidingMask = .array(inWin)
            }
        } else {
            let globalIdx = min(layers.count - 1, max(0, slidingWindowPattern - 1))
            globalMask = l == 1 ? .none : MLXLMCommon.createAttentionMask(h: h, cache: cache[globalIdx])
            if slidingWindowPattern <= 1 {
                slidingMask = .none
            } else if l == 1 && !(cache[0] is MLXLMCommon.RotatingKVCache) && totalCols > slidingWindow {
                let kPos = MLXArray(0..<totalCols).asType(.int32).reshaped(1, 1, 1, totalCols)
                slidingMask = .array(kPos .>= Int32(totalCols - slidingWindow))
            } else {
                slidingMask = MLXLMCommon.createAttentionMask(h: h, cache: cache[0], windowSize: slidingWindow)
            }
        }

        var normed = MLXFast.rmsNorm(h, weight: layers[0].inputNormW, eps: eps)

        for i in 0..<layers.count {
            let layer = layers[i]
            let layerCache = cache[i]
            let offset = explicitRoPEOffset ?? layerCache.ropeOffset
            let layerMask = layer.isSliding ? slidingMask : globalMask

            let q: MLXArray
            let k: MLXArray
            let v: MLXArray
            if let invFreq = layer.ropeInvFreq,
               let fusedQKV = layer.qkv.projectFused(normed),
               let split: (MLXArray, MLXArray, MLXArray) = {
                   switch offset {
                   case .scalar(let s) where b == 1:
                       return FusedMetalKernels.qkvSplitNormRoPE(
                           fusedQKV,
                           qWeight: layer.qNormW,
                           kWeight: layer.kNormW,
                           invFreq: invFreq,
                           offset: s,
                           eps: eps,
                           numHeads: layer.numHeads,
                           numKvHeads: layer.numKvHeads,
                           headDim: layer.headDim,
                           normFirst: true,
                           traditional: layer.ropeTraditional
                       )
                   case .batch(let arr):
                       return FusedMetalKernels.qkvSplitNormRoPE(
                           fusedQKV,
                           qWeight: layer.qNormW,
                           kWeight: layer.kNormW,
                           invFreq: invFreq,
                           batchOffsets: arr,
                           eps: eps,
                           numHeads: layer.numHeads,
                           numKvHeads: layer.numKvHeads,
                           headDim: layer.headDim,
                           normFirst: true,
                           traditional: layer.ropeTraditional
                       )
                   default:
                       return nil
                   }
               }() {
                (q, k, v) = split
            } else {
                let (qRaw, kRaw, vRaw) = layer.qkv.project(normed)
                var q4: MLXArray
                var k4: MLXArray
                if l == 1 {
                    q4 = qRaw.reshaped(b, layer.numHeads, 1, layer.headDim)
                    k4 = kRaw.reshaped(b, layer.numKvHeads, 1, layer.headDim)
                    v = vRaw.reshaped(b, layer.numKvHeads, 1, layer.headDim)
                } else {
                    q4 = qRaw.reshaped(b, l, layer.numHeads, layer.headDim).transposed(0, 2, 1, 3)
                    k4 = kRaw.reshaped(b, l, layer.numKvHeads, layer.headDim).transposed(0, 2, 1, 3)
                    v = vRaw.reshaped(b, l, layer.numKvHeads, layer.headDim).transposed(0, 2, 1, 3)
                }
                q4 = MLXFast.rmsNorm(q4, weight: layer.qNormW, eps: eps)
                k4 = MLXFast.rmsNorm(k4, weight: layer.kNormW, eps: eps)
                q = applyRotaryPosition(layer.rope, to: q4, offset: offset)
                k = applyRotaryPosition(layer.rope, to: k4, offset: offset)
            }

            let rawAttn: MLXArray
            if let simple = layerCache as? MLXLMCommon.KVCacheSimple {
                let (ck, cv) = simple.update(keys: k, values: v)
                rawAttn = MLXFast.scaledDotProductAttention(
                    queries: q, keys: ck, values: cv, scale: layer.scale, mask: layerMask
                )
            } else {
                rawAttn = MLXLMCommon.attentionWithCacheUpdate(
                    queries: q, keys: k, values: v, cache: layerCache, scale: layer.scale, mask: layerMask
                )
            }
            let attnOut = l == 1
                ? rawAttn.reshaped(b, 1, -1)
                : rawAttn.transposed(0, 2, 1, 3).reshaped(b, l, -1)

            let rAttn = layer.wo(attnOut)
            let (hAfterAttn, preMLPNormed) = isFP16
                ? postNormClipAddPreNormFP16(h, rAttn, layer.postAttnNormW, layer.preFFNNormW)
                : postNormAddPreNorm(h, rAttn, layer.postAttnNormW, layer.preFFNNormW)
            let mlpOut = layer.down(FusedOps.gateUpGeglu(layer.gateUp(preMLPNormed)))
            let nextPreW = (i + 1 < layers.count) ? layers[i + 1].inputNormW : finalNormW
            let (hNext, nextNormed) = isFP16
                ? postNormClipAddPreNormFP16(hAfterAttn, mlpOut, layer.postFFNNormW, nextPreW)
                : postNormAddPreNorm(hAfterAttn, mlpOut, layer.postFFNNormW, nextPreW)
            h = hNext
            normed = nextNormed
        }
        return normed
    }

    private func projectLastToken(_ hidden: MLXArray) -> MLXArray {
        let last = hidden.dim(1) == 1 ? hidden : hidden[0..., (hidden.dim(1) - 1)..., 0...]
        return lmHead(last)[0..., -1, 0...].argMax(axis: -1)
    }

    private func projectLastTokens(_ hidden: MLXArray, count: Int) -> MLXArray {
        let l = hidden.dim(1)
        let k = min(l, max(1, count))
        let tail = k == l ? hidden : hidden[0..., (l - k)..., 0...]
        return lmHead(tail)[0, 0..., 0...].argMax(axis: -1).asType(.int32)
    }

    func prefillOnly(_ tokens: MLXArray, cache: [any MLXLMCommon.KVCache]) {
        _ = backbone(tokens.expandedDimensions(axis: 0), cache: cache)
    }

    func prefillAndFirstToken(_ tokens: MLXArray, cache: [any MLXLMCommon.KVCache]) -> MLXArray {
        projectLastToken(backbone(tokens.expandedDimensions(axis: 0), cache: cache))
    }

    func prefillAndSpeculate(_ tokens: MLXArray, specCount: Int, cache: [any MLXLMCommon.KVCache]) -> MLXArray {
        projectLastTokens(backbone(tokens.expandedDimensions(axis: 0), cache: cache), count: specCount + 1)
    }

    func decodeNextToken(_ tokenArr: MLXArray, cache: [any MLXLMCommon.KVCache]) -> MLXArray {
        projectLastToken(backbone(tokenArr.reshaped(1, 1), cache: cache))
    }

    func prefillAndFirstTokensBatch(
        _ paddedTokens: MLXArray,
        cache: [any MLXLMCommon.KVCache],
        ropeOffset: MLXArray,
        mask: MLXArray
    ) -> MLXArray {
        projectLastToken(backbone(
            paddedTokens,
            cache: cache,
            explicitRoPEOffset: .batch(ropeOffset),
            explicitMask: .array(mask)
        ))
    }

    func decodeNextTokensBatch(
        _ tokens: MLXArray,
        cache: [any MLXLMCommon.KVCache],
        ropeOffset: MLXArray,
        mask: MLXArray?
    ) -> MLXArray {
        projectLastToken(backbone(
            tokens.reshaped(-1, 1),
            cache: cache,
            explicitRoPEOffset: .batch(ropeOffset),
            explicitMask: mask.map { .array($0) } ?? MLXFast.ScaledDotProductAttentionMaskMode.none
        ))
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
        let attnNormW: MLXArray?
        let attnNormB: MLXArray?
        let attnNorm: LayerNorm
        let qkv: Linear
        let outProj: Linear
        let finalNormW: MLXArray?
        let finalNormB: MLXArray?
        let finalNorm: LayerNorm
        let fc1: Linear
        let fc2: Linear
        let numHeads: Int
        let headDim: Int
        let scale: Float
    }

    private static let fftSize = 400
    private static let hopLength = 160

    /// Per-scope incremental audio encoder & self-speculative decoder cache for growing live drafts:
    /// - cache only complete Conv2d blocks and ViT windows backed by real samples
    /// - keep decoded tokens separately for verification on the next draft or final
    final class IncrementalAudioCache {
        private var sampleCount = 0
        private var prefixSignature: SHA256.Digest?
        private var gain: Float = 1
        private var lastMaxLogMel: Float = -.infinity

        // The centered STFT reads half a window beyond each frame center. Future samples
        // replace both the one-second minimum padding and the STFT's reflected right edge.
        var stableFrameCount: Int {
            let rightContext = FastQwen3ASRRunner.fftSize / 2
            guard sampleCount >= rightContext else { return 0 }
            return (sampleCount - rightContext) / FastQwen3ASRRunner.hopLength + 1
        }

        var completedWindows: [MLXArray] = [] // full nWindowInfer (8.0 s) ViT outputs
        var activeWindowIndex: Int = 0
        var activeWindowConvChunks: [MLXArray] = [] // full chunkSize (1.0 s) Conv2d+posEmb outputs
        var lastDecodedTokens: [Int] = []

        static func signature(_ samples: ArraySlice<Float>) -> SHA256.Digest {
            samples.withUnsafeBufferPointer { buffer in
                var hash = SHA256()
                hash.update(bufferPointer: UnsafeRawBufferPointer(buffer))
                return hash.finalize()
            }
        }

        /// The request already carries the transcript cache's digest. Check all of the
        /// previous audio on growth, since a correction can leave both ends unchanged.
        func prepare(_ samples: [Float], signature: SHA256.Digest, gain: Float) {
            let samePrefix: Bool
            if samples.count == sampleCount {
                samePrefix = prefixSignature == signature
            } else {
                samePrefix = sampleCount > 0 && samples.count > sampleCount
                    && prefixSignature == Self.signature(samples.prefix(sampleCount))
            }
            if !samePrefix || self.gain != gain {
                clearFeatures()
                lastMaxLogMel = -.infinity
            }
            if !samePrefix { lastDecodedTokens.removeAll(keepingCapacity: true) }
            self.gain = gain
            sampleCount = samples.count
            prefixSignature = signature
        }

        func prepareForPeak(_ peak: Float?) -> Bool {
            if let peak, peak == lastMaxLogMel { return true }
            clearFeatures()
            lastMaxLogMel = peak ?? -.infinity
            return false
        }

        private func clearFeatures() {
            completedWindows.removeAll(keepingCapacity: true)
            activeWindowIndex = 0
            activeWindowConvChunks.removeAll(keepingCapacity: true)
        }
    }

    private struct FusedAudioEncoder {
        let conv2d1: Conv2d
        let conv2d2: Conv2d
        let conv2d3: Conv2d
        let convOut: Linear
        let posEmb: MLXArray
        let layers: [EncoderLayer]
        let lnPost: LayerNorm
        let lnPostW: MLXArray?
        let lnPostB: MLXArray?
        let addLayerNorm: (@Sendable (MLXArray, MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray))?
        let proj1: Linear
        let proj2: Linear
        let chunkSize: Int
        let nWindowInfer: Int
        let dModel: Int

        private static func lengthAfterConv(_ inputLength: Int) -> Int {
            (0..<3).reduce(inputLength) { length, _ in (length + 1) / 2 }
        }

        private static let compiledGelu: @Sendable (MLXArray) -> MLXArray = MLX.compile(shapeless: true) { x in
            gelu(x)
        }

        /// Zero-sync audio encoder: runs Conv2d -> 24-layer fused-QKV ViT -> projection
        /// in one unbroken Metal graph with ZERO intermediate CPU/GPU sync barriers.
        /// When `incremental` is provided and `maxLogMel` matches, reuses previously computed
        /// 1.0 s Conv2d chunks and 8.0 s ViT windows across growing live drafts.
        func encode(_ melSpec: MLXArray, incremental: IncrementalAudioCache? = nil, maxLogMel: Float? = nil) -> MLXArray {
            let totalFrames = melSpec.dim(0)
            let stableFrames = min(totalFrames, incremental?.stableFrameCount ?? 0)
            let canReuse = incremental?.prepareForPeak(maxLogMel) ?? false

            var windows = [MLXArray]()
            var windowIdx = 0
            var startFrame = 0
            while startFrame < totalFrames {
                let endFrame = min(startFrame + nWindowInfer, totalFrames)
                let reusableFrames = max(0, min(endFrame, stableFrames) - startFrame)
                let isFullWindow = reusableFrames == nWindowInfer
                if canReuse, let inc = incremental, isFullWindow, windowIdx < inc.completedWindows.count {
                    windows.append(inc.completedWindows[windowIdx])
                } else {
                    let cachedChunks: [MLXArray]? = (canReuse && incremental?.activeWindowIndex == windowIdx)
                        ? incremental?.activeWindowConvChunks
                        : nil
                    let (winOut, updatedFullChunks) = encodeWindow(
                        melSpec[startFrame..<endFrame],
                        reusableFrames: reusableFrames,
                        cachedFullConvChunks: cachedChunks
                    )
                    windows.append(winOut)
                    if let inc = incremental {
                        if isFullWindow {
                            if windowIdx == inc.completedWindows.count {
                                asyncEval(winOut)
                                inc.completedWindows.append(winOut)
                            }
                            if inc.activeWindowIndex == windowIdx {
                                inc.activeWindowIndex = windowIdx + 1
                                inc.activeWindowConvChunks.removeAll(keepingCapacity: true)
                            }
                        } else if !updatedFullChunks.isEmpty {
                            asyncEval(updatedFullChunks)
                            inc.activeWindowIndex = windowIdx
                            inc.activeWindowConvChunks = updatedFullChunks
                        }
                    }
                }
                startFrame = endFrame
                windowIdx += 1
            }
            return windows.count == 1 ? windows[0] : MLX.concatenated(windows, axis: 0)
        }

        private func encodeWindow(
            _ melFrames: MLXArray,
            reusableFrames: Int,
            cachedFullConvChunks: [MLXArray]? = nil
        ) -> (output: MLXArray, fullConvChunks: [MLXArray]) {
            let numFrames = melFrames.dim(0)
            let numChunks = (numFrames + chunkSize - 1) / chunkSize
            let fullChunkCount = reusableFrames / chunkSize
            let reuseCount = min(cachedFullConvChunks?.count ?? 0, fullChunkCount)

            var hiddenParts = [MLXArray]()
            hiddenParts.reserveCapacity(numChunks)
            var fullChunksOut = [MLXArray]()
            fullChunksOut.reserveCapacity(fullChunkCount)

            if let cached = cachedFullConvChunks, reuseCount > 0 {
                for i in 0..<reuseCount {
                    hiddenParts.append(cached[i])
                    fullChunksOut.append(cached[i])
                }
            }

            let computeCount = numChunks - reuseCount
            if computeCount > 0 {
                var paddedChunks = [MLXArray]()
                var chunkLengths = [Int]()
                paddedChunks.reserveCapacity(computeCount)
                chunkLengths.reserveCapacity(computeCount)

                for j in reuseCount..<numChunks {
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
                x = Self.compiledGelu(conv2d1(x))
                x = Self.compiledGelu(conv2d2(x))
                x = Self.compiledGelu(conv2d3(x))

                let f = x.dim(1), t = x.dim(2), c = x.dim(3)
                x = x.transposed(0, 2, 3, 1).reshaped(computeCount, t, c * f)
                x = convOut(x) + posEmb[0..<t].expandedDimensions(axis: 0)

                for localIdx in 0..<computeCount {
                    let clen = chunkLengths[localIdx]
                    let validLen = Self.lengthAfterConv(clen)
                    let part = x[localIdx, 0..<validLen]
                    hiddenParts.append(part)
                    if reuseCount + localIdx < fullChunkCount {
                        fullChunksOut.append(part)
                    }
                }
            }

            var h = MLX.concatenated(hiddenParts, axis: 0).expandedDimensions(axis: 0) // [1, L, dModel]
            let seqLen = h.dim(1)

            if let addLN = addLayerNorm,
               let firstW = layers[0].attnNormW, let firstB = layers[0].attnNormB,
               let postW = lnPostW, let postB = lnPostB {
                var normed = MLXFast.layerNorm(h, weight: firstW, bias: firstB, eps: lnPost.eps)
                for i in 0..<layers.count {
                    let layer = layers[i]
                    let qkvOut = layer.qkv(normed)
                    let q: MLXArray
                    let k: MLXArray
                    let v: MLXArray
                    if let split = FusedMetalKernels.qkvSplitTranspose(
                        qkvOut, numHeads: layer.numHeads, numKvHeads: layer.numHeads, headDim: layer.headDim
                    ) {
                        (q, k, v) = split
                    } else {
                        q = qkvOut[.ellipsis, 0..<dModel]
                            .reshaped(1, seqLen, layer.numHeads, layer.headDim).transposed(0, 2, 1, 3)
                        k = qkvOut[.ellipsis, dModel..<(2 * dModel)]
                            .reshaped(1, seqLen, layer.numHeads, layer.headDim).transposed(0, 2, 1, 3)
                        v = qkvOut[.ellipsis, (2 * dModel)...]
                            .reshaped(1, seqLen, layer.numHeads, layer.headDim).transposed(0, 2, 1, 3)
                    }
                    let attn = MLXFast.scaledDotProductAttention(
                        queries: q, keys: k, values: v, scale: layer.scale, mask: .none
                    ).transposed(0, 2, 1, 3).reshaped(1, seqLen, dModel)
                    let (hAfterAttn, ffnNormed) = addLN(h, layer.outProj(attn), layer.finalNormW!, layer.finalNormB!)
                    let mlpOut = layer.fc2(Self.compiledGelu(layer.fc1(ffnNormed)))
                    if i + 1 < layers.count {
                        let next = layers[i + 1]
                        let (hNext, nextNormed) = addLN(hAfterAttn, mlpOut, next.attnNormW!, next.attnNormB!)
                        h = hNext
                        normed = nextNormed
                    } else {
                        let (hFinal, finalNormed) = addLN(hAfterAttn, mlpOut, postW, postB)
                        h = hFinal
                        normed = finalNormed
                    }
                }
                let flat = normed.squeezed(axis: 0)
                return (proj2(Self.compiledGelu(proj1(flat))), fullChunksOut)
            }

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
                h = h + layer.fc2(Self.compiledGelu(layer.fc1(layer.finalNorm(h))))
            }

            let flat = h.squeezed(axis: 0)
            return (proj2(Self.compiledGelu(proj1(lnPost(flat)))), fullChunksOut)
        }
    }

    private let audioTower: Qwen3ASRAudioEncoder
    private let fusedEncoder: FusedAudioEncoder?
    private let embedTokens: Embedding
    private let lmHead: Linear?
    private let finalNormW: MLXArray
    private let eps: Float
    private let sharedRopeInvFreq: MLXArray?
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
            var allFusableNorms = (lnPost.weight != nil && lnPost.bias != nil)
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
                if aNorm.weight == nil || aNorm.bias == nil || fNorm.weight == nil || fNorm.bias == nil
                    || abs(aNorm.eps - lnPost.eps) >= 1e-12 || abs(fNorm.eps - lnPost.eps) >= 1e-12 {
                    allFusableNorms = false
                }
                encoderReplaced.append(contentsOf: [eq, ek, ev])
                eLayers.append(EncoderLayer(
                    attnNormW: aNorm.weight, attnNormB: aNorm.bias, attnNorm: aNorm,
                    qkv: qkv, outProj: eo,
                    finalNormW: fNorm.weight, finalNormB: fNorm.bias, finalNorm: fNorm,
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
                    layers: eLayers, lnPost: lnPost,
                    lnPostW: lnPost.weight, lnPostB: lnPost.bias,
                    addLayerNorm: allFusableNorms ? FusedOps.makeAddLayerNorm(eps: lnPost.eps) : nil,
                    proj1: p1, proj2: p2,
                    chunkSize: audioCfg.nWindow * 2, nWindowInfer: audioCfg.nWindowInfer, dModel: audioCfg.dModel
                )
            }
        }

        let hann = MLXAudioCore.hanningWindow(size: Self.fftSize, periodic: true)
        let filters = MLXAudioCore.melFilters(
            sampleRate: 16_000,
            nFft: Self.fftSize,
            nMels: model.config.audioConfig.numMelBins,
            norm: "slaney",
            melScale: .slaney
        )
        let pEmb = embed(MLXArray(prefixTokens).expandedDimensions(axis: 0))
        let sEmb = embed(MLXArray(suffixTokens).expandedDimensions(axis: 0))
        eval(hann, filters, pEmb, sEmb)

        let sharedInvFreq = extractStandardRoPEInvFreq(from: built[0].rope, headDim: textCfg.headDim)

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
        self.sharedRopeInvFreq = sharedInvFreq
        self.addRMSNorm = FusedOps.makeAddRMSNorm(eps: epsVal)
        self.layers = built
        self.nWindowInfer = model.config.audioConfig.nWindowInfer
        self.hannWindow = hann
        self.melFilterbank = filters
        self.prefixEmbeds = pEmb
        self.suffixEmbeds = sEmb
    }

    var prefixTokenCount: Int { prefixEmbeds.dim(1) }

    /// Computes exact Whisper-style Slaney log-Mel spectrogram using cached window/filters and zero intermediate syncs.
    func computeMel(_ audio: MLXArray) -> MLXArray {
        let freqs = MLXAudioCore.stft(
            audio: audio, window: hannWindow, nFft: Self.fftSize, hopLength: Self.hopLength
        )
        let numFrames = freqs.dim(0)
        let kept = numFrames > 1 ? freqs[0..<(numFrames - 1)] : freqs
        let magnitudes = MLX.abs(kept).square()
        let mel = MLX.matmul(magnitudes, melFilterbank)
        return FusedOps.whisperLogMel(mel)
    }

    /// Keep the log-Mel peak on the GPU until a full feature block can be cached.
    func computeMelWithPeak(_ audio: MLXArray) -> (mel: MLXArray, maxLogMel: MLXArray) {
        let freqs = MLXAudioCore.stft(
            audio: audio, window: hannWindow, nFft: Self.fftSize, hopLength: Self.hopLength
        )
        let numFrames = freqs.dim(0)
        let kept = numFrames > 1 ? freqs[0..<(numFrames - 1)] : freqs
        let magnitudes = MLX.abs(kept).square()
        let mel = MLX.matmul(magnitudes, melFilterbank)
        let clipped = MLX.log10(MLX.maximum(mel, Float(1e-10)))
        let maxArr = clipped.max()
        let normalized = (MLX.maximum(clipped, maxArr - Float(8.0)) + Float(4.0)) * Float(0.25)
        return (normalized, maxArr)
    }

    private func backbone(inputsEmbeds: MLXArray, cache: [any MLXAudioCore.KVCache]) -> MLXArray {
        var h = inputsEmbeds
        let b = h.dim(0)
        let l = h.dim(1)
        let mask: MLXFast.ScaledDotProductAttentionMaskMode =
            l == 1 ? .none : MLXAudioCore.createAttentionMask(h: h, cache: cache.first)
        var normed = MLXFast.rmsNorm(h, weight: layers[0].inputNormW, eps: eps)

        for i in 0..<layers.count {
            let layer = layers[i]
            let layerCache = cache[i]
            let offset = layerCache.offset

            let q: MLXArray
            let k: MLXArray
            let v: MLXArray
            if case .fusedQKV(let proj, _, _) = layer.qkv,
               let invFreq = sharedRopeInvFreq,
               b == 1,
               let split = FusedMetalKernels.qkvSplitNormRoPE(
                   proj(normed),
                   qWeight: layer.qNormW,
                   kWeight: layer.kNormW,
                   invFreq: invFreq,
                   offset: offset,
                   eps: eps,
                   numHeads: layer.numHeads,
                   numKvHeads: layer.numKvHeads,
                   headDim: layer.headDim,
                   normFirst: true
               ) {
                (q, k, v) = split
            } else {
                var qRaw: MLXArray
                var kRaw: MLXArray
                var vRaw: MLXArray
                switch layer.qkv {
                case .fusedQKV(let proj, let qDim, let kDim):
                    let qkv = proj(normed)
                    qRaw = qkv[.ellipsis, 0..<qDim]
                    kRaw = qkv[.ellipsis, qDim..<(qDim + kDim)]
                    vRaw = qkv[.ellipsis, (qDim + kDim)...]
                case .fusedQKAndV(let qkProj, let vProj, let qDim):
                    let qk = qkProj(normed)
                    qRaw = qk[.ellipsis, 0..<qDim]
                    kRaw = qk[.ellipsis, qDim...]
                    vRaw = vProj(normed)
                case .separate(let wq, let wk, let wv):
                    qRaw = wq(normed)
                    kRaw = wk(normed)
                    vRaw = wv(normed)
                }

                if l == 1 {
                    let q4 = qRaw.reshaped(b, layer.numHeads, 1, layer.headDim)
                    let k4 = kRaw.reshaped(b, layer.numKvHeads, 1, layer.headDim)
                    v = vRaw.reshaped(b, layer.numKvHeads, 1, layer.headDim)
                    if let invFreq = sharedRopeInvFreq, b == 1,
                       let fq = FusedMetalKernels.qkNormRoPE(q4, weight: layer.qNormW, invFreq: invFreq, offset: offset, eps: eps, normFirst: true),
                       let fk = FusedMetalKernels.qkNormRoPE(k4, weight: layer.kNormW, invFreq: invFreq, offset: offset, eps: eps, normFirst: true) {
                        q = fq
                        k = fk
                    } else {
                        q = layer.rope(MLXFast.rmsNorm(q4, weight: layer.qNormW, eps: eps), offset: offset)
                        k = layer.rope(MLXFast.rmsNorm(k4, weight: layer.kNormW, eps: eps), offset: offset)
                    }
                } else {
                    let q4 = qRaw.reshaped(b, l, layer.numHeads, layer.headDim).transposed(0, 2, 1, 3)
                    let k4 = kRaw.reshaped(b, l, layer.numKvHeads, layer.headDim).transposed(0, 2, 1, 3)
                    v = vRaw.reshaped(b, l, layer.numKvHeads, layer.headDim).transposed(0, 2, 1, 3)
                    if let invFreq = sharedRopeInvFreq, b == 1,
                       let fq = FusedMetalKernels.qkNormRoPE(q4, weight: layer.qNormW, invFreq: invFreq, offset: offset, eps: eps, normFirst: true),
                       let fk = FusedMetalKernels.qkNormRoPE(k4, weight: layer.kNormW, invFreq: invFreq, offset: offset, eps: eps, normFirst: true) {
                        q = fq
                        k = fk
                    } else {
                        q = layer.rope(MLXFast.rmsNorm(q4, weight: layer.qNormW, eps: eps), offset: offset)
                        k = layer.rope(MLXFast.rmsNorm(k4, weight: layer.kNormW, eps: eps), offset: offset)
                    }
                }
            }

            let rawAttn: MLXArray
            if let simple = layerCache as? MLXAudioCore.KVCacheSimple {
                let (ck, cv) = simple.update(keys: k, values: v)
                rawAttn = MLXFast.scaledDotProductAttention(
                    queries: q, keys: ck, values: cv, scale: layer.scale, mask: mask
                )
            } else {
                rawAttn = MLXAudioCore.attentionWithCacheUpdate(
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

    private func projectLastTokens(_ hidden: MLXArray, count: Int) -> MLXArray {
        let l = hidden.dim(1)
        let k = min(l, max(1, count))
        let tail = k == l ? hidden : hidden[0..., (l - k)..., 0...]
        let logits: MLXArray
        if let lmHead {
            logits = lmHead(tail)
        } else {
            logits = embedTokens.asLinear(tail)
        }
        return logits[0, 0..., 0...].argMax(axis: -1).asType(.int32)
    }

    private func encodeAudioFeatures(
        _ paddedAudio: MLXArray,
        incrementalCache: IncrementalAudioCache?
    ) -> MLXArray {
        if let fusedEncoder {
            if let incrementalCache {
                let (melSpec, maxLogMel) = computeMelWithPeak(paddedAudio)
                // Keep the peak on the GPU if no full audio chunk is reusable yet.
                guard incrementalCache.stableFrameCount >= min(fusedEncoder.chunkSize, fusedEncoder.nWindowInfer) else {
                    return fusedEncoder.encode(melSpec)
                }
                return fusedEncoder.encode(
                    melSpec, incremental: incrementalCache, maxLogMel: maxLogMel.item(Float.self)
                )
            } else {
                let melSpec = computeMel(paddedAudio)
                return fusedEncoder.encode(melSpec)
            }
        } else {
            let melSpec = computeMel(paddedAudio)
            if melSpec.dim(0) <= nWindowInfer {
                return audioTower.encodeSingleWindow(melSpec)
            } else {
                let inputFeatures = melSpec.transposed(1, 0).expandedDimensions(axis: 0)
                return audioTower(inputFeatures, featureAttentionMask: nil)
            }
        }
    }

    /// Pre-warms the static `<|im_start|>system...<|audio_start|>` KV prefix ONCE without running `lm_head`.
    func prefillPrefixOnly(cache: [any MLXAudioCore.KVCache]) {
        _ = backbone(inputsEmbeds: prefixEmbeds, cache: cache)
    }

    /// Encodes padded 16 kHz audio, splices pre-embedded prompt tensors directly on GPU,
    /// prefills decoder KV cache, and projects ONLY the final token -> greedy first token `[1]`.
    func prefillAudioAndFirstToken(
        _ paddedAudio: MLXArray,
        cache: [any MLXAudioCore.KVCache],
        prefixCached: Bool = false,
        incrementalCache: IncrementalAudioCache? = nil
    ) -> MLXArray {
        let audioFeatures = encodeAudioFeatures(paddedAudio, incrementalCache: incrementalCache)
        let alignedAudio = audioFeatures.asType(prefixEmbeds.dtype).expandedDimensions(axis: 0)
        let inputsEmbeds: MLXArray
        if prefixCached {
            inputsEmbeds = MLX.concatenated([alignedAudio, suffixEmbeds], axis: 1)
        } else {
            inputsEmbeds = MLX.concatenated([prefixEmbeds, alignedAudio, suffixEmbeds], axis: 1)
        }
        let hidden = backbone(inputsEmbeds: inputsEmbeds, cache: cache)
        return projectLastToken(hidden)
    }

    /// Encodes padded 16 kHz audio AND prefills `[audio | suffix | specTokens]` in ONE parallel pass,
    /// returning greedy argMax predictions `[specTokens.count + 1]` for self-speculative
    /// prefix verification across growing live drafts & finals.
    func prefillAudioAndSpeculate(
        _ paddedAudio: MLXArray,
        specTokens: [Int32],
        cache: [any MLXAudioCore.KVCache],
        prefixCached: Bool = false,
        incrementalCache: IncrementalAudioCache? = nil
    ) -> MLXArray {
        let audioFeatures = encodeAudioFeatures(paddedAudio, incrementalCache: incrementalCache)
        let alignedAudio = audioFeatures.asType(prefixEmbeds.dtype).expandedDimensions(axis: 0)
        let specEmbeds = embedTokens(MLXArray(specTokens).expandedDimensions(axis: 0)).asType(prefixEmbeds.dtype)
        let inputsEmbeds: MLXArray
        if prefixCached {
            inputsEmbeds = MLX.concatenated([alignedAudio, suffixEmbeds, specEmbeds], axis: 1)
        } else {
            inputsEmbeds = MLX.concatenated([prefixEmbeds, alignedAudio, suffixEmbeds, specEmbeds], axis: 1)
        }
        let hidden = backbone(inputsEmbeds: inputsEmbeds, cache: cache)
        return projectLastTokens(hidden, count: specTokens.count + 1)
    }

    /// Single-token fused autoregressive decode step -> greedy next token `[1]`.
    func decodeNextToken(_ tokenArr: MLXArray, cache: [any MLXAudioCore.KVCache]) -> MLXArray {
        let embeds = embedTokens(tokenArr.reshaped(1, 1))
        let hidden = backbone(inputsEmbeds: embeds, cache: cache)
        return projectLastToken(hidden)
    }
}

// MARK: - Fast Fused VibeVoice-ASR Runner

/// Zero-extra-RAM fused inference runner for Microsoft `VibeVoiceASRModel` (both quantized 4-bit/8-bit
/// and unquantized BF16, and both Streaming and Long-form checkpoints):
/// 1. Fuses `q_proj + k_proj + v_proj` (preserving Qwen2's QKV biases) and `gate_proj + up_proj`
///    across all 28 `Qwen2Model` decoder layers, releasing replaced buffers for 0 MiB extra RAM.
/// 2. Compiles `gateUpSwiglu` + `addRMSNorm` and uses zero-transpose `L == 1` single-token decode.
/// 3. Eliminates prefill `lm_head` waste (projects ONLY the final token through the 152k-vocab head;
///    uses zero `lm_head` during static system-prompt prefix caching and `<|text_chunk_end|>` commits).
/// 4. Pre-embeds static system prompts and speech delimiter tokens once at load time.
final class FastVibeVoiceRunner: @unchecked Sendable {
    private struct Layer {
        let inputNormW: MLXArray
        let postNormW: MLXArray
        let qkv: SharedQKVProjection
        let wo: Linear
        let rope: RoPE
        let numHeads: Int
        let numKvHeads: Int
        let headDim: Int
        let scale: Float
        let gateUp: Linear
        let down: Linear
    }

    /// Zero-sync BF16/FP16 fused VibeVoice audio encoder eliminating all 68 per-block GPU->CPU `eval()`
    /// barriers across both `acoustic_tokenizer` and `semantic_tokenizer`, pre-folding LayerScale `gamma`
    /// & `ffn_gamma` directly into Conv1d / Linear weights, and running `acoustic + semantic` in one graph.
    private struct FusedVibeVoiceAudioEncoder {
        struct CausalConv {
            let weight: MLXArray
            let bias: MLXArray?
            let kernelSize: Int
            let stride: Int
            let groups: Int

            func callAsFunction(_ input: MLXArray) -> MLXArray {
                let extra = (stride - input.dim(1) % stride) % stride
                let x = MLX.padded(
                    input,
                    widths: [.init((0, 0)), .init((kernelSize - stride, extra)), .init((0, 0))]
                )
                var y = MLX.conv1d(x, weight, stride: stride, padding: 0, dilation: 1, groups: groups)
                if let bias { y = y + bias }
                return y
            }
        }

        enum NormKind {
            case rms(weight: MLXArray, eps: Float)
            case layer(weight: MLXArray?, bias: MLXArray?, eps: Float)

            func apply(_ x: MLXArray) -> MLXArray {
                switch self {
                case .rms(let w, let eps):
                    return MLXFast.rmsNorm(x, weight: w, eps: eps)
                case .layer(let w, let b, let eps):
                    return MLXFast.layerNorm(x, weight: w, bias: b, eps: eps)
                }
            }
        }

        struct Block {
            let norm: NormKind
            let ffnNorm: NormKind
            let addRMSFn: (@Sendable (MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray))?
            let addLNFn: (@Sendable (MLXArray, MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray))?
            let depthwiseConv: CausalConv // gamma pre-folded into weight & bias!
            let ffnLinear1: Linear
            let ffnLinear2: Linear        // ffnGamma pre-folded when unquantized!
            let residualFFNGamma: MLXArray? // non-nil only if ffnLinear2 is QuantizedLinear

            func callAsFunction(_ input: MLXArray) -> MLXArray {
                let convDelta = depthwiseConv(norm.apply(input))
                let h: MLXArray
                let ffnIn: MLXArray
                switch ffnNorm {
                case .rms(let w, _):
                    if let addRMSFn {
                        (h, ffnIn) = addRMSFn(input, convDelta, w)
                    } else {
                        h = input + convDelta
                        ffnIn = ffnNorm.apply(h)
                    }
                case .layer(let w, let b, _):
                    if let addLNFn, let w, let b {
                        (h, ffnIn) = addLNFn(input, convDelta, w, b)
                    } else {
                        h = input + convDelta
                        ffnIn = ffnNorm.apply(h)
                    }
                }
                var out = ffnLinear2(FusedVibeVoiceAudioEncoder.compiledGelu(ffnLinear1(ffnIn)))
                if let g = residualFFNGamma { out = out * g }
                return h + out
            }
        }

        struct Branch {
            let downsamples: [CausalConv]
            let stages: [[Block]]
            let finalNorm: NormKind?
            let head: CausalConv
            let fc1: Linear
            let connNormW: MLXArray
            let connNormEps: Float
            let fc2: Linear
            let hopLength: Int
            let receptiveField: Int

            func forwardChunk(_ waveform: MLXArray) -> MLXArray {
                var x = waveform.expandedDimensions(axis: -1)
                for i in stages.indices {
                    x = downsamples[i](x)
                    for block in stages[i] {
                        x = block(x)
                    }
                }
                if let finalNorm { x = finalNorm.apply(x) }
                let latent = head(x)
                return fc2(MLXFast.rmsNorm(fc1(latent), weight: connNormW, eps: connNormEps))
            }

            func encode(_ waveform: MLXArray, chunkSamples: Int = 240_000) -> MLXArray {
                let step = max(1, chunkSamples / hopLength) * hopLength
                if waveform.dim(1) <= step {
                    return forwardChunk(waveform)
                }
                let context = ((receptiveField + hopLength - 1) / hopLength) * hopLength
                var parts = [MLXArray]()
                for start in Swift.stride(from: 0, to: waveform.dim(1), by: step) {
                    let left = max(0, start - context)
                    let right = min(start + step, waveform.dim(1))
                    let out = forwardChunk(waveform[0..., left..<right])
                    let trimmed = out[0..., ((start - left) / hopLength)..., 0...]
                    parts.append(trimmed)
                }
                return parts.count == 1 ? parts[0] : MLX.concatenated(parts, axis: 1)
            }
        }

        private static let compiledGelu: @Sendable (MLXArray) -> MLXArray = MLX.compile(shapeless: true) { x in
            gelu(x)
        }

        let acoustic: Branch
        let semantic: Branch
        let computeDType: DType

        func encode(_ waveform: MLXArray) -> MLXArray {
            let wf = (waveform.ndim == 1 ? waveform.expandedDimensions(axis: 0) : waveform).asType(computeDType)
            return acoustic.encode(wf) + semantic.encode(wf)
        }

        private static func extractNorm(_ mod: Module, dtype: DType) -> NormKind? {
            if let rms = mod as? RMSNorm {
                return .rms(weight: rms.weight.asType(dtype), eps: rms.eps)
            }
            if let ln = mod as? LayerNorm {
                return .layer(weight: ln.weight?.asType(dtype), bias: ln.bias?.asType(dtype), eps: ln.eps)
            }
            return nil
        }

        private static func castLinear(_ linear: Linear, dtype: DType, scaleRowsBy gamma: MLXArray? = nil) -> (Linear, MLXArray?) {
            if linear is QuantizedLinear {
                return (linear, gamma?.asType(dtype))
            }
            var w = linear.weight.asType(.float32)
            var b = linear.bias?.asType(.float32)
            if let gamma {
                let g = gamma.asType(.float32)
                w = w * g.reshaped(-1, 1)
                if let existingB = b { b = existingB * g }
            }
            let outW = w.asType(dtype)
            let outB = b?.asType(dtype)
            eval(outW)
            if let outB { eval(outB) }
            return (Linear(weight: outW, bias: outB), nil)
        }

        private static func extractCausalConv(
            _ wrapper: Module,
            dtype: DType,
            depthwise: Bool = false,
            foldGamma: MLXArray? = nil
        ) -> CausalConv? {
            guard let conv = FusedOps.childModule(wrapper, key: "conv") as? Conv1d else { return nil }
            var w = conv.weight.asType(.float32)
            var b = conv.bias?.asType(.float32)
            if let foldGamma {
                let g = foldGamma.asType(.float32)
                w = w * g.reshaped(-1, 1, 1)
                if let existingB = b { b = existingB * g }
            }
            let outW = w.asType(dtype)
            let outB = b?.asType(dtype)
            eval(outW)
            if let outB { eval(outB) }
            let kernelSize = outW.dim(1)
            let groups = depthwise ? outW.dim(0) : conv.groups
            return CausalConv(
                weight: outW,
                bias: outB,
                kernelSize: kernelSize,
                stride: conv.stride,
                groups: groups
            )
        }

        private static func buildBranch(
            tokenizer: Module,
            connector: Module,
            cfg: VibeVoiceTokenizerConfig,
            dtype: DType
        ) -> Branch? {
            guard let enc = FusedOps.childModule(tokenizer, key: "encoder"),
                  let rawDowns = FusedOps.childArray(enc, key: "downsample_layers"),
                  case .array(let stageItems) = enc.children()["stages"],
                  let rawHead = FusedOps.childModule(enc, key: "head"),
                  let fc1 = FusedOps.childModule(connector, key: "fc1") as? Linear,
                  let connNorm = FusedOps.childModule(connector, key: "norm") as? RMSNorm,
                  let fc2 = FusedOps.childModule(connector, key: "fc2") as? Linear,
                  rawDowns.count == stageItems.count else {
                return nil
            }

            var downsamples = [CausalConv]()
            downsamples.reserveCapacity(rawDowns.count)
            for d in rawDowns {
                guard let c = extractCausalConv(d, dtype: dtype) else { return nil }
                downsamples.append(c)
            }

            var stages = [[Block]]()
            stages.reserveCapacity(stageItems.count)
            for stageItem in stageItems {
                guard case .array(let blockItems) = stageItem else { return nil }
                var blocks = [Block]()
                blocks.reserveCapacity(blockItems.count)
                for bItem in blockItems {
                    guard case .value(let blk) = bItem,
                          let normMod = FusedOps.childModule(blk, key: "norm"),
                          let ffnNormMod = FusedOps.childModule(blk, key: "ffn_norm"),
                          let norm = extractNorm(normMod, dtype: dtype),
                          let ffnNorm = extractNorm(ffnNormMod, dtype: dtype),
                          let mixer = FusedOps.childModule(blk, key: "mixer"),
                          let mixerConvWrap = FusedOps.childModule(mixer, key: "conv"),
                          let ffn = FusedOps.childModule(blk, key: "ffn"),
                          let l1 = FusedOps.childModule(ffn, key: "linear1") as? Linear,
                          let l2 = FusedOps.childModule(ffn, key: "linear2") as? Linear else {
                        return nil
                    }
                    let params = blk.parameters()
                    let gamma: MLXArray? = {
                        if case .value(let arr) = params["gamma"] { return arr }
                        return nil
                    }()
                    let ffnGamma: MLXArray? = {
                        if case .value(let arr) = params["ffn_gamma"] { return arr }
                        return nil
                    }()
                    guard let dwConv = extractCausalConv(mixerConvWrap, dtype: dtype, depthwise: true, foldGamma: gamma) else {
                        return nil
                    }
                    let (castL1, _) = castLinear(l1, dtype: dtype)
                    let (castL2, remGamma) = castLinear(l2, dtype: dtype, scaleRowsBy: ffnGamma)
                    let rmsFn: (@Sendable (MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray))?
                    let lnFn: (@Sendable (MLXArray, MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray))?
                    switch ffnNorm {
                    case .rms(_, let eps):
                        rmsFn = FusedOps.makeAddRMSNorm(eps: eps)
                        lnFn = nil
                    case .layer(let w, let b, let eps):
                        rmsFn = nil
                        lnFn = (w != nil && b != nil) ? FusedOps.makeAddLayerNorm(eps: eps) : nil
                    }
                    blocks.append(Block(
                        norm: norm,
                        ffnNorm: ffnNorm,
                        addRMSFn: rmsFn,
                        addLNFn: lnFn,
                        depthwiseConv: dwConv,
                        ffnLinear1: castL1,
                        ffnLinear2: castL2,
                        residualFFNGamma: remGamma
                    ))
                }
                stages.append(blocks)
            }

            let finalNorm = FusedOps.childModule(enc, key: "norm").flatMap { extractNorm($0, dtype: dtype) }
            guard let head = extractCausalConv(rawHead, dtype: dtype) else { return nil }
            let (castFC1, _) = castLinear(fc1, dtype: dtype)
            let (castFC2, _) = castLinear(fc2, dtype: dtype)
            let connW = connNorm.weight.asType(dtype)
            eval(connW)

            let ratios = Array(cfg.encoderRatios.reversed())
            var field = 7
            var hop = 1
            for stage in cfg.encoderDepths.indices {
                if stage > 0 {
                    let ratio = ratios[stage - 1]
                    field += (ratio * 2 - 1) * hop
                    hop *= ratio
                }
                field += cfg.encoderDepths[stage] * 6 * hop
            }
            let receptiveField = field + 6 * hop

            return Branch(
                downsamples: downsamples,
                stages: stages,
                finalNorm: finalNorm,
                head: head,
                fc1: castFC1,
                connNormW: connW,
                connNormEps: connNorm.eps,
                fc2: castFC2,
                hopLength: cfg.hopLength,
                receptiveField: receptiveField
            )
        }

        init?(wrapping model: VibeVoiceASRModel, computeDType: DType) {
            guard let acTok = FusedOps.childModule(model, key: "acoustic_tokenizer"),
                  let acConn = FusedOps.childModule(model, key: "acoustic_connector"),
                  let semTok = FusedOps.childModule(model, key: "semantic_tokenizer"),
                  let semConn = FusedOps.childModule(model, key: "semantic_connector"),
                  let ac = Self.buildBranch(tokenizer: acTok, connector: acConn, cfg: model.config.acousticTokenizerConfig, dtype: computeDType),
                  let sem = Self.buildBranch(tokenizer: semTok, connector: semConn, cfg: model.config.semanticTokenizerConfig, dtype: computeDType) else {
                return nil
            }
            self.acoustic = ac
            self.semantic = sem
            self.computeDType = computeDType
        }
    }

    let model: VibeVoiceASRModel
    let tokenizer: Tokenizers.Tokenizer
    let isStreamingModel: Bool
    let textChunkEndId: Int?
    let eosTokenIDs: Set<Int>

    private let fusedAudioEncoder: FusedVibeVoiceAudioEncoder?
    private let embedTokens: Embedding
    private let lmHead: Linear?
    private let finalNormW: MLXArray
    private let eps: Float
    private let sharedRopeInvFreq: MLXArray?
    private let addRMSNorm: @Sendable (MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray)
    private let layers: [Layer]

    // Pre-embedded static prompt & delimiter tensors (evaluated once at load time).
    let longFormPrefixEmbeds: MLXArray
    let streamingSystemEmbeds: MLXArray
    let speechStartEmbed: MLXArray
    let speechEndEmbed: MLXArray
    let textChunkEndEmbed: MLXArray?

    var layerCount: Int { layers.count }

    init?(wrapping model: VibeVoiceASRModel, tokenizer: Tokenizers.Tokenizer) {
        let qwen2 = model.languageModel
        let inner = qwen2.model
        guard let embed = FusedOps.childModule(inner, key: "embed_tokens") as? Embedding,
              let finalNorm = FusedOps.childModule(inner, key: "norm") as? RMSNorm,
              let rawLayers = FusedOps.childArray(inner, key: "layers"),
              !rawLayers.isEmpty else { return nil }

        let head = FusedOps.childModule(qwen2, key: "lm_head") as? Linear
        let cfg = model.config.decoderConfig
        guard cfg.attentionHeads > 0, cfg.kvHeads > 0, cfg.hiddenSize % cfg.attentionHeads == 0 else {
            return nil
        }
        let headDim = cfg.hiddenSize / cfg.attentionHeads
        let qDim = cfg.attentionHeads * headDim
        let kDim = cfg.kvHeads * headDim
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
                  let rope = (FusedOps.childModule(attn, key: "rope") as? RoPE)
                      ?? (Mirror(reflecting: attn).children.first(where: { $0.label == "rope" })?.value as? RoPE),
                  let gate = FusedOps.childModule(mlp, key: "gate_proj") as? Linear,
                  let up = FusedOps.childModule(mlp, key: "up_proj") as? Linear,
                  let down = FusedOps.childModule(mlp, key: "down_proj") as? Linear,
                  wq.shape.0 == qDim, wk.shape.0 == kDim, wv.shape.0 == kDim,
                  let gateUp = FusedOps.fuse([gate, up]) else {
                return nil
            }
            guard abs(inNorm.eps - epsVal) < 1e-12 && abs(postNorm.eps - epsVal) < 1e-12 else {
                return nil
            }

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
                rope: rope,
                numHeads: cfg.attentionHeads,
                numKvHeads: cfg.kvHeads,
                headDim: headDim,
                scale: pow(Float(headDim), -0.5),
                gateUp: gateUp,
                down: down
            ))
        }

        let startId = tokenizer.convertTokenToId("<|object_ref_start|>") ?? 151646
        let endId = tokenizer.convertTokenToId("<|object_ref_end|>") ?? 151647
        var chunkEnd = tokenizer.convertTokenToId("<|text_chunk_end|>")
        if chunkEnd == nil || chunkEnd == tokenizer.unknownTokenId {
            chunkEnd = Self.extractIntProperty(from: model, named: "textChunkEndId")
        }
        if model.isStreamingModel && chunkEnd == nil { return nil }

        let lfPrefix = "<|im_start|>system\nYou are a helpful assistant that transcribes audio input into text output in JSON format.<|im_end|>\n<|im_start|>user\n<|object_ref_start|>"
        let lfPrefixIDs = tokenizer.encode(text: lfPrefix, addSpecialTokens: false).map(Int32.init)
        guard !lfPrefixIDs.isEmpty else { return nil }

        let stPrompt = "You are a helpful assistant that transcribes audio input into text output. Please transcribe the following audios streamingly with these keys: speaker, content\n"
        let stPromptIDs = tokenizer.encode(text: stPrompt, addSpecialTokens: false).map(Int32.init)
        guard !stPromptIDs.isEmpty else { return nil }

        let lfPrefixEmb = embed(MLXArray(lfPrefixIDs).expandedDimensions(axis: 0))
        let stPromptEmb = embed(MLXArray(stPromptIDs).expandedDimensions(axis: 0))
        let startEmb = embed(MLXArray([Int32(startId)]).reshaped(1, 1))
        let endEmb = embed(MLXArray([Int32(endId)]).reshaped(1, 1))
        let chunkEndEmb = chunkEnd.map { embed(MLXArray([Int32($0)]).reshaped(1, 1)) }
        eval(lfPrefixEmb, stPromptEmb, startEmb, endEmb)
        if let chunkEndEmb { eval(chunkEndEmb) }

        let audioDType: DType = (lfPrefixEmb.dtype == .bfloat16 || lfPrefixEmb.dtype == .float16) ? lfPrefixEmb.dtype : .float32
        let builtAudio = FusedVibeVoiceAudioEncoder(wrapping: model, computeDType: audioDType)
        let sharedInvFreq = extractStandardRoPEInvFreq(from: built[0].rope, headDim: headDim)

        // All layers & static prompt embeddings succeeded: release unfused weights for 0 extra RAM.
        FusedOps.releaseReplaced(replaced)
        Memory.clearCache()

        var stopIDs: Set<Int> = [151643, 151645]
        if let eos = tokenizer.eosTokenId { stopIDs.insert(eos) }

        self.model = model
        self.tokenizer = tokenizer
        self.isStreamingModel = model.isStreamingModel
        self.textChunkEndId = chunkEnd
        self.eosTokenIDs = stopIDs
        self.fusedAudioEncoder = builtAudio
        self.embedTokens = embed
        self.lmHead = head
        self.finalNormW = finalNorm.weight
        self.eps = epsVal
        self.sharedRopeInvFreq = sharedInvFreq
        self.addRMSNorm = FusedOps.makeAddRMSNorm(eps: epsVal)
        self.layers = built
        self.longFormPrefixEmbeds = lfPrefixEmb
        self.streamingSystemEmbeds = stPromptEmb
        self.speechStartEmbed = startEmb
        self.speechEndEmbed = endEmb
        self.textChunkEndEmbed = chunkEndEmb
    }

    /// Zero-sync BF16/FP16 acoustic + semantic speech encoding (falls back to upstream `model.encodeSpeech`).
    func encodeSpeech(_ waveform: MLXArray) -> MLXArray {
        if let fusedAudioEncoder {
            return fusedAudioEncoder.encode(waveform)
        }
        return model.encodeSpeech(waveform)
    }

    var hasFusedAudioEncoder: Bool { fusedAudioEncoder != nil }

    private static func extractIntProperty(from object: Any, named target: String) -> Int? {
        for child in Mirror(reflecting: object).children where child.label == target {
            if let v = child.value as? Int { return v }
        }
        return nil
    }

    func makeCache() -> [any MLXAudioCore.KVCache] {
        (0..<layers.count).map { _ in
            let c = MLXAudioCore.KVCacheSimple()
            c.step = 128
            return c
        }
    }

    /// Applies VibeVoice's exact audio preparation (`normalizeAudio` = -25 dBFS RMS + peak clamp when enabled).
    func prepareAudio24k(_ samples24k: [Float]) -> MLXArray {
        let limit = min(samples24k.count, 59 * 60 * model.sampleRate)
        var mono = MLXArray(limit == samples24k.count ? samples24k : Array(samples24k.prefix(limit))).asType(.float32)
        if model.config.normalizeAudio {
            mono = mono * (pow(Float(10), -25 / 20) / (sqrt(mean(mono * mono)) + 1e-6))
            mono = mono / maximum(abs(mono).max() + 1e-6, MLXArray(Float(1)))
        }
        return mono.expandedDimensions(axis: 0)
    }

    func buildLongFormSuffixEmbeds(durationSeconds: Double) -> MLXArray {
        let length = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), durationSeconds)
        let suffix = "<|object_ref_end|>\nThis is a \(length) seconds audio, please transcribe it with these keys: Start time, End time, Speaker ID, Content<|im_end|>\n<|im_start|>assistant\n"
        let ids = tokenizer.encode(text: suffix, addSpecialTokens: false).map(Int32.init)
        return embedTokens(MLXArray(ids).expandedDimensions(axis: 0))
    }

    private func backbone(inputsEmbeds: MLXArray, cache: [any MLXAudioCore.KVCache]) -> MLXArray {
        var h = inputsEmbeds
        let b = h.dim(0)
        let l = h.dim(1)
        let mask: MLXFast.ScaledDotProductAttentionMaskMode =
            l == 1 ? .none : MLXAudioCore.createAttentionMask(h: h, cache: cache.first)
        var normed = MLXFast.rmsNorm(h, weight: layers[0].inputNormW, eps: eps)

        for i in 0..<layers.count {
            let layer = layers[i]
            let layerCache = cache[i]
            let offset = layerCache.offset

            var q: MLXArray
            var k: MLXArray
            let v: MLXArray
            if let invFreq = sharedRopeInvFreq,
               b == 1,
               let fusedQKV = layer.qkv.projectFused(normed),
               let split = FusedMetalKernels.qkvSplitNormRoPE(
                   fusedQKV,
                   qWeight: nil,
                   kWeight: nil,
                   invFreq: invFreq,
                   offset: offset,
                   eps: eps,
                   numHeads: layer.numHeads,
                   numKvHeads: layer.numKvHeads,
                   headDim: layer.headDim,
                   normFirst: true
               ) {
                (q, k, v) = split
            } else {
                let (qRaw, kRaw, vRaw) = layer.qkv.project(normed)
                if l == 1 {
                    q = qRaw.reshaped(b, layer.numHeads, 1, layer.headDim)
                    k = kRaw.reshaped(b, layer.numKvHeads, 1, layer.headDim)
                    v = vRaw.reshaped(b, layer.numKvHeads, 1, layer.headDim)
                } else {
                    q = qRaw.reshaped(b, l, layer.numHeads, layer.headDim).transposed(0, 2, 1, 3)
                    k = kRaw.reshaped(b, l, layer.numKvHeads, layer.headDim).transposed(0, 2, 1, 3)
                    v = vRaw.reshaped(b, l, layer.numKvHeads, layer.headDim).transposed(0, 2, 1, 3)
                }
                q = layer.rope(q, offset: offset)
                k = layer.rope(k, offset: offset)
            }

            let rawAttn: MLXArray
            if let simple = layerCache as? MLXAudioCore.KVCacheSimple {
                let (ck, cv) = simple.update(keys: k, values: v)
                rawAttn = MLXFast.scaledDotProductAttention(
                    queries: q, keys: ck, values: cv, scale: layer.scale, mask: mask
                )
            } else {
                rawAttn = MLXAudioCore.attentionWithCacheUpdate(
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

    /// Populates KV cache without projecting through the 152k `lm_head`.
    func prefillEmbeddingsOnly(_ embeddings: MLXArray, cache: [any MLXAudioCore.KVCache]) {
        _ = backbone(inputsEmbeds: embeddings, cache: cache)
    }

    /// Prefills embeddings (in bounded chunks if long) and projects ONLY the final token -> greedy token `[1]`.
    func prefillEmbeddingsAndFirstToken(
        _ embeddings: MLXArray,
        cache: [any MLXAudioCore.KVCache],
        prefillStepSize: Int = 1024
    ) -> MLXArray {
        let total = embeddings.dim(1)
        var offset = 0
        while total - offset > prefillStepSize {
            let chunk = embeddings[0..., offset..<(offset + prefillStepSize), 0...]
            _ = backbone(inputsEmbeds: chunk, cache: cache)
            eval(cache)
            offset += prefillStepSize
        }
        let tail = offset == 0 ? embeddings : embeddings[0..., offset..., 0...]
        let hidden = backbone(inputsEmbeds: tail, cache: cache)
        return projectLastToken(hidden)
    }

    /// Single-token fused autoregressive decode step -> greedy next token `[1]`.
    func decodeNextToken(_ tokenArr: MLXArray, cache: [any MLXAudioCore.KVCache]) -> MLXArray {
        let embeds = embedTokens(tokenArr.reshaped(1, 1))
        let hidden = backbone(inputsEmbeds: embeds, cache: cache)
        return projectLastToken(hidden)
    }
}
