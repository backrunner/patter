import Foundation
import MLX
import MLXAudioCore
import MLXAudioSTT
import MLXFast
import MLXNN

/// Zero-extra-RAM fused MLX runner for `VoxtralRealtimeModel` (both 4-bit quantized and FP16 unquantized):
/// 1. Fuses `wq+wk+wv` & `feed_forward_w1+w3` across all 26 decoder layers and `wq+wv` & `w1+w3`
///    across all 32 encoder layers, releasing replaced unfused buffers for 0 MiB extra RAM.
/// 2. Replaces 11-op Swift `voxtralRotateInterleaved` across all 58 layers with single-kernel
///    `MLXFast.RoPE(..., traditional: true)` (native interleaved Metal RoPE).
/// 3. Pre-folds `ada_rms_norm_t_cond` `(1 + adaScale)` directly into `ffn_norm.weight` at load time
///    (eliminating 26 AdaRMSNorm runtime kernels per decode token).
/// 4. Stores sliding-window KV caches directly in SDPA `[1, kvHeads, cap, headDim]` layout (zero transposes
///    on `L == 1` decode) and runs a true 1-step GPU/CPU async decode pipeline inside `StreamSession`.
final class FastVoxtralRunner: @unchecked Sendable {
    private struct EncoderLayer {
        let attnNormW: MLXArray
        let ffnNormW: MLXArray
        let qkv: Linear?      // full fused [wq, wk, wv] via bias alignment
        let qvProj: Linear?   // fallback fused [wq, wv]
        let wq: Linear?
        let wk: Linear?
        let wv: Linear?
        let wo: Linear
        let gateUp: Linear
        let w2: Linear
        let nHeads: Int
        let nKvHeads: Int
        let headDim: Int
        let qDim: Int
        let kDim: Int
        let scale: Float
        let ropeTheta: Float
    }

    private struct DecoderLayer {
        let attnNormW: MLXArray
        let foldedFFNNormW: MLXArray // ffn_norm.weight * (1 + adaScale) pre-folded at load time!
        let qkv: Linear?             // fused [wq, wk, wv]
        let wq: Linear?
        let wk: Linear?
        let wv: Linear?
        let wo: Linear
        let gateUp: Linear
        let w2: Linear
        let nHeads: Int
        let nKvHeads: Int
        let headDim: Int
        let qDim: Int
        let kDim: Int
        let scale: Float
        let ropeTheta: Float
    }

    /// Preallocated SDPA-layout `[1, nKvHeads, capacity, headDim]` sliding-window KV cache.
    final class SlidingKVCache {
        private(set) var keys: MLXArray?
        private(set) var values: MLXArray?
        private(set) var count = 0
        private(set) var positionOffset = 0
        let nKvHeads: Int
        let headDim: Int
        let slidingWindow: Int
        let growBlock: Int

        init(nKvHeads: Int, headDim: Int, slidingWindow: Int, growBlock: Int = 256) {
            self.nKvHeads = nKvHeads
            self.headDim = headDim
            self.slidingWindow = slidingWindow
            self.growBlock = growBlock
        }

        func reset() {
            count = 0
            positionOffset = 0
        }

        /// Appends `newKeys`/`newValues` shaped `[1, nKvHeads, seqLen, headDim]` and returns
        /// the visible sliding-window slice + its absolute starting position.
        func append(keys newK: MLXArray, values newV: MLXArray) -> (keys: MLXArray, values: MLXArray, posOffset: Int) {
            let add = newK.dim(2)
            let dtype = newK.dtype
            let currentCap = keys?.dim(2) ?? 0
            let projected = count + add
            let excess = max(0, projected - slidingWindow)

            if count > slidingWindow && (projected > currentCap || excess > growBlock),
               let k = keys, let v = values {
                let keepStart = count - slidingWindow
                let keptCount = slidingWindow
                k[0..., 0..., 0..<keptCount, 0...] = k[0..., 0..., keepStart..<count, 0...]
                v[0..., 0..., 0..<keptCount, 0...] = v[0..., 0..., keepStart..<count, 0...]
                positionOffset += keepStart
                count = keptCount
            }

            let needed = count + add
            if needed > (keys?.dim(2) ?? 0) {
                let newCap = max(growBlock, ((needed + growBlock - 1) / growBlock) * growBlock)
                let grownK = MLXArray.zeros([1, nKvHeads, newCap, headDim], dtype: dtype)
                let grownV = MLXArray.zeros([1, nKvHeads, newCap, headDim], dtype: dtype)
                if count > 0, let oldK = keys, let oldV = values {
                    grownK[0..., 0..., 0..<count, 0...] = oldK[0..., 0..., 0..<count, 0...]
                    grownV[0..., 0..., 0..<count, 0...] = oldV[0..., 0..., 0..<count, 0...]
                }
                keys = grownK
                values = grownV
            }

            keys![0..., 0..., count..<(count + add), 0...] = newK
            values![0..., 0..., count..<(count + add), 0...] = newV
            count += add

            let winStart = max(0, count - slidingWindow)
            return (
                keys![0..., 0..., winStart..<count, 0...],
                values![0..., 0..., winStart..<count, 0...],
                positionOffset + winStart
            )
        }
    }

    let config: VoxtralRealtimeConfig
    let tokenizer: TekkenTokenizer

