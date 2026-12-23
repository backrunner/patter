import Foundation
import MLX
import MLXAudioCore
import MLXAudioVAD
import MLXFast
import MLXNN

struct SpeakerTurn: Encodable, Sendable {
    let start, end: Double
    let speakers: [Int]
    let text: String
    let language: String?
    var languages: [String]?
    var translation: String?
}

/// Zero-extra-RAM fused & synchronous runner for `SortformerModel` (`sortformer-v21` / `v1`):
/// 1. Caches Slaney Mel filterbank + center-padded Hann window once (eliminating per-call rebuild).
/// 2. Eliminates mid-graph GPU->CPU `.item()` sync in `ConvSubsampling` and `Task.detached` continuation hops.
/// 3. Fuses `[q_proj, k_proj, v_proj]`, folds `BatchNorm1d` into compiled `foldedBNSiLU`, compiles `GLU`,
///    and removes 68 redundant 4D transposes across all 17 `ConformerLayer`s.
/// 4. Fuses `[q_proj, k_proj, v_proj]`, runs single-pass `FusedMetalKernels.qkvSplitTranspose` +
///    unmasked `MLXFast.scaledDotProductAttention(..., mask: .none)` + compiled `addLayerNorm` across all 18 `TransformerEncoderLayer`s.
/// 5. Preserves exact streaming FIFO + AOSC state compression via `SortformerModel.compressSpeakerCache`.
final class FastSortformerRunner {
    struct State {
        var spkcache: MLXArray
        var spkcachePreds: MLXArray
        var fifo: MLXArray
        var fifoPreds: MLXArray
        var framesProcessed: Int
        var meanSilEmb: MLXArray
        var nSilFrames: MLXArray

        var spkcacheLen: Int { spkcache.dim(1) }
        var fifoLen: Int { fifo.dim(1) }
    }

    private struct FastSubsampling {
        let l0: Conv2d
        let l2: Conv2d
        let l3: Conv2d
        let l5: Conv2d
        let l6: Conv2d
        let linear: Linear

        func encode(_ x: MLXArray, melFrames: Int) -> (MLXArray, Int) {
            var h = x.transposed(0, 2, 1).expandedDimensions(axis: -1)
            h = FastSortformerRunner.compiledReLU(l0(h))
            h = FastSortformerRunner.compiledReLU(l3(l2(h)))
            h = FastSortformerRunner.compiledReLU(l6(l5(h)))
            let (b, t, f, c) = (h.dim(0), h.dim(1), h.dim(2), h.dim(3))
            h = linear(h.transposed(0, 1, 3, 2).reshaped(b, t, c * f))

            var diarLen = melFrames
            for _ in 0..<3 {
                diarLen = diarLen > 0 ? ((diarLen - 1) / 2 + 1) : 0
            }
            return (h, min(diarLen, t))
        }
    }

    private struct FastConformerLayer {
        let nff1W: MLXArray?
        let nff1B: MLXArray?
        let nff1Eps: Float
        let ff1L1: Linear
        let ff1L2: Linear

        let nsaW: MLXArray?
        let nsaB: MLXArray?
        let nsaEps: Float
        let qkvProj: Linear
        let oProj: Linear
        let relKProj: Linear
        let biasU4D: MLXArray // [1, h, 1, dK]
        let biasV4D: MLXArray // [1, h, 1, dK]
        let numHeads: Int
        let headDim: Int
        let invSqrtDK: Float

        let nconvW: MLXArray?
        let nconvB: MLXArray?
        let nconvEps: Float
        let pw1Lin: Linear?
        let pw1: Conv1d
        let dw: Conv1d
        let bnScale: MLXArray
        let bnShift: MLXArray
        let pw2Lin: Linear?
        let pw2: Conv1d

        let nff2W: MLXArray?
        let nff2B: MLXArray?
        let nff2Eps: Float
        let ff2L1: Linear
        let ff2L2: Linear

        let noutW: MLXArray?
        let noutB: MLXArray?
        let noutEps: Float

        private static func relShift(_ x: MLXArray) -> MLXArray {
            let (b, headCount, qlen, posLen) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
            var padded = MLX.padded(x, widths: [.init((0, 0)), .init((0, 0)), .init((0, 0)), .init((1, 0))])
            padded = padded.reshaped(b, headCount, posLen + 1, qlen)
            return padded[0..., 0..., 1..., 0...].reshaped(b, headCount, qlen, posLen)
        }