    private let conv0: Conv1d
    private let conv1: Conv1d
    private let convDType: DType
    private let encLayers: [EncoderLayer]
    private let encNormW: MLXArray
    private let encNormEps: Float
    private let encInvFreq: MLXArray?
    private let encAddRMSNorm: @Sendable (MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray)
    private let proj0: Linear
    private let proj2: Linear

    private let tokEmbeddings: Embedding
    private let decLayers: [DecoderLayer]
    private let decNormW: MLXArray
    private let decNormEps: Float
    private let decInvFreq: MLXArray?
    private let decAddRMSNorm: @Sendable (MLXArray, MLXArray, MLXArray) -> (MLXArray, MLXArray)

    // Precomputed static DSP & prompt tensors (evaluated once at load time).
    private let hannWindow: MLXArray
    private let melFilterbankT: MLXArray // [nMels, nFft/2 + 1]
    private let promptTextEmbeds: MLXArray // [promptLength, decDim]
    let promptLength: Int
    let nDelayTokens: Int
    let samplesPerToken: Int

    private static let compiledGelu: @Sendable (MLXArray) -> MLXArray = MLX.compile(shapeless: true) { x in
        gelu(x)
    }

    private static let compiledVoxtralLogMel: @Sendable (MLXArray, MLXArray) -> MLXArray = MLX.compile(shapeless: true) { mel, minFloor in
        let clipped = MLX.log10(MLX.maximum(mel, Float(1e-10)))
        return (MLX.maximum(clipped, minFloor) + Float(4.0)) * Float(0.25)
    }