        func forward(_ x: MLXArray, posEmb: MLXArray) -> MLXArray {
            let b = x.dim(0)
            let seqLen = x.dim(1)
            let dModel = numHeads * headDim

            var h = MLXFast.layerNorm(x, weight: nff1W, bias: nff1B, eps: nff1Eps)
            h = ff1L2(FastSortformerRunner.compiledSiLU(ff1L1(h)))
            var residual = FastSortformerRunner.compiledHalfResidual(x, h)

            h = MLXFast.layerNorm(residual, weight: nsaW, bias: nsaB, eps: nsaEps)
            let qkv = qkvProj(h)
            let q: MLXArray
            let k: MLXArray
            let v: MLXArray
            if let split = FusedMetalKernels.qkvSplitTranspose(
                qkv, numHeads: numHeads, numKvHeads: numHeads, headDim: headDim
            ) {
                (q, k, v) = split
            } else {
                q = qkv[.ellipsis, 0..<dModel].reshaped(b, seqLen, numHeads, headDim).transposed(0, 2, 1, 3)
                k = qkv[.ellipsis, dModel..<(2 * dModel)].reshaped(b, seqLen, numHeads, headDim).transposed(0, 2, 1, 3)
                v = qkv[.ellipsis, (2 * dModel)...].reshaped(b, seqLen, numHeads, headDim).transposed(0, 2, 1, 3)
            }
            let p = relKProj(posEmb).reshaped(1, -1, numHeads, headDim).transposed(0, 2, 1, 3)
            let matrixAC = MLX.matmul(q + biasU4D, k.transposed(0, 1, 3, 2))
            var matrixBD = MLX.matmul(q + biasV4D, p.transposed(0, 1, 3, 2))
            matrixBD = Self.relShift(matrixBD)[0..., 0..., 0..., ..<seqLen]
            let scores = (matrixAC + matrixBD) * invSqrtDK
            let attn = MLX.softmax(scores, axis: -1, precise: true)
            let attnOut = MLX.matmul(attn, v).transposed(0, 2, 1, 3).reshaped(b, seqLen, dModel)
            residual = residual + oProj(attnOut)

            h = MLXFast.layerNorm(residual, weight: nconvW, bias: nconvB, eps: nconvEps)
            let pw1Out = pw1Lin.map { $0(h) } ?? pw1(h)
            h = FusedMetalKernels.gluSplit(pw1Out)
                ?? FastSortformerRunner.compiledGLU(pw1Out[.ellipsis, 0..<dModel], pw1Out[.ellipsis, dModel...])
            h = dw(h)
            h = FastSortformerRunner.compiledFoldedBNSiLU(h, bnScale, bnShift)
            residual = residual + (pw2Lin.map { $0(h) } ?? pw2(h))

            h = MLXFast.layerNorm(residual, weight: nff2W, bias: nff2B, eps: nff2Eps)
            h = ff2L2(FastSortformerRunner.compiledSiLU(ff2L1(h)))
            residual = FastSortformerRunner.compiledHalfResidual(residual, h)

            return MLXFast.layerNorm(residual, weight: noutW, bias: noutB, eps: noutEps)
        }
    }

    private struct FastTransformerLayer {
        let qkvProj: Linear
        let outProj: Linear
        let saNormW: MLXArray
        let saNormB: MLXArray
        let fc1: Linear
        let fc2: Linear
        let finalNormW: MLXArray
        let finalNormB: MLXArray
        let numHeads: Int
        let headDim: Int
        let scale: Float
    }

    private static let compiledReLU: @Sendable (MLXArray) -> MLXArray = MLX.compile(shapeless: true) { x in
        MLX.maximum(x, Float(0))
    }

    private static let compiledSiLU: @Sendable (MLXArray) -> MLXArray = MLX.compile(shapeless: true) { x in
        x * MLX.sigmoid(x)
    }

    private static let compiledHalfResidual: @Sendable (MLXArray, MLXArray) -> MLXArray = MLX.compile(shapeless: true) { r, h in
        r + h * Float(0.5)
    }

    private static let compiledGLU: @Sendable (MLXArray, MLXArray) -> MLXArray = MLX.compile(shapeless: true) { a, b in
        a * MLX.sigmoid(b)
    }

    private static let compiledFoldedBNSiLU: @Sendable (MLXArray, MLXArray, MLXArray) -> MLXArray = MLX.compile(shapeless: true) { x, s, b in
        let y = x * s + b
        return y * MLX.sigmoid(y)
    }

    private static let compiledLogMel: @Sendable (MLXArray) -> MLXArray = MLX.compile(shapeless: true) { mel in
        MLX.log(mel + Float(pow(2.0, -24))).transposed(1, 0)
    }