    init?(wrapping model: VoxtralRealtimeModel, tokenizer: TekkenTokenizer) {
        let cfg = model.config
        let encCfg = cfg.encoderArgs
        let decCfg = cfg.decoder
        let audioCfg = cfg.audioEncodingArgs

        guard let encoder = FusedOps.childModule(model, key: "encoder"),
              let decoder = FusedOps.childModule(model, key: "decoder"),
              let c0Wrap = FusedOps.childModule(encoder, key: "conv_layers_0_conv"),
              let c0 = FusedOps.childModule(c0Wrap, key: "conv") as? Conv1d,
              let c1Wrap = FusedOps.childModule(encoder, key: "conv_layers_1_conv"),
              let c1 = FusedOps.childModule(c1Wrap, key: "conv") as? Conv1d,
              let rawEncLayers = FusedOps.childArray(encoder, key: "transformer_layers"),
              let encNorm = FusedOps.childModule(encoder, key: "transformer_norm") as? RMSNorm,
              let p0 = FusedOps.childModule(encoder, key: "audio_language_projection_0") as? Linear,
              let p2 = FusedOps.childModule(encoder, key: "audio_language_projection_2") as? Linear,
              let tokEmb = FusedOps.childModule(decoder, key: "tok_embeddings") as? Embedding,
              let rawDecLayers = FusedOps.childArray(decoder, key: "layers"),
              let decNorm = FusedOps.childModule(decoder, key: "norm") as? RMSNorm,
              !rawEncLayers.isEmpty, !rawDecLayers.isEmpty else {
            return nil
        }

        var replaced = [Linear]()

        // 1. Fuse encoder transformer layers (full [wq, wk, wv] via zero-bias alignment + [w1, w3])
        let encQDim = encCfg.nHeads * encCfg.headDim
        let encKDim = encCfg.nKvHeads * encCfg.headDim
        let encScale = pow(Float(encCfg.headDim), -0.5)
        var builtEnc = [EncoderLayer]()
        builtEnc.reserveCapacity(rawEncLayers.count)

        for blk in rawEncLayers {
            guard let aNorm = FusedOps.childModule(blk, key: "attention_norm") as? RMSNorm,
                  let fNorm = FusedOps.childModule(blk, key: "ffn_norm") as? RMSNorm,
                  let attn = FusedOps.childModule(blk, key: "attention"),
                  let wq = FusedOps.childModule(attn, key: "wq") as? Linear,
                  let wk = FusedOps.childModule(attn, key: "wk") as? Linear,
                  let wv = FusedOps.childModule(attn, key: "wv") as? Linear,
                  let wo = FusedOps.childModule(attn, key: "wo") as? Linear,
                  let w1 = FusedOps.childModule(blk, key: "feed_forward_w1") as? Linear,
                  let w3 = FusedOps.childModule(blk, key: "feed_forward_w3") as? Linear,
                  let w2 = FusedOps.childModule(blk, key: "feed_forward_w2") as? Linear,
                  let gateUp = FusedOps.fuse([w1, w3]) else {
                return nil
            }
            guard abs(aNorm.eps - encNorm.eps) < 1e-12 && abs(fNorm.eps - encNorm.eps) < 1e-12 else {
                return nil
            }
            let qkv = FusedOps.fuseAligningBiases([wq, wk, wv])
            let qv: Linear?
            if qkv != nil {
                qv = nil
                replaced.append(contentsOf: [wq, wk, wv])
            } else {
                qv = FusedOps.fuse([wq, wv])
                if qv != nil { replaced.append(contentsOf: [wq, wv]) }
            }
            replaced.append(contentsOf: [w1, w3])
            builtEnc.append(EncoderLayer(
                attnNormW: aNorm.weight,
                ffnNormW: fNorm.weight,
                qkv: qkv,
                qvProj: qv,
                wq: (qkv == nil && qv == nil) ? wq : nil,
                wk: qkv == nil ? wk : nil,
                wv: (qkv == nil && qv == nil) ? wv : nil,
                wo: wo,
                gateUp: gateUp,
                w2: w2,
                nHeads: encCfg.nHeads,
                nKvHeads: encCfg.nKvHeads,
                headDim: encCfg.headDim,
                qDim: encQDim,
                kDim: encKDim,
                scale: encScale,
                ropeTheta: encCfg.ropeTheta
            ))
        }

        // 2. Precompute AdaRMSNorm delay conditioning & fuse decoder layers (wq+wk+wv, w1+w3, folded ffnNormW)
        let samplesPerTok = Int(Float(audioCfg.samplingRate) / audioCfg.frameRate)
        let delayLen = Int(Double(cfg.transcriptionDelayMs) / 1000.0 * Double(audioCfg.samplingRate))
        let delayTokens = Self.numAudioTokens(delayLen, hop: audioCfg.hopLength, perTok: samplesPerTok / audioCfg.hopLength)

        let tCond: MLXArray = {
            let half = decCfg.dim / 2
            let invFreq = MLX.exp(-log(Float(10_000.0)) * MLXArray(0..<half).asType(.float32) / Float(half))
            let emb = Float(delayTokens) * invFreq
            return MLX.concatenated([MLX.cos(emb), MLX.sin(emb)], axis: 0)
        }()

        let decQDim = decCfg.nHeads * decCfg.headDim
        let decKDim = decCfg.nKvHeads * decCfg.headDim
        let decScale = pow(Float(decCfg.headDim), -0.5)
        var builtDec = [DecoderLayer]()
        builtDec.reserveCapacity(rawDecLayers.count)

        for blk in rawDecLayers {
            guard let aNorm = FusedOps.childModule(blk, key: "attention_norm") as? RMSNorm,
                  let fNorm = FusedOps.childModule(blk, key: "ffn_norm") as? RMSNorm,
                  let attn = FusedOps.childModule(blk, key: "attention"),
                  let wq = FusedOps.childModule(attn, key: "wq") as? Linear,
                  let wk = FusedOps.childModule(attn, key: "wk") as? Linear,
                  let wv = FusedOps.childModule(attn, key: "wv") as? Linear,
                  let wo = FusedOps.childModule(attn, key: "wo") as? Linear,
                  let w1 = FusedOps.childModule(blk, key: "feed_forward_w1") as? Linear,
                  let w3 = FusedOps.childModule(blk, key: "feed_forward_w3") as? Linear,
                  let w2 = FusedOps.childModule(blk, key: "feed_forward_w2") as? Linear,
                  let gateUp = FusedOps.fuse([w1, w3]) else {
                return nil
            }
            guard abs(aNorm.eps - decNorm.eps) < 1e-12 && abs(fNorm.eps - decNorm.eps) < 1e-12 else {
                return nil
            }

            // Pre-fold `1 + adaUp(gelu(adaDown(tCond)))` directly into `ffn_norm.weight`!
            var foldedFFNW = fNorm.weight
            if let ada = FusedOps.childModule(blk, key: "ada_rms_norm_t_cond"),
               let adaDown = FusedOps.childModule(ada, key: "ada_down") as? Linear,
               let adaUp = FusedOps.childModule(ada, key: "ada_up") as? Linear {
                let scale = adaUp(gelu(adaDown(tCond)))
                foldedFFNW = (fNorm.weight.asType(.float32) * (1.0 + scale.asType(.float32))).asType(fNorm.weight.dtype)
                eval(foldedFFNW)
            }

            let qkv = FusedOps.fuseAligningBiases([wq, wk, wv])
            if qkv != nil { replaced.append(contentsOf: [wq, wk, wv]) }
            replaced.append(contentsOf: [w1, w3])

            builtDec.append(DecoderLayer(
                attnNormW: aNorm.weight,
                foldedFFNNormW: foldedFFNW,
                qkv: qkv,
                wq: qkv == nil ? wq : nil,
                wk: qkv == nil ? wk : nil,
                wv: qkv == nil ? wv : nil,
                wo: wo,
                gateUp: gateUp,
                w2: w2,
                nHeads: decCfg.nHeads,
                nKvHeads: decCfg.nKvHeads,
                headDim: decCfg.headDim,
                qDim: decQDim,
                kDim: decKDim,
                scale: decScale,
                ropeTheta: decCfg.ropeTheta
            ))
        }

        // 3. Precompute Mel filterbank, periodic Hann window, and static prompt token embeddings
        let n = MLXArray(0..<audioCfg.windowSize).asType(.float32)
        let hann = 0.5 * (1.0 - MLX.cos((2.0 * Float.pi * n) / Float(audioCfg.windowSize)))
        let melFB = MLXAudioCore.melFilters(
            sampleRate: audioCfg.samplingRate,
            nFft: audioCfg.windowSize,
            nMels: audioCfg.numMelBins,
            fMin: 0,
            fMax: 8000,
            norm: "slaney",
            melScale: .slaney
        ).asType(.float32).transposed(1, 0)

        let promptLen = 1 + cfg.nLeftPadTokens + delayTokens
        let promptIDs = [cfg.bosTokenId] + Array(repeating: cfg.streamingPadTokenId, count: cfg.nLeftPadTokens + delayTokens)
        let promptEmb = tokEmb(MLXArray(promptIDs.map(Int32.init)))
        eval(hann, melFB, promptEmb)

        let precomputedEncInvFreq: MLXArray? = (encCfg.headDim == 64 || encCfg.headDim == 128 || encCfg.headDim == 256)
            ? FusedMetalKernels.makeInvFreq(headDim: encCfg.headDim, base: encCfg.ropeTheta)
            : nil
        let precomputedDecInvFreq: MLXArray? = (decCfg.headDim == 64 || decCfg.headDim == 128 || decCfg.headDim == 256)
            ? FusedMetalKernels.makeInvFreq(headDim: decCfg.headDim, base: decCfg.ropeTheta)
            : nil

        // All layers succeeded: release replaced unfused weights for 0 extra steady-state RAM.
        FusedOps.releaseReplaced(replaced)
        Memory.clearCache()

        self.config = cfg
        self.tokenizer = tokenizer
        self.conv0 = c0
        self.conv1 = c1
        self.convDType = c0.weight.dtype
        self.encLayers = builtEnc
        self.encNormW = encNorm.weight
        self.encNormEps = encNorm.eps
        self.encInvFreq = precomputedEncInvFreq
        self.encAddRMSNorm = FusedOps.makeAddRMSNorm(eps: encNorm.eps)
        self.proj0 = p0
        self.proj2 = p2
        self.tokEmbeddings = tokEmb
        self.decLayers = builtDec
        self.decNormW = decNorm.weight
        self.decNormEps = decNorm.eps
        self.decInvFreq = precomputedDecInvFreq
        self.decAddRMSNorm = FusedOps.makeAddRMSNorm(eps: decNorm.eps)
        self.hannWindow = hann
        self.melFilterbankT = melFB
        self.promptTextEmbeds = promptEmb
        self.promptLength = promptLen
        self.nDelayTokens = delayTokens
        self.samplesPerToken = samplesPerTok
    }