    let config: SortformerConfig
    private let modelDtype: DType
    private let melFb: MLXArray
    private let paddedWindow: MLXArray
    private let subsampling: FastSubsampling
    private let fcScaleInput: Bool
    private let fcScaleFactor: Float
    private let posDivTerm: MLXArray
    private let conformerLayers: [FastConformerLayer]
    private let embedPositions: Embedding
    private let tfLayers: [FastTransformerLayer]
    private let tfEps: Float
    private let encoderProj: Linear
    private let firstHiddenToHidden: Linear
    private let singleHiddenToSpks: Linear

    init?(wrapping model: SortformerModel) {
        let cfg = model.config
        let fcCfg = cfg.fcEncoderConfig
        let tfCfg = cfg.tfEncoderConfig
        let proc = cfg.processorConfig
        let dtype = model.modelDtype

        guard fcCfg.numAttentionHeads > 0,
              fcCfg.hiddenSize % fcCfg.numAttentionHeads == 0,
              tfCfg.encoderAttentionHeads > 0,
              tfCfg.dModel % tfCfg.encoderAttentionHeads == 0,
              let fcEnc = FusedOps.childModule(model, key: "fc_encoder"),
              let subMod = FusedOps.childModule(fcEnc, key: "subsampling"),
              let l0 = FusedOps.childModule(subMod, key: "layers_0") as? Conv2d,
              let l2 = FusedOps.childModule(subMod, key: "layers_2") as? Conv2d,
              let l3 = FusedOps.childModule(subMod, key: "layers_3") as? Conv2d,
              let l5 = FusedOps.childModule(subMod, key: "layers_5") as? Conv2d,
              let l6 = FusedOps.childModule(subMod, key: "layers_6") as? Conv2d,
              let subLin = FusedOps.childModule(subMod, key: "linear") as? Linear,
              let rawConformer = FusedOps.childArray(fcEnc, key: "layers"),
              rawConformer.count == fcCfg.numHiddenLayers,
              let tfEnc = FusedOps.childModule(model, key: "tf_encoder"),
              let embPos = FusedOps.childModule(tfEnc, key: "embed_positions") as? Embedding,
              let rawTf = FusedOps.childArray(tfEnc, key: "layers"),
              rawTf.count == tfCfg.encoderLayers,
              let sortMods = FusedOps.childModule(model, key: "sortformer_modules"),
              let encProj = FusedOps.childModule(sortMods, key: "encoder_proj") as? Linear,
              let firstH2H = FusedOps.childModule(sortMods, key: "first_hidden_to_hidden") as? Linear,
              let singleH2Spk = FusedOps.childModule(sortMods, key: "single_hidden_to_spks") as? Linear else {
            return nil
        }

        let fcHeads = fcCfg.numAttentionHeads
        let fcHeadDim = fcCfg.hiddenSize / fcHeads
        let fcInvSqrt = 1.0 / sqrt(Float(fcHeadDim))
        var replaced = [Linear]()
        var builtConformer = [FastConformerLayer]()
        builtConformer.reserveCapacity(rawConformer.count)

        for cBlk in rawConformer {
            guard let nff1 = FusedOps.childModule(cBlk, key: "norm_feed_forward1") as? LayerNorm,
                  let ff1 = FusedOps.childModule(cBlk, key: "feed_forward1"),
                  let ff1L1 = FusedOps.childModule(ff1, key: "linear1") as? Linear,
                  let ff1L2 = FusedOps.childModule(ff1, key: "linear2") as? Linear,
                  let nsa = FusedOps.childModule(cBlk, key: "norm_self_att") as? LayerNorm,
                  let sa = FusedOps.childModule(cBlk, key: "self_attn"),
                  let wq = FusedOps.childModule(sa, key: "q_proj") as? Linear,
                  let wk = FusedOps.childModule(sa, key: "k_proj") as? Linear,
                  let wv = FusedOps.childModule(sa, key: "v_proj") as? Linear,
                  let wo = FusedOps.childModule(sa, key: "o_proj") as? Linear,
                  let relK = FusedOps.childModule(sa, key: "relative_k_proj") as? Linear,
                  let nconv = FusedOps.childModule(cBlk, key: "norm_conv") as? LayerNorm,
                  let convMod = FusedOps.childModule(cBlk, key: "conv"),
                  let pw1 = FusedOps.childModule(convMod, key: "pointwise_conv1") as? Conv1d,
                  let dw = FusedOps.childModule(convMod, key: "depthwise_conv") as? Conv1d,
                  let bnMod = FusedOps.childModule(convMod, key: "norm"),
                  let pw2 = FusedOps.childModule(convMod, key: "pointwise_conv2") as? Conv1d,
                  let nff2 = FusedOps.childModule(cBlk, key: "norm_feed_forward2") as? LayerNorm,
                  let ff2 = FusedOps.childModule(cBlk, key: "feed_forward2"),
                  let ff2L1 = FusedOps.childModule(ff2, key: "linear1") as? Linear,
                  let ff2L2 = FusedOps.childModule(ff2, key: "linear2") as? Linear,
                  let nout = FusedOps.childModule(cBlk, key: "norm_out") as? LayerNorm,
                  let qkv = FusedOps.fuse([wq, wk, wv]) else {
                return nil
            }

            let saParams = sa.parameters()
            guard case .value(let rawBiasU) = saParams["bias_u"],
                  case .value(let rawBiasV) = saParams["bias_v"],
                  rawBiasU.shape == [fcHeads, fcHeadDim],
                  rawBiasV.shape == [fcHeads, fcHeadDim] else {
                return nil
            }
            let bU = rawBiasU.reshaped(1, fcHeads, 1, fcHeadDim).asType(dtype)
            let bV = rawBiasV.reshaped(1, fcHeads, 1, fcHeadDim).asType(dtype)

            let bnParams = bnMod.parameters()
            guard case .value(let bnW) = bnParams["weight"],
                  case .value(let bnB) = bnParams["bias"],
                  case .value(let bnMean) = bnParams["running_mean"],
                  case .value(let bnVar) = bnParams["running_var"] else {
                return nil
            }
            let invStd = MLX.rsqrt(bnVar.asType(.float32) + Float(1e-5))
            let scaleF32 = bnW.asType(.float32) * invStd
            let shiftF32 = bnB.asType(.float32) - bnMean.asType(.float32) * scaleF32
            let bnS = scaleF32.asType(dtype)
            let bnSh = shiftF32.asType(dtype)
            eval(bU, bV, bnS, bnSh)

            let pw1AsLinear: Linear? = (pw1.weight.dim(1) == 1 && pw1.stride == 1 && pw1.padding == 0 && pw1.groups == 1)
                ? Linear(weight: pw1.weight.squeezed(axis: 1), bias: pw1.bias)
                : nil
            let pw2AsLinear: Linear? = (pw2.weight.dim(1) == 1 && pw2.stride == 1 && pw2.padding == 0 && pw2.groups == 1)
                ? Linear(weight: pw2.weight.squeezed(axis: 1), bias: pw2.bias)
                : nil
            if let l1 = pw1AsLinear { eval(l1.weight) }
            if let l2 = pw2AsLinear { eval(l2.weight) }

            replaced.append(contentsOf: [wq, wk, wv])
            builtConformer.append(FastConformerLayer(
                nff1W: nff1.weight, nff1B: nff1.bias, nff1Eps: nff1.eps,
                ff1L1: ff1L1, ff1L2: ff1L2,
                nsaW: nsa.weight, nsaB: nsa.bias, nsaEps: nsa.eps,
                qkvProj: qkv, oProj: wo, relKProj: relK,
                biasU4D: bU, biasV4D: bV,
                numHeads: fcHeads, headDim: fcHeadDim, invSqrtDK: fcInvSqrt,
                nconvW: nconv.weight, nconvB: nconv.bias, nconvEps: nconv.eps,
                pw1Lin: pw1AsLinear, pw1: pw1, dw: dw, bnScale: bnS, bnShift: bnSh, pw2Lin: pw2AsLinear, pw2: pw2,
                nff2W: nff2.weight, nff2B: nff2.bias, nff2Eps: nff2.eps,
                ff2L1: ff2L1, ff2L2: ff2L2,
                noutW: nout.weight, noutB: nout.bias, noutEps: nout.eps
            ))
        }

        let tfHeads = tfCfg.encoderAttentionHeads
        let tfHeadDim = tfCfg.dModel / tfHeads
        let tfScale = pow(Float(tfHeadDim), -0.5)
        let tfEps = tfCfg.layerNormEps
        var builtTf = [FastTransformerLayer]()
        builtTf.reserveCapacity(rawTf.count)

        for tBlk in rawTf {
            guard let sa = FusedOps.childModule(tBlk, key: "self_attn"),
                  let wq = FusedOps.childModule(sa, key: "q_proj") as? Linear,
                  let wk = FusedOps.childModule(sa, key: "k_proj") as? Linear,
                  let wv = FusedOps.childModule(sa, key: "v_proj") as? Linear,
                  let wo = FusedOps.childModule(sa, key: "out_proj") as? Linear,
                  let saNorm = FusedOps.childModule(tBlk, key: "self_attn_layer_norm") as? LayerNorm,
                  let fc1 = FusedOps.childModule(tBlk, key: "fc1") as? Linear,
                  let fc2 = FusedOps.childModule(tBlk, key: "fc2") as? Linear,
                  let fNorm = FusedOps.childModule(tBlk, key: "final_layer_norm") as? LayerNorm,
                  let saW = saNorm.weight, let saB = saNorm.bias,
                  let fnW = fNorm.weight, let fnB = fNorm.bias,
                  abs(saNorm.eps - tfEps) < 1e-12, abs(fNorm.eps - tfEps) < 1e-12 else {
                return nil
            }
            let wkAligned: Linear
            if wq.bias != nil && wk.bias == nil && !(wk is QuantizedLinear) {
                wkAligned = Linear(weight: wk.weight, bias: MLXArray.zeros([wk.weight.dim(0)], dtype: wk.weight.dtype))
            } else {
                wkAligned = wk
            }
            guard let qkv = FusedOps.fuse([wq, wkAligned, wv]) else { return nil }
            replaced.append(contentsOf: [wq, wk, wv])
            builtTf.append(FastTransformerLayer(
                qkvProj: qkv, outProj: wo,
                saNormW: saW, saNormB: saB,
                fc1: fc1, fc2: fc2,
                finalNormW: fnW, finalNormB: fnB,
                numHeads: tfHeads, headDim: tfHeadDim, scale: tfScale
            ))
        }

        let fb = MLXAudioCore.melFilters(
            sampleRate: proc.samplingRate,
            nFft: proc.nFft,
            nMels: proc.featureSize,
            fMin: 0,
            fMax: nil,
            norm: "slaney",
            melScale: .slaney
        )
        var win = MLXAudioCore.hanningWindow(size: proc.winLength)
        if proc.winLength < proc.nFft {
            let left = (proc.nFft - proc.winLength) / 2
            let right = proc.nFft - proc.winLength - left
            win = MLX.concatenated([MLXArray.zeros([left]), win, MLXArray.zeros([right])])
        }
        let dimEven = MLXArray(stride(from: 0, to: fcCfg.hiddenSize, by: 2).map(Float.init))
        let divT = MLX.exp(dimEven * Float(-log(10000.0) / Double(fcCfg.hiddenSize))).expandedDimensions(axis: 0)
        eval(fb, win, divT)

        FusedOps.releaseReplaced(replaced)
        Memory.clearCache()

        self.config = cfg
        self.modelDtype = dtype
        self.melFb = fb
        self.paddedWindow = win
        self.subsampling = FastSubsampling(l0: l0, l2: l2, l3: l3, l5: l5, l6: l6, linear: subLin)
        self.fcScaleInput = fcCfg.scaleInput
        self.fcScaleFactor = Float(sqrt(Double(fcCfg.hiddenSize)))
        self.posDivTerm = divT
        self.conformerLayers = builtConformer
        self.embedPositions = embPos
        self.tfLayers = builtTf
        self.tfEps = tfEps
        self.encoderProj = encProj
        self.firstHiddenToHidden = firstH2H
        self.singleHiddenToSpks = singleH2Spk
    }