    static func numAudioTokens(_ audioLength: Int, hop: Int = 160, perTok: Int = 8) -> Int {
        let frames: Int
        if audioLength % hop != 0 {
            frames = Int(ceil(Double(audioLength) / Double(hop) - 1.0))
        } else {
            frames = audioLength / hop
        }
        return Int(ceil(Double(frames) / Double(perTok)))
    }

    fileprivate func computeMelColumns(frames: MLXArray) -> MLXArray {
        let windowed = frames * hannWindow.expandedDimensions(axis: 0)
        let spectrum = MLXFFT.rfft(windowed, axis: -1)
        let magnitudes = MLX.abs(spectrum).square().transposed(1, 0)
        let melSpec = MLX.matmul(melFilterbankT, magnitudes)
        let minFloor = MLXArray(config.audioEncodingArgs.globalLogMelMax - 8.0)
        return Self.compiledVoxtralLogMel(melSpec, minFloor)
    }

    fileprivate func convStemStep(
        _ mel: MLXArray,
        conv1Carry: inout MLXArray?,
        conv2Carry: inout MLXArray?
    ) -> MLXArray {
        guard mel.dim(1) > 0 else {
            return MLXArray.zeros([0, config.encoderArgs.dim], dtype: convDType)
        }
        let x = mel.asType(convDType).transposed(1, 0).expandedDimensions(axis: 0) // [1, nNew, nMels]
        let c1Carry = conv1Carry ?? MLXArray.zeros([1, 2, x.dim(2)], dtype: convDType)
        let in1 = MLX.concatenated([c1Carry, x], axis: 1)
        conv1Carry = in1[0..., (in1.dim(1) - 2)..., 0...]
        let h1 = Self.compiledGelu(conv0(in1))

        let c2Carry = conv2Carry ?? MLXArray.zeros([1, 1, config.encoderArgs.dim], dtype: convDType)
        let in2 = MLX.concatenated([c2Carry, h1], axis: 1)
        let n2 = in2.dim(1)
        if n2 < 3 {
            conv2Carry = in2
            return MLXArray.zeros([0, config.encoderArgs.dim], dtype: convDType)
        }
        let nOut = (n2 - 3) / 2 + 1
        let consumed = nOut * 2
        let h2 = Self.compiledGelu(conv1(in2[0..., 0..<(consumed + 1), 0...]))
        conv2Carry = in2[0..., consumed..., 0...]
        return h2.squeezed(axis: 0) // [nOut, encDim]
    }