    func initStreamingState() -> State {
        let embDim = config.fcEncoderConfig.hiddenSize
        let nSpk = config.modulesConfig.numSpeakers
        let emptyEmb = MLXArray.zeros([1, 0, embDim], dtype: modelDtype)
        let emptyPred = MLXArray.zeros([1, 0, nSpk], dtype: modelDtype)
        return State(
            spkcache: emptyEmb,
            spkcachePreds: emptyPred,
            fifo: emptyEmb,
            fifoPreds: emptyPred,
            framesProcessed: 0,
            meanSilEmb: MLXArray.zeros([1, embDim], dtype: modelDtype),
            nSilFrames: MLXArray.zeros([1], dtype: .float32)
        )
    }

    private func extractFeatures(_ waveform1D: MLXArray, normalizePerFeature: Bool) -> MLXArray {
        let proc = config.processorConfig
        let first = waveform1D[..<1]
        let rest = waveform1D[1...] - proc.preemphasis * waveform1D[..<(-1)]
        let preemph = MLX.concatenated([first, rest], axis: 0)

        let spec = MLXAudioCore.stft(
            audio: preemph,
            window: paddedWindow,
            nFft: proc.nFft,
            hopLength: proc.hopLength,
            padMode: .constant
        )
        let power = MLX.abs(spec).square()
        var features = Self.compiledLogMel(MLX.matmul(power, melFb)).expandedDimensions(axis: 0) // [1, nMels, numFrames]

        if normalizePerFeature, features.dim(2) > 1 {
            let mean = MLX.mean(features, axis: 2, keepDims: true)
            let variance = MLX.sum((features - mean).square(), axis: 2, keepDims: true) / Float(features.dim(2) - 1)
            features = (features - mean) / (MLX.sqrt(variance) + Float(1e-5))
        }
        return features
    }