    /// Incremental encoder block pass with fused QV + fused GateUp + native single-kernel `MLXFast.RoPE(traditional: true)`.
    fileprivate func encodeIncrementalBlock(
        _ block: MLXArray,
        startPos: Int,
        caches: [SlidingKVCache]
    ) -> MLXArray {
        let seqLen = block.dim(0)
        let encSW = config.encoderArgs.slidingWindow
        let cachedBefore = caches[0].count
        let kvLen = min(encSW, cachedBefore + seqLen)
        let posOffset = max(0, cachedBefore + seqLen - encSW)

        let maskMode: MLXFast.ScaledDotProductAttentionMaskMode
        if seqLen == 1 {
            maskMode = .none
        } else if cachedBefore == 0 && seqLen <= encSW {
            maskMode = .causal
        } else {
            let qPos = MLXArray(startPos..<(startPos + seqLen)).asType(.int32).expandedDimensions(axis: 1)
            let kPos = MLXArray(posOffset..<(posOffset + kvLen)).asType(.int32).expandedDimensions(axis: 0)
            let allowed = MLX.logicalAnd(kPos .<= qPos, kPos .>= (qPos - Int32(encSW - 1)))
            maskMode = .array(MLX.where(allowed, Float(0.0), Float(-1e9)).asType(block.dtype))
        }

        var h = block
        var normed = MLXFast.rmsNorm(h, weight: encLayers[0].attnNormW, eps: encNormEps)

        for i in 0..<encLayers.count {
            let layer = encLayers[i]
            let q4: MLXArray
            let k4: MLXArray
            let v4: MLXArray
            if let qkv = layer.qkv,
               let invFreq = encInvFreq,
               let split = FusedMetalKernels.qkvSplitNormRoPE(
                   qkv(normed).expandedDimensions(axis: 0),
                   qWeight: nil,
                   kWeight: nil,
                   invFreq: invFreq,
                   offset: startPos,
                   eps: encNormEps,
                   numHeads: layer.nHeads,
                   numKvHeads: layer.nKvHeads,
                   headDim: layer.headDim,
                   normFirst: true,
                   traditional: true
               ) {
                (q4, k4, v4) = split
            } else {
                let qRaw: MLXArray
                let kRaw: MLXArray
                let vRaw: MLXArray
                if let qkv = layer.qkv {
                    let qkvOut = qkv(normed)
                    qRaw = qkvOut[0..., 0..<layer.qDim]
                    kRaw = qkvOut[0..., layer.qDim..<(layer.qDim + layer.kDim)]
                    vRaw = qkvOut[0..., (layer.qDim + layer.kDim)...]
                } else if let qv = layer.qvProj, let wk = layer.wk {
                    let qvOut = qv(normed)
                    qRaw = qvOut[0..., 0..<layer.qDim]
                    kRaw = wk(normed)
                    vRaw = qvOut[0..., layer.qDim...]
                } else {
                    qRaw = layer.wq!(normed)
                    kRaw = layer.wk!(normed)
                    vRaw = layer.wv!(normed)
                }
                q4 = MLXFast.RoPE(
                    qRaw.reshaped(1, seqLen, layer.nHeads, layer.headDim).transposed(0, 2, 1, 3),
                    dimensions: layer.headDim, traditional: true, base: layer.ropeTheta, scale: 1.0, offset: startPos
                )
                k4 = MLXFast.RoPE(
                    kRaw.reshaped(1, seqLen, layer.nKvHeads, layer.headDim).transposed(0, 2, 1, 3),
                    dimensions: layer.headDim, traditional: true, base: layer.ropeTheta, scale: 1.0, offset: startPos
                )
                v4 = vRaw.reshaped(1, seqLen, layer.nKvHeads, layer.headDim).transposed(0, 2, 1, 3)
            }

            let win = caches[i].append(keys: k4, values: v4)
            let attn = MLXFast.scaledDotProductAttention(
                queries: q4, keys: win.keys, values: win.values, scale: layer.scale, mask: maskMode
            ).transposed(0, 2, 1, 3).reshaped(seqLen, layer.qDim)

            let rAttn = layer.wo(attn)
            let (hAfterAttn, ffnNormed) = encAddRMSNorm(h, rAttn, layer.ffnNormW)
            let mlpOut = layer.w2(FusedOps.gateUpSwiglu(layer.gateUp(ffnNormed)))

            if i + 1 < encLayers.count {
                let (hNext, nextNormed) = encAddRMSNorm(hAfterAttn, mlpOut, encLayers[i + 1].attnNormW)
                h = hNext
                normed = nextNormed
            } else {
                let (hFinal, finalNormed) = encAddRMSNorm(hAfterAttn, mlpOut, encNormW)
                h = hFinal
                normed = finalNormed
            }
        }
        return normed
    }

    fileprivate func downsampleAndProject(_ encOut: MLXArray) -> MLXArray {
        let ds = config.encoderArgs.downsampleFactor
        let nTokens = encOut.dim(0) / ds
        let reshaped = encOut[0..<(nTokens * ds), 0...].reshaped(nTokens, config.encoderArgs.dim * ds)
        return proj2(Self.compiledGelu(proj0(reshaped)))
    }