    private func relPosEmb(seqLen: Int) -> MLXArray {
        let positions = MLXArray(stride(from: seqLen - 1, through: -(seqLen - 1), by: -1).map(Float.init))
            .expandedDimensions(axis: 1)
        let angles = positions * posDivTerm
        return MLX.stacked([MLX.sin(angles), MLX.cos(angles)], axis: -1)
            .reshaped(positions.dim(0), config.fcEncoderConfig.hiddenSize)
            .expandedDimensions(axis: 0)
            .asType(modelDtype)
    }

    func feed(
        chunk: MLXArray,
        state: State,
        threshold: Float = 0.5,
        minDuration: Float = 0.16,
        mergeGap: Float = 0.16,
        spkcacheMax: Int = 188,
        fifoMax: Int = 188
    ) -> ([DiarizationSegment], MLXArray, State) {
        let proc = config.processorConfig
        let mc = config.modulesConfig
        let subsamplingFactor = config.fcEncoderConfig.subsamplingFactor
        let frameDuration = Float(proc.hopLength * subsamplingFactor) / Float(proc.samplingRate)
        let chunkTimeOffset = Float(state.framesProcessed) * frameDuration

        var chunkMx = chunk.asType(.float32)
        if chunkMx.ndim > 1 {
            chunkMx = MLX.mean(chunkMx, axis: -1)
        }
        if chunkMx.dim(0) == 0 {
            return ([], MLXArray.zeros([0, mc.numSpeakers], dtype: modelDtype), state)
        }

        let useV2Feats = mc.useAosc
        if !useV2Feats {
            chunkMx = (1.0 / (MLX.abs(chunkMx).max() + Float(1e-3))) * chunkMx
        }

        let features = extractFeatures(chunkMx, normalizePerFeature: !useV2Feats)
        let melFrames = features.dim(2)
        var (chunkEmbs, chunkDiarLen) = subsampling.encode(features.asType(modelDtype), melFrames: melFrames)
        if chunkDiarLen <= 0 {
            return ([], MLXArray.zeros([0, mc.numSpeakers], dtype: modelDtype), state)
        }
        chunkEmbs = chunkEmbs[0..., ..<chunkDiarLen, 0...]

        let lc = useV2Feats ? mc.chunkLeftContext : 0
        var leftCtx: MLXArray?
        var leftCtxLen = 0
        if lc > 0 && state.fifoLen > 0 {
            let take = min(lc, state.fifoLen)
            leftCtx = state.fifo[0..., (state.fifoLen - take)..., 0...]
            leftCtxLen = take
        }

        var parts = [MLXArray]()
        if state.spkcacheLen > 0 { parts.append(state.spkcache) }
        if state.fifoLen > 0 { parts.append(state.fifo) }
        if let leftCtx { parts.append(leftCtx) }
        parts.append(chunkEmbs)

        var x = parts.count == 1 ? parts[0] : MLX.concatenated(parts, axis: 1)
        let totalLen = x.dim(1)
        if fcScaleInput {
            x = x * fcScaleFactor
        }
        let posEmb = relPosEmb(seqLen: totalLen)
        for layer in conformerLayers {
            x = layer.forward(x, posEmb: posEmb)
        }

        // FastConformer output -> encoderProj -> TransformerEncoder (18 layers)
        x = encoderProj(x)
        x = x + embedPositions(MLXArray(0..<totalLen))
        let tfDim = config.tfEncoderConfig.dModel
        for layer in tfLayers {
            let qkv = layer.qkvProj(x)
            let q: MLXArray
            let k: MLXArray
            let v: MLXArray
            if let split = FusedMetalKernels.qkvSplitTranspose(
                qkv, numHeads: layer.numHeads, numKvHeads: layer.numHeads, headDim: layer.headDim
            ) {
                (q, k, v) = split
            } else {
                q = qkv[.ellipsis, 0..<tfDim].reshaped(1, totalLen, layer.numHeads, layer.headDim).transposed(0, 2, 1, 3)
                k = qkv[.ellipsis, tfDim..<(2 * tfDim)].reshaped(1, totalLen, layer.numHeads, layer.headDim).transposed(0, 2, 1, 3)
                v = qkv[.ellipsis, (2 * tfDim)...].reshaped(1, totalLen, layer.numHeads, layer.headDim).transposed(0, 2, 1, 3)
            }
            let attn = MLXFast.scaledDotProductAttention(
                queries: q, keys: k, values: v, scale: layer.scale, mask: .none
            ).transposed(0, 2, 1, 3).reshaped(1, totalLen, tfDim)
            let afterAttnNorm = MLXFast.layerNorm(x + layer.outProj(attn), weight: layer.saNormW, bias: layer.saNormB, eps: tfEps)
            let ffnOut = layer.fc2(Self.compiledReLU(layer.fc1(afterAttnNorm)))
            x = MLXFast.layerNorm(afterAttnNorm + ffnOut, weight: layer.finalNormW, bias: layer.finalNormB, eps: tfEps)
        }

        let hiddenHead = Self.compiledReLU(firstHiddenToHidden(Self.compiledReLU(x)))
        let allPreds = MLX.sigmoid(singleHiddenToSpks(hiddenHead))

        let chunkStart = state.spkcacheLen + state.fifoLen + leftCtxLen
        let chunkPreds = allPreds[0..., chunkStart..<(chunkStart + chunkDiarLen), 0...]
        let updatedCachePreds = state.spkcacheLen > 0 ? allPreds[0..., ..<state.spkcacheLen, 0...] : state.spkcachePreds
        let updatedFifoPreds = state.fifoLen > 0 ? allPreds[0..., state.spkcacheLen..<(state.spkcacheLen + state.fifoLen), 0...] : state.fifoPreds

        let newFifo = state.fifoLen > 0 ? MLX.concatenated([state.fifo, chunkEmbs], axis: 1) : chunkEmbs
        let newFifoPreds = state.fifoLen > 0 ? MLX.concatenated([updatedFifoPreds, chunkPreds], axis: 1) : chunkPreds
        let chunkPreds2D = chunkPreds[0]
        eval(chunkPreds2D, newFifo, newFifoPreds, updatedCachePreds)

        var nextState = State(
            spkcache: state.spkcache,
            spkcachePreds: updatedCachePreds,
            fifo: newFifo,
            fifoPreds: newFifoPreds,
            framesProcessed: state.framesProcessed + chunkDiarLen,
            meanSilEmb: state.meanSilEmb,
            nSilFrames: state.nSilFrames
        )
        nextState = Self.maybeCompressState(nextState, spkcacheMax: spkcacheMax, fifoMax: fifoMax, modulesCfg: mc)

        var segments = SortformerModel.predsToSegments(
            chunkPreds2D,
            frameDuration: frameDuration,
            threshold: threshold,
            minDuration: minDuration,
            mergeGap: mergeGap
        )
        if chunkTimeOffset != 0 {
            segments = segments.map {
                DiarizationSegment(
                    start: $0.start + chunkTimeOffset,
                    end: $0.end + chunkTimeOffset,
                    speaker: $0.speaker
                )
            }
        }
        return (segments, chunkPreds2D, nextState)
    }