    /// Fused 26-layer decoder forward pass with:
    /// - fused QKV, fused GateUp+SwiGLU, pre-folded AdaRMSNorm into `foldedFFNNormW`
    /// - single-kernel `MLXFast.RoPE(..., traditional: true)`
    /// - zero-transpose `L == 1` SDPA + last-token-only tied `lm_head` -> greedy next token `[1]`
    fileprivate func decodeAndArgMax(
        _ embeds: MLXArray,
        startPos: Int,
        caches: [SlidingKVCache]
    ) -> MLXArray {
        let seqLen = embeds.dim(0)
        let decSW = config.decoder.slidingWindow

        let maskMode: MLXFast.ScaledDotProductAttentionMaskMode
        if seqLen == 1 {
            maskMode = .none
        } else if caches[0].count == 0 && seqLen <= decSW {
            maskMode = .causal
        } else {
            let projectedOffset = max(0, caches[0].positionOffset + max(0, caches[0].count + seqLen - decSW))
            let kvLen = min(decSW, caches[0].count + seqLen)
            let qPos = MLXArray(startPos..<(startPos + seqLen)).asType(.int32).expandedDimensions(axis: 1)
            let kPos = MLXArray(projectedOffset..<(projectedOffset + kvLen)).asType(.int32).expandedDimensions(axis: 0)
            let allowed = MLX.logicalAnd(kPos .<= qPos, kPos .>= (qPos - Int32(decSW - 1)))
            maskMode = .array(MLX.where(allowed, Float(0.0), Float(-1e9)).asType(embeds.dtype))
        }

        var h = embeds
        var normed = MLXFast.rmsNorm(h, weight: decLayers[0].attnNormW, eps: decNormEps)

        for i in 0..<decLayers.count {
            let layer = decLayers[i]
            let q4: MLXArray
            let k4: MLXArray
            let v4: MLXArray
            if let qkv = layer.qkv,
               let invFreq = decInvFreq,
               let split = FusedMetalKernels.qkvSplitNormRoPE(
                   qkv(normed).expandedDimensions(axis: 0),
                   qWeight: nil,
                   kWeight: nil,
                   invFreq: invFreq,
                   offset: startPos,
                   eps: decNormEps,
                   numHeads: layer.nHeads,
                   numKvHeads: layer.nKvHeads,
                   headDim: layer.headDim,
                   normFirst: true,
                   traditional: true
               ) {
                (q4, k4, v4) = split
            } else {
                let qRaw: MLXArray
                let kRaw: MLXArray
                let vRaw: MLXArray
                if let qkv = layer.qkv {
                    let qkvOut = qkv(normed)
                    qRaw = qkvOut[0..., 0..<layer.qDim]
                    kRaw = qkvOut[0..., layer.qDim..<(layer.qDim + layer.kDim)]
                    vRaw = qkvOut[0..., (layer.qDim + layer.kDim)...]
                } else {
                    qRaw = layer.wq!(normed)
                    kRaw = layer.wk!(normed)
                    vRaw = layer.wv!(normed)
                }
                if seqLen == 1 {
                    q4 = MLXFast.RoPE(
                        qRaw.reshaped(1, layer.nHeads, 1, layer.headDim),
                        dimensions: layer.headDim, traditional: true, base: layer.ropeTheta, scale: 1.0, offset: startPos
                    )
                    k4 = MLXFast.RoPE(
                        kRaw.reshaped(1, layer.nKvHeads, 1, layer.headDim),
                        dimensions: layer.headDim, traditional: true, base: layer.ropeTheta, scale: 1.0, offset: startPos
                    )
                    v4 = vRaw.reshaped(1, layer.nKvHeads, 1, layer.headDim)
                } else {
                    q4 = MLXFast.RoPE(
                        qRaw.reshaped(1, seqLen, layer.nHeads, layer.headDim).transposed(0, 2, 1, 3),
                        dimensions: layer.headDim, traditional: true, base: layer.ropeTheta, scale: 1.0, offset: startPos
                    )
                    k4 = MLXFast.RoPE(
                        kRaw.reshaped(1, seqLen, layer.nKvHeads, layer.headDim).transposed(0, 2, 1, 3),
                        dimensions: layer.headDim, traditional: true, base: layer.ropeTheta, scale: 1.0, offset: startPos
                    )
                    v4 = vRaw.reshaped(1, seqLen, layer.nKvHeads, layer.headDim).transposed(0, 2, 1, 3)
                }
            }

            let win = caches[i].append(keys: k4, values: v4)
            let rawAttn = MLXFast.scaledDotProductAttention(
                queries: q4, keys: win.keys, values: win.values, scale: layer.scale, mask: maskMode
            )
            let attnOut = seqLen == 1
                ? rawAttn.reshaped(1, layer.qDim)
                : rawAttn.transposed(0, 2, 1, 3).reshaped(seqLen, layer.qDim)

            let rAttn = layer.wo(attnOut)
            let (hAfterAttn, ffnNormed) = decAddRMSNorm(h, rAttn, layer.foldedFFNNormW)
            let mlpOut = layer.w2(FusedOps.gateUpSwiglu(layer.gateUp(ffnNormed)))

            if i + 1 < decLayers.count {
                let (hNext, nextNormed) = decAddRMSNorm(hAfterAttn, mlpOut, decLayers[i + 1].attnNormW)
                h = hNext
                normed = nextNormed
            } else {
                let (hFinal, finalNormed) = decAddRMSNorm(hAfterAttn, mlpOut, decNormW)
                h = hFinal
                normed = finalNormed
            }
        }

        let lastRow = seqLen == 1 ? normed : normed[(seqLen - 1)..<seqLen, 0...]
        return tokEmbeddings.asLinear(lastRow).argMax(axis: -1) // [1]
    }

    fileprivate func embedTokenTensor(_ tokenArr: MLXArray) -> MLXArray {
        tokEmbeddings(tokenArr.reshaped(1)) // [1, dim]
    }

    func makeStreamSession(maxTokens: Int = 1024) -> FastVoxtralStreamSession {
        FastVoxtralStreamSession(runner: self, maxTokens: maxTokens)
    }

    fileprivate func makeEncoderCaches() -> [SlidingKVCache] {
        let e = config.encoderArgs
        return (0..<encLayers.count).map { _ in
            SlidingKVCache(nKvHeads: e.nKvHeads, headDim: e.headDim, slidingWindow: e.slidingWindow, growBlock: 256)
        }
    }

    fileprivate func makeDecoderCaches() -> [SlidingKVCache] {
        let d = config.decoder
        return (0..<decLayers.count).map { _ in
            SlidingKVCache(nKvHeads: d.nKvHeads, headDim: d.headDim, slidingWindow: d.slidingWindow, growBlock: 256)
        }
    }

    fileprivate var staticPromptEmbeds: MLXArray { promptTextEmbeds }
}

/// True O(1) incremental online streaming session backed by `FastVoxtralRunner` with
/// fused QKV/SwiGLU, pre-folded AdaRMSNorm, `MLXFast.RoPE(traditional: true)`, and 1-step async GPU/CPU decode.
final class FastVoxtralStreamSession {
    private let runner: FastVoxtralRunner
    private let maxTokens: Int
    private let frozenGuardTokens = 1

    private var melCarry: [Float]
    private var realSamplesFed = 0
    private var flushed = false
    private var conv1Carry: MLXArray?
    private var conv2Carry: MLXArray?
    private var convRows: MLXArray?
    private var convRowsDropped = 0

    private let encCaches: [FastVoxtralRunner.SlidingKVCache]
    private var encBlockBase = 0
    private var encConsumed = 0

    private var adapterBuf: MLXArray?
    private var adapterRowsDropped = 0

    private let decCaches: [FastVoxtralRunner.SlidingKVCache]
    private var pendingTokenArr: MLXArray?
    private var decPos = 0
    private var prefilled = false
    private(set) var isFinished = false

    private var generated = [Int]()
    private var rawBytes = [UInt8]()

    init(runner: FastVoxtralRunner, maxTokens: Int = 1024) {
        self.runner = runner
        self.maxTokens = maxTokens
        let a = runner.config.audioEncodingArgs
        let leftPadSamples = runner.config.nLeftPadTokens * runner.samplesPerToken
        self.melCarry = [Float](repeating: 0, count: a.windowSize / 2 + leftPadSamples)
        self.encCaches = runner.makeEncoderCaches()
        self.decCaches = runner.makeDecoderCaches()
    }

    var text: String {
        String(decoding: rawBytes, as: UTF8.self)
    }

    @discardableResult
    func step(_ samples: [Float], onPartial: ((String) -> Void)? = nil) -> String {
        guard !isFinished, !flushed, !samples.isEmpty else { return "" }
        return advance(newSamples: samples, final: false, onPartial: onPartial)
    }

    @discardableResult
    func finish(onPartial: ((String) -> Void)? = nil) -> String {
        guard !isFinished else { return "" }
        return advance(newSamples: [], final: true, onPartial: onPartial)
    }