    private static func maybeCompressState(
        _ state: State,
        spkcacheMax: Int,
        fifoMax: Int,
        modulesCfg: ModulesConfig
    ) -> State {
        if state.fifoLen <= fifoMax {
            return state
        }
        var popLen = state.fifoLen - fifoMax
        if modulesCfg.useAosc {
            popLen = min(popLen, modulesCfg.spkcacheUpdatePeriod)
        }
        let poppedEmbs = state.fifo[0..., ..<popLen, 0...]
        let poppedPreds = state.fifoPreds[0..., ..<popLen, 0...]

        var meanSilEmb = state.meanSilEmb
        var nSilFrames = state.nSilFrames
        if modulesCfg.useAosc {
            let isSil = MLX.sum(poppedPreds, axis: 2) .< modulesCfg.silThreshold
            let silCount = MLX.sum(isSil.asType(.float32), axis: 1)
            let silEmbSum = MLX.sum(poppedEmbs.asType(.float32) * isSil.asType(.float32).expandedDimensions(axis: -1), axis: 1)
            let updNSil = nSilFrames + silCount
            let oldSilSum = meanSilEmb.asType(.float32) * nSilFrames.expandedDimensions(axis: -1)
            meanSilEmb = ((oldSilSum + silEmbSum) / MLX.clip(updNSil.expandedDimensions(axis: -1), min: 1)).asType(poppedEmbs.dtype)
            nSilFrames = updNSil
        }

        var newCache = state.spkcacheLen > 0 ? MLX.concatenated([state.spkcache, poppedEmbs], axis: 1) : poppedEmbs
        var newCachePreds = state.spkcacheLen > 0 ? MLX.concatenated([state.spkcachePreds, poppedPreds], axis: 1) : poppedPreds

        if newCache.dim(1) > spkcacheMax {
            if modulesCfg.useAosc {
                let compressed = SortformerModel.compressSpeakerCache(
                    embeddings: newCache,
                    probabilities: newCachePreds,
                    silenceEmbedding: meanSilEmb,
                    configuration: modulesCfg
                )
                newCache = compressed.embeddings
                newCachePreds = compressed.probabilities
            } else {
                let logPreds = MLX.log(MLX.clip(newCachePreds[0], min: 1e-7, max: 1.0))
                let frameScores = MLX.sum(logPreds, axis: -1)
                let topIndices = MLX.sorted(MLX.argSort(-frameScores)[..<spkcacheMax])
                newCache = newCache[0..., topIndices, 0...]
                newCachePreds = newCachePreds[0..., topIndices, 0...]
            }
        }

        let newFifo = state.fifo[0..., popLen..., 0...]
        let newFifoPreds = state.fifoPreds[0..., popLen..., 0...]
        eval(newCache, newCachePreds, newFifo, newFifoPreds, meanSilEmb, nSilFrames)

        return State(
            spkcache: newCache,
            spkcachePreds: newCachePreds,
            fifo: newFifo,
            fifoPreds: newFifoPreds,
            framesProcessed: state.framesProcessed,
            meanSilEmb: meanSilEmb,
            nSilFrames: nSilFrames
        )
    }
}