    private func advance(newSamples: [Float], final: Bool, onPartial: ((String) -> Void)?) -> String {
        let cfg = runner.config
        let a = cfg.audioEncodingArgs
        let ds = cfg.encoderArgs.downsampleFactor
        let spt = runner.samplesPerToken

        realSamplesFed += newSamples.count
        var toAppend = newSamples
        if final && !flushed {
            let alignPad = (spt - realSamplesFed % spt) % spt
            let rightPad = ((runner.nDelayTokens + 1) + 10) * spt
            let tailPad = a.windowSize - a.hopLength - a.windowSize / 2
            toAppend.append(contentsOf: repeatElement(Float(0), count: alignPad + rightPad + tailPad))
            flushed = true
        }

        // 1. Incremental Mel + Causal Conv stem
        melCarry.append(contentsOf: toAppend)
        if melCarry.count >= a.windowSize {
            let nFrames = 1 + (melCarry.count - a.windowSize) / a.hopLength
            let framed = MLXArray(Array(melCarry[0..<((nFrames - 1) * a.hopLength + a.windowSize)]))
            melCarry.removeFirst(nFrames * a.hopLength)
            let frames = asStrided(framed, [nFrames, a.windowSize], strides: [a.hopLength, 1], offset: 0)
            let melCols = runner.computeMelColumns(frames: frames)
            if melCols.dim(1) > 0 {
                let rows = runner.convStemStep(melCols, conv1Carry: &conv1Carry, conv2Carry: &conv2Carry)
                if rows.dim(0) > 0 {
                    convRows = convRows == nil ? rows : MLX.concatenated([convRows!, rows], axis: 0)
                }
            }
        }

        let convRowCount = convRowsDropped + (convRows?.dim(0) ?? 0)
        let realRegion = cfg.nLeftPadTokens + FastVoxtralRunner.numAudioTokens(realSamplesFed, hop: a.hopLength, perTok: spt / a.hopLength)
        let emitLimit = final ? convRowCount / ds : max(0, realRegion - frozenGuardTokens)
        let convFreeze = min(convRowCount / ds, emitLimit) * ds

        // 2. Incremental fused encoder across sliding-window blocks
        let ranEncoder = convFreeze > encConsumed && convRows != nil
        if convFreeze > encConsumed, let convRows {
            let sw = cfg.encoderArgs.slidingWindow
            var pieces = [MLXArray]()
            while encConsumed < convFreeze {
                let blockEnd = encBlockBase + sw
                let end = min(convFreeze, blockEnd)
                let block = convRows[(encConsumed - convRowsDropped)..<(end - convRowsDropped), 0...]
                let relStart = encConsumed - encBlockBase
                pieces.append(runner.encodeIncrementalBlock(block, startPos: relStart, caches: encCaches))
                encConsumed = end
                if encConsumed == blockEnd {
                    encCaches.forEach { $0.reset() }
                    encBlockBase = blockEnd
                }
            }
            if !pieces.isEmpty {
                let newEnc = pieces.count == 1 ? pieces[0] : MLX.concatenated(pieces, axis: 0)
                let projRows = runner.downsampleAndProject(newEnc)
                adapterBuf = adapterBuf == nil ? projRows : MLX.concatenated([adapterBuf!, projRows], axis: 0)
            }
        }

        // Trim consumed tails & freeze carried state so lazy graph never grows unbounded.
        if let rows = convRows, encConsumed > convRowsDropped {
            let drop = encConsumed - convRowsDropped
            convRows = drop < rows.dim(0) ? rows[drop..., 0...].contiguous() : nil
            convRowsDropped = encConsumed
        }
        if let adapter = adapterBuf, decPos > adapterRowsDropped {
            let drop = decPos - adapterRowsDropped
            adapterBuf = drop < adapter.dim(0) ? adapter[drop..., 0...].contiguous() : nil
            adapterRowsDropped = decPos
        }

        var freezeList = [MLXArray]()
        if let convRows { freezeList.append(convRows) }
        if let c1 = conv1Carry { freezeList.append(c1) }
        if let c2 = conv2Carry { freezeList.append(c2) }
        if let adapterBuf { freezeList.append(adapterBuf) }
        if ranEncoder {
            for c in encCaches {
                if let k = c.keys, let v = c.values { freezeList.append(k); freezeList.append(v) }
            }
        }
        if !freezeList.isEmpty { eval(freezeList) }

        guard let adapter = adapterBuf else {
            if final { Memory.clearCache() }
            return ""
        }

        // 3. Prefill prompt once enough adapter rows exist
        if !prefilled, adapter.dim(0) >= runner.promptLength {
            let prefixEmbeds = adapter[0..<runner.promptLength, 0...] + runner.staticPromptEmbeds
            let firstTok = runner.decodeAndArgMax(prefixEmbeds, startPos: 0, caches: decCaches)
            asyncEval(firstTok)
            pendingTokenArr = firstTok
            decPos = runner.promptLength
            prefilled = true
        }

        guard prefilled else { return "" }

        // 4. True 1-step GPU/CPU async decode loop!
        let maxPos = min(emitLimit, adapterRowsDropped + adapter.dim(0))
        let bytesStart = rawBytes.count
        var lastEmitCount = generated.count

        while decPos < maxPos {
            guard let curTokArr = pendingTokenArr else { break }

            // Submit step t+1 directly from GPU tensor `curTokArr` BEFORE reading step t on CPU!
            let nextTokArr: MLXArray?
            let willAdvance = (decPos + 1 < maxPos)
            if willAdvance {
                let tokEmb = runner.embedTokenTensor(curTokArr)
                let inputEmb: MLXArray
                let rowIdx = decPos - adapterRowsDropped
                if rowIdx >= 0 && rowIdx < adapter.dim(0) {
                    inputEmb = adapter[rowIdx..<(rowIdx + 1), 0...] + tokEmb
                } else {
                    inputEmb = tokEmb
                }
                let next = runner.decodeAndArgMax(inputEmb, startPos: decPos, caches: decCaches)
                asyncEval(next)
                nextTokArr = next
            } else {
                nextTokArr = nil
            }

            let token = curTokArr.item(Int.self)
            if token == cfg.eosTokenId || generated.count >= maxTokens {
                if let nextTokArr { eval(nextTokArr) }
                pendingTokenArr = nil
                isFinished = true
                break
            }

            generated.append(token)
            rawBytes.append(contentsOf: runner.tokenizer.tokenBytes(for: token))

            if let onPartial, lastEmitCount == 0 || generated.count - lastEmitCount >= 3 {
                let current = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !current.isEmpty {
                    lastEmitCount = generated.count
                    onPartial(current)
                }
            }

            if let nextTokArr {
                pendingTokenArr = nextTokArr
                decPos += 1
            } else {
                // Reached current chunk boundary: advance once more so pendingTokenArr is ready for next step()!
                let tokEmb = runner.embedTokenTensor(curTokArr)
                let rowIdx = decPos - adapterRowsDropped
                let inputEmb = (rowIdx >= 0 && rowIdx < adapter.dim(0))
                    ? adapter[rowIdx..<(rowIdx + 1), 0...] + tokEmb
                    : tokEmb
                let next = runner.decodeAndArgMax(inputEmb, startPos: decPos, caches: decCaches)
                asyncEval(next)
                pendingTokenArr = next
                decPos += 1
            }

            if generated.count % 256 == 0 {
                Memory.clearCache()
            }
        }

        if final { Memory.clearCache() }
        if rawBytes.count > bytesStart {
            return String(decoding: rawBytes[bytesStart...], as: UTF8.self)
        }
        return ""
    }
}