// A source key includes its capture epoch. Never feed another source's audio into its speaker cache.
final class SpeakerTracker {
    struct Region {
        var start, end: Double
        let speakers: [Int]
    }

    private var model: SortformerModel?
    private var fastRunner: FastSortformerRunner?
    private var fastStates: [String: FastSortformerRunner.State] = [:]
    private var states: [String: StreamingState] = [:]
    private var recent: [String] = []

    var isLoaded: Bool { model != nil }

    func evict() {
        model = nil
        fastRunner = nil
        fastStates.removeAll()
        states.removeAll()
        recent.removeAll()
    }

    func regions(audio: MLXArray, source: String, directory: URL) async throws -> [Region] {
        let model: SortformerModel
        if let existing = self.model {
            model = existing
        } else {
            let loaded = try SortformerModel.fromModelDirectory(directory)
            self.model = loaded
            self.fastRunner = FastSortformerRunner(wrapping: loaded)
            model = loaded
        }
        recent.removeAll { $0 == source }
        recent.append(source)
        if recent.count > 16 {
            let evicted = recent.removeFirst()
            fastStates.removeValue(forKey: evicted)
            states.removeValue(forKey: evicted)
        }

        let proc = model.config.processorConfig
        let frameSeconds = Double(proc.hopLength * model.config.fcEncoderConfig.subsamplingFactor) / Double(proc.samplingRate)
        let rawSegments: [DiarizationSegment]
        let offset: Double

        if let fast = fastRunner {
            let state = fastStates.removeValue(forKey: source) ?? fast.initStreamingState()
            offset = Double(state.framesProcessed) * frameSeconds
            let (segs, _, next) = fast.feed(chunk: audio, state: state, minDuration: 0.16, mergeGap: 0.16)
            fastStates[source] = next
            rawSegments = segs
        } else {
            let state = states.removeValue(forKey: source) ?? model.initStreamingState()
            offset = Double(state.framesProcessed) * frameSeconds
            let (result, next) = try await model.feed(chunk: audio, state: state, minDuration: 0.16, mergeGap: 0.16)
            states[source] = next
            rawSegments = result.segments
        }

        let duration = Double(audio.dim(0)) / 16_000
        let segments = rawSegments.compactMap { segment -> Region? in
            let start = max(0, Double(segment.start) - offset)
            let end = min(duration, Double(segment.end) - offset)
            return end > start ? Region(start: start, end: end, speakers: [segment.speaker + 1]) : nil
        }
        // Partition overlap once, keeping all active identities instead of duplicating a mixed waveform.
        let boundaries = Set(segments.flatMap { [$0.start, $0.end] }).sorted()
        var regions: [Region] = []
        for (start, end) in zip(boundaries, boundaries.dropFirst()) {
            let speakers = segments.filter { $0.start < end && $0.end > start }.flatMap(\.speakers).sorted()
            guard !speakers.isEmpty else { continue }
            if let last = regions.last, last.speakers == speakers, start - last.end < 0.60 {
                regions[regions.count - 1].end = end
            } else {
                regions.append(Region(start: start, end: end, speakers: speakers))
            }
        }
        // Very short boundaries are unstable and too small for useful ASR.
        return regions.filter { $0.end - $0.start >= 0.24 }
    }
}
