import Accelerate
import Foundation
import MLX
import MLXFast

/// Native Swift MLX implementation of Alibaba ClearerVoice-Studio MossFormer2 speech separation
/// supporting both 2-speaker 16 kHz (`starkdmi/MossFormer2_SS_2SPK_16K_MLX`) and
/// 3-speaker 8 kHz (`starkdmi/MossFormer2_SS_3SPK_8K_MLX`) Apache-2.0 safetensors checkpoints.
///
/// Optimized for low peak memory and real-time latency on Apple Silicon:
/// - Auto-detects speaker count (2 or 3) and native sample rate (16 kHz / 8 kHz) from weights
/// - Loads weights directly into float16 (~113 MiB resident) with fp32 norm/linear-attention accumulation
/// - Fused quadratic + linear attention over concatenated `[v, u]` (halves Q@K^T & attention matmuls)
/// - Zero-workspace overlap-add synthesis decoder (eliminates MLX `conv_transpose1d` 2+ GiB workspace)
/// - Anti-aliased 31-tap Blackman-sinc 16 kHz <-> 8 kHz resampler for 3-speaker models
/// - Energy-verified overlap-island hybrid track reconstruction for 2, 3, and 4+ speaker streams
final class MossFormer2Separator {
    enum SeparatorError: LocalizedError {
        case missingWeight(String)
        case invalidAudio(String)
        var errorDescription: String? {
            switch self {
            case .missingWeight(let key): return "Missing or mismatched separator weight: \(key)"
            case .invalidAudio(let msg): return msg
            }
        }
    }

    struct SeparatedTrack {
        let speaker: Int
        let start: Double
        let end: Double
        let audio: MLXArray
        let samples: [Float]
    }

    private struct WeightStore {
        let arrays: [String: MLXArray]

        func f16(_ key: String, shape: [Int]) throws -> MLXArray {
            guard let arr = arrays[key], arr.shape == shape else {
                throw SeparatorError.missingWeight(key)
            }
            return arr.dtype == .float16 ? arr : arr.asType(.float16)
        }

        func f32(_ key: String, shape: [Int]) throws -> MLXArray {
            guard let arr = arrays[key], arr.shape == shape else {
                throw SeparatorError.missingWeight(key)
            }
            return arr.dtype == .float32 ? arr : arr.asType(.float32)
        }

        /// Loads `[out, in]` linear weight transposed to `[in, out]` in fp16.
        func linearT(_ key: String, inDim: Int, outDim: Int) throws -> MLXArray {
            try f16(key, shape: [outDim, inDim]).transposed(1, 0)
        }

        /// Loads `[out, 1, in]` 1x1 conv weight squeezed & transposed to `[in, out]` in fp16.
        func conv1x1T(_ key: String, inDim: Int, outDim: Int) throws -> MLXArray {
            try f16(key, shape: [outDim, 1, inDim]).squeezed(axis: 1).transposed(1, 0)
        }
    }

    private nonisolated(unsafe) static let ones512: MLXArray = {
        let arr = MLXArray.ones([512], dtype: .float16)
        eval(arr)
        return arr
    }()

    private static let compiledSiLU = MLX.compile(shapeless: true) { (x: MLXArray) -> MLXArray in
        x * MLX.sigmoid(x)
    }

    private static let compiledReLU = MLX.compile(shapeless: true) { (x: MLXArray) -> MLXArray in
        MLX.maximum(x, Float(0))
    }

    private static let compiledPReLU = MLX.compile(shapeless: true) { (x: MLXArray, slope: MLXArray) -> MLXArray in
        MLX.maximum(x, Float(0)) + slope * MLX.minimum(x, Float(0))
    }

    private static let compiledReLUSq = MLX.compile(shapeless: true) { (x: MLXArray) -> MLXArray in
        let r = MLX.maximum(x, Float(0))
        return r * r
    }

    private static let compiledGate = MLX.compile(shapeless: true) {
        (attU: MLXArray, v: MLXArray, attV: MLXArray, u: MLXArray) -> MLXArray in
        (attU * v) * MLX.sigmoid(attV * u)
    }

    private static let compiledQKScaleTranspose = MLX.compile(shapeless: true) {
        (qk: MLXArray, gamma: MLXArray, beta: MLXArray) -> MLXArray in
        (qk.expandedDimensions(axis: -2) * gamma + beta).transposed(0, 2, 1, 3)
    }

    private static let compiledFSMNResidual = MLX.compile(shapeless: true) {
        (xV: MLXArray, xU: MLXArray, d1: MLXArray, h: MLXArray) -> MLXArray in
        xV * (xU + d1) + h
    }

    private static let compiledMaskTanhSigmoid = MLX.compile(shapeless: true) {
        (a: MLXArray, b: MLXArray) -> MLXArray in
        MLX.tanh(a) * MLX.sigmoid(b)
    }

    private static let compiledInstanceNorm1DPReLU = MLX.compile(shapeless: true) {
        (x: MLXArray, weight: MLXArray, bias: MLXArray, slope: MLXArray) -> MLXArray in
        let xf = x.asType(.float32)
        let mean = xf.mean(axis: 1, keepDims: true)
        let diff = xf - mean
        let variance = (diff * diff).mean(axis: 1, keepDims: true)
        let normed = (diff * MLX.rsqrt(variance + 1e-5) * weight + bias).asType(.float16)
        return MLX.maximum(normed, Float(0)) + slope * MLX.minimum(normed, Float(0))
    }

    private struct FFConvM {
        let isScaleNorm: Bool
        let normWeight: MLXArray // f16: [dimIn] (broadcast scalar g for ScaleNorm, weight for LayerNorm)
        let normBias: MLXArray?  // f16: nil for ScaleNorm, [dimIn] for LayerNorm
        let linearW: MLXArray    // f16 [dimIn, dimOut]
        let linearB: MLXArray    // f16 [dimOut]
        let dwConvW: MLXArray    // f16 [dimOut, 17, 1]
        let dwConvWKC: MLXArray  // f16 [17, dimOut] for coalesced tiled depthwise Metal kernel
        let dimOut: Int

        init(_ w: WeightStore, prefix: String, dimIn: Int, dimOut: Int, scaleNorm: Bool) throws {
            self.isScaleNorm = scaleNorm
            self.dimOut = dimOut
            if scaleNorm {
                let g = try w.f16("\(prefix).norm.g", shape: [1])
                normWeight = MLX.broadcast(g, to: [dimIn])
                normBias = nil
            } else {
                normWeight = try w.f16("\(prefix).norm.weight", shape: [dimIn])
                normBias = try w.f16("\(prefix).norm.bias", shape: [dimIn])
            }
            linearW = try w.linearT("\(prefix).linear.weight", inDim: dimIn, outDim: dimOut)
            linearB = try w.f16("\(prefix).linear.bias", shape: [dimOut])
            let rawDW = try w.f16("\(prefix).conv_module.weight", shape: [dimOut, 17, 1])
            dwConvW = rawDW
            dwConvWKC = rawDW.squeezed(axis: 2).transposed(1, 0).contiguous()
        }

        func callAsFunction(_ x: MLXArray) -> MLXArray {
            let normed: MLXArray
            if isScaleNorm {
                // Single fused Metal RMSNorm kernel (fp32 internal accumulation, zero fp32 tensor copies).
                normed = MLXFast.rmsNorm(x, weight: normWeight, eps: 1e-12)
            } else {
                normed = MLXFast.layerNorm(x, weight: normWeight, bias: normBias, eps: 1e-5)
            }
            let proj = MLX.addMM(linearB, normed, linearW)
            let h = MossFormer2Separator.compiledSiLU(proj)
            if let fused = FusedMetalKernels.depthwiseConv1d(h, weightKC: dwConvWKC, kernelSize: 17, padding: 8, addResidual: true) {
                return fused
            }
            let convOut = MLX.conv1d(h, dwConvW, stride: 1, padding: 8, groups: dimOut)
            return h + convOut
        }
    }

    private struct FlashLayer {
        // ScaleNorm `g` pre-folded into `toHidden` (2048) + `toQK` (128) -> single [512, 2176] GEMM + 2176-ch tiled DWConv1d!
        let hiddenQKW: MLXArray         // f16 [512, 2176]
        let hiddenQKB: MLXArray         // f16 [2176]
        let hiddenQKDWConvW: MLXArray   // f16 [2176, 17, 1]
        let hiddenQKDWConvWKC: MLXArray // f16 [17, 2176]
        let gamma: MLXArray             // f16 [4, 128]
        let beta: MLXArray              // f16 [4, 128]
        let toOut: FFConvM

        init(_ w: WeightStore, index: Int) throws {
            let p = "model.mask_net.mdl.intra_mdl.mossformerM.layers.\(index)"
            let gH = try w.f32("\(p).to_hidden.norm.g", shape: [1])
            let wH = try w.linearT("\(p).to_hidden.linear.weight", inDim: 512, outDim: 2048)
            let bH = try w.f16("\(p).to_hidden.linear.bias", shape: [2048])
            let dwH = try w.f16("\(p).to_hidden.conv_module.weight", shape: [2048, 17, 1])

            let gQK = try w.f32("\(p).to_qk.norm.g", shape: [1])
            let wQK = try w.linearT("\(p).to_qk.linear.weight", inDim: 512, outDim: 128)
            let bQK = try w.f16("\(p).to_qk.linear.bias", shape: [128])
            let dwQK = try w.f16("\(p).to_qk.conv_module.weight", shape: [128, 17, 1])

            let foldedWH = (wH.asType(.float32) * gH).asType(.float16)
            let foldedWQK = (wQK.asType(.float32) * gQK).asType(.float16)
            hiddenQKW = MLX.concatenated([foldedWH, foldedWQK], axis: 1)
            hiddenQKB = MLX.concatenated([bH, bQK], axis: 0)
            let catDW = MLX.concatenated([dwH, dwQK], axis: 0)
            hiddenQKDWConvW = catDW
            hiddenQKDWConvWKC = catDW.squeezed(axis: 2).transposed(1, 0).contiguous()

            gamma = try w.f16("\(p).qk_offset_scale.gamma", shape: [4, 128])
            beta = try w.f16("\(p).qk_offset_scale.beta", shape: [4, 128])
            toOut = try FFConvM(w, prefix: "\(p).to_out", dimIn: 1024, dimOut: 512, scaleNorm: true)
        }

        func callAsFunction(_ x: MLXArray) -> MLXArray {
            let b = x.dim(0)
            let n = x.dim(1)
            let g = 256

            // Single-launch fused Token-Shift + unit ScaleNorm (eliminates 3 [1, L, 512] copies per layer!)
            let unitNormed: MLXArray
            if let fusedShiftNorm = FusedMetalKernels.tokenShiftRMSNorm512(x, eps: 1e-12) {
                unitNormed = fusedShiftNorm
            } else {
                let xShift = x[0..., 0..., 0..<256]
                let xPass = x[0..., 0..., 256..<512]
                let shifted: MLXArray
                if n > 1 {
                    let z = MLXArray.zeros([b, 1, 256], dtype: .float16)
                    shifted = MLX.concatenated([z, xShift[0..., 0..<(n - 1), 0...]], axis: 1)
                } else {
                    shifted = MLXArray.zeros(xShift.shape, dtype: .float16)
                }
                let normedX = MLX.concatenated([shifted, xPass], axis: -1)
                unitNormed = MLXFast.rmsNorm(normedX, weight: MossFormer2Separator.ones512, eps: 1e-12)
            }

            // Fused [toHidden, toQK] projection + SiLU + 4-frame-tiled coalesced depthwise conv1d (+ residual)
            let hqkAct = MossFormer2Separator.compiledSiLU(MLX.addMM(hiddenQKB, unitNormed, hiddenQKW))
            let hqkOut = FusedMetalKernels.depthwiseConv1d(
                hqkAct, weightKC: hiddenQKDWConvWKC, kernelSize: 17, padding: 8, addResidual: true
            ) ?? (hqkAct + MLX.conv1d(hqkAct, hiddenQKDWConvW, stride: 1, padding: 8, groups: 2176))
            let vu = hqkOut[0..., 0..., 0..<2048]   // [b, n, 2048]
            let qk = hqkOut[0..., 0..., 2048..<2176] // [b, n, 128]

            // Apply RoPE (dims=32, traditional=false, base=10000) to all 4 heads at once via [b, 4, n, 128]
            let qkHeads = MossFormer2Separator.compiledQKScaleTranspose(qk, gamma, beta)
            var rotated = MLXFast.RoPE(qkHeads, dimensions: 32, traditional: false, base: 10_000, scale: 1.0, offset: 0)

            let pad = (g - (n % g)) % g
            let vuPad: MLXArray
            if pad > 0 {
                rotated = MLX.padded(rotated, widths: [0, 0, IntOrPair((0, pad)), 0])
                vuPad = MLX.padded(vu, widths: [0, IntOrPair((0, pad)), 0])
            } else {
                vuPad = vu
            }
            let quadQ = rotated[0..., 0, 0..., 0...]
            let linQ  = rotated[0..., 1, 0..., 0...]
            let quadK = rotated[0..., 2, 0..., 0...]
            let linK  = rotated[0..., 3, 0..., 0...]
            let newLen = quadQ.dim(1)
            let numG = newLen / g

            // Fused quadratic ReLU^2 attention over concatenated [v, u] (computes Q@K^T once!)
            let qq = quadQ.reshaped(b, numG, g, 128)
            let qkG = quadK.reshaped(b, numG, g, 128)
            let vuG = vuPad.reshaped(b, numG, g, 2048)
            let sim = MLX.matmul(qq, qkG.transposed(0, 1, 3, 2)) * Float(1.0 / Float(g))
            let attn = MossFormer2Separator.compiledReLUSq(sim)
            let quadVU = MLX.matmul(attn, vuG).reshaped(b, newLen, 2048)

            // Fused linear attention accumulated in fp32 to prevent fp16 sum overflow across long clips
            let invN = Float(1.0 / Float(n))
            let linKVU = (MLX.matmul(linK.asType(.float32).transposed(0, 2, 1), vuPad.asType(.float32)) * invN).asType(.float16)
            let linVU = MLX.matmul(linQ, linKVU)

            let attVU = (quadVU + linVU)[0..., 0..<n, 0...]
            let attV = attVU[0..., 0..., 0..<1024]
            let attU = attVU[0..., 0..., 1024..<2048]
            let v = vu[0..., 0..., 0..<1024]
            let u = vu[0..., 0..., 1024..<2048]

            let gated = MossFormer2Separator.compiledGate(attU, v, attV, u)
            return x + toOut(gated)
        }
    }

    private struct FSMNLayer {
        let conv1W: MLXArray       // f16 [512, 256]
        let conv1B: MLXArray       // f16 [256]
        let preluW: MLXArray       // f16 [1]
        let norm1W: MLXArray       // f16 [256]
        let norm1B: MLXArray       // f16 [256]
        let norm2W: MLXArray       // f16 [256]
        let norm2B: MLXArray       // f16 [256]
        let conv2W: MLXArray       // f16 [256, 512]
        let conv2B: MLXArray       // f16 [512]
        // Pre-folded LayerNorm + [toU, toV] -> single [256, 512] GEMM + 512-ch tiled DWConv1d!
        let uvW: MLXArray             // f16 [256, 512]
        let uvB: MLXArray             // f16 [512]
        let uvDWConvW: MLXArray       // f16 [512, 17, 1]
        let uvDWConvWKC: MLXArray     // f16 [17, 512]
        let fsmnLinW: MLXArray        // f16 [256, 256]
        let fsmnLinB: MLXArray        // f16 [256]
        let fsmnProjW: MLXArray       // f16 [256, 256]
        let denseConv0W: MLXArray     // f16 [256, 39, 1]
        let denseConv0WKC: MLXArray   // f16 [39, 256]
        let denseConv1W: MLXArray     // f16 [256, 39, 2]
        let denseConv1W0KC: MLXArray  // f16 [39, 256]
        let denseConv1W1KC: MLXArray  // f16 [39, 256]
        let denseNorm0W: MLXArray  // f32 [256]
        let denseNorm0B: MLXArray  // f32 [256]
        let denseNorm1W: MLXArray  // f32 [256]
        let denseNorm1B: MLXArray  // f32 [256]
        let densePrelu0W: MLXArray // f16 [256]
        let densePrelu1W: MLXArray // f16 [256]

        init(_ w: WeightStore, index: Int) throws {
            let p = "model.mask_net.mdl.intra_mdl.mossformerM.fsmn.\(index)"
            conv1W = try w.conv1x1T("\(p).conv1.weight", inDim: 512, outDim: 256)
            conv1B = try w.f16("\(p).conv1.bias", shape: [256])
            preluW = try w.f16("\(p).prelu.weight", shape: [1])
            norm1W = try w.f16("\(p).norm1.weight", shape: [256])
            norm1B = try w.f16("\(p).norm1.bias", shape: [256])
            norm2W = try w.f16("\(p).norm2.weight", shape: [256])
            norm2B = try w.f16("\(p).norm2.bias", shape: [256])
            conv2W = try w.conv1x1T("\(p).conv2.weight", inDim: 256, outDim: 512)
            conv2B = try w.f16("\(p).conv2.bias", shape: [512])

            let uNW = try w.f32("\(p).gated_fsmn.to_u.norm.weight", shape: [256])
            let uNB = try w.f32("\(p).gated_fsmn.to_u.norm.bias", shape: [256])
            let uLW = try w.linearT("\(p).gated_fsmn.to_u.linear.weight", inDim: 256, outDim: 256).asType(.float32)
            let uLB = try w.f32("\(p).gated_fsmn.to_u.linear.bias", shape: [256])
            let uDW = try w.f16("\(p).gated_fsmn.to_u.conv_module.weight", shape: [256, 17, 1])

            let vNW = try w.f32("\(p).gated_fsmn.to_v.norm.weight", shape: [256])
            let vNB = try w.f32("\(p).gated_fsmn.to_v.norm.bias", shape: [256])
            let vLW = try w.linearT("\(p).gated_fsmn.to_v.linear.weight", inDim: 256, outDim: 256).asType(.float32)
            let vLB = try w.f32("\(p).gated_fsmn.to_v.linear.bias", shape: [256])
            let vDW = try w.f16("\(p).gated_fsmn.to_v.conv_module.weight", shape: [256, 17, 1])

            let foldedUW = (uNW.expandedDimensions(axis: 1) * uLW).asType(.float16)
            let foldedUB = (uLB + MLX.matmul(uNB, uLW)).asType(.float16)
            let foldedVW = (vNW.expandedDimensions(axis: 1) * vLW).asType(.float16)
            let foldedVB = (vLB + MLX.matmul(vNB, vLW)).asType(.float16)
            uvW = MLX.concatenated([foldedUW, foldedVW], axis: 1)
            uvB = MLX.concatenated([foldedUB, foldedVB], axis: 0)
            let catUVDW = MLX.concatenated([uDW, vDW], axis: 0)
            uvDWConvW = catUVDW
            uvDWConvWKC = catUVDW.squeezed(axis: 2).transposed(1, 0).contiguous()

            let fp = "\(p).gated_fsmn.fsmn"
            fsmnLinW = try w.linearT("\(fp).linear.weight", inDim: 256, outDim: 256)
            fsmnLinB = try w.f16("\(fp).linear.bias", shape: [256])
            fsmnProjW = try w.linearT("\(fp).project.weight", inDim: 256, outDim: 256)
            let dc0 = try w.f16("\(fp).conv.convs.0.weight", shape: [256, 39, 1, 1]).squeezed(axis: 2)
            let dc1 = try w.f16("\(fp).conv.convs.1.weight", shape: [256, 39, 1, 2]).squeezed(axis: 2)
            denseConv0W = dc0
            denseConv0WKC = dc0.squeezed(axis: 2).transposed(1, 0).contiguous()
            denseConv1W = dc1
            denseConv1W0KC = dc1[0..., 0..., 0].transposed(1, 0).contiguous()
            denseConv1W1KC = dc1[0..., 0..., 1].transposed(1, 0).contiguous()
            denseNorm0W = try w.f32("\(fp).conv.norms.0.weight", shape: [256])
            denseNorm0B = try w.f32("\(fp).conv.norms.0.bias", shape: [256])
            denseNorm1W = try w.f32("\(fp).conv.norms.1.weight", shape: [256])
            denseNorm1B = try w.f32("\(fp).conv.norms.1.bias", shape: [256])
            densePrelu0W = try w.f16("\(fp).conv.prelus.0.weight", shape: [256])
            densePrelu1W = try w.f16("\(fp).conv.prelus.1.weight", shape: [256])
        }

        func callAsFunction(_ x: MLXArray) -> MLXArray {
            var h = MLX.addMM(conv1B, x, conv1W)
            h = MossFormer2Separator.compiledPReLU(h, preluW)
            h = MLXFast.layerNorm(h, weight: norm1W, bias: norm1B, eps: 1e-8)

            let hUnit = MLXFast.layerNorm(h, weight: nil, bias: nil, eps: 1e-5)
            let uvAct = MossFormer2Separator.compiledSiLU(MLX.addMM(uvB, hUnit, uvW))
            let uvOut = FusedMetalKernels.depthwiseConv1d(
                uvAct, weightKC: uvDWConvWKC, kernelSize: 17, padding: 8, addResidual: true
            ) ?? (uvAct + MLX.conv1d(uvAct, uvDWConvW, stride: 1, padding: 8, groups: 512))
            let xU = uvOut[0..., 0..., 0..<256]
            let xV = uvOut[0..., 0..., 256..<512]

            // UniDeepFSMN_Dilated (coalesced Metal 1D depthwise/grouped kernels with zero intermediate copies!)
            let f1 = MossFormer2Separator.compiledReLU(MLX.addMM(fsmnLinB, xU, fsmnLinW))
            let p1 = MLX.matmul(f1, fsmnProjW) // [b, L, 256]

            let c0 = FusedMetalKernels.depthwiseConv1d(
                p1, weightKC: denseConv0WKC, kernelSize: 39, padding: 19, addResidual: false
            ) ?? MLX.conv1d(p1, denseConv0W, stride: 1, padding: 19, dilation: 1, groups: 256)
            let d0 = MossFormer2Separator.compiledInstanceNorm1DPReLU(c0, denseNorm0W, denseNorm0B, densePrelu0W)

            let c1: MLXArray
            if let fusedC1 = FusedMetalKernels.dilatedGrouped2Conv1d256(
                d0: d0, p1: p1, weight0KC: denseConv1W0KC, weight1KC: denseConv1W1KC
            ) {
                c1 = fusedC1
            } else {
                let skip1 = MLX.concatenated([d0, p1], axis: -1)
                c1 = MLX.conv1d(skip1, denseConv1W, stride: 1, padding: 38, dilation: 2, groups: 256)
            }
            let d1 = MossFormer2Separator.compiledInstanceNorm1DPReLU(c1, denseNorm1W, denseNorm1B, densePrelu1W)

            h = MossFormer2Separator.compiledFSMNResidual(xV, xU, d1, h)
            h = MLXFast.layerNorm(h, weight: norm2W, bias: norm2B, eps: 1e-8)
            return x + MLX.addMM(conv2B, h, conv2W)
        }
    }

    let numSpeakers: Int
    let nativeSampleRate: Int

    private let encW: MLXArray            // f16 [512, 16, 1]
    private let decW: MLXArray            // f32 [512, 16]
    private let maskNormW: MLXArray       // f32 [512]
    private let maskNormB: MLXArray       // f32 [512]
    private let conv1dEncW: MLXArray      // f16 [512, 512]
    private let posInvFreq: MLXArray      // f32 [256]
    private let posScale: MLXArray        // f32 [1]
    private let flashLayers: [FlashLayer]
    private let fsmnLayers: [FSMNLayer]
    private let intraMdlNormW: MLXArray   // f16 [512]
    private let intraMdlNormB: MLXArray   // f16 [512]
    private let intraNormW: MLXArray      // f32 [512]
    private let intraNormB: MLXArray      // f32 [512]
    private let maskPreluW: MLXArray      // f16 [1]
    private let conv1dOutW: MLXArray      // f16 [512, numSpeakers * 512]
    private let conv1dOutB: MLXArray      // f16 [numSpeakers * 512]
    private let outputGateCombW: MLXArray // f16 [512, 1024]
    private let outputGateCombB: MLXArray // f16 [1024]
    private let conv1DecW: MLXArray       // f16 [512, 512]

    init(directory: URL) throws {
        let candidates = ["model_fp16.safetensors", "model_fp32.safetensors", "model.safetensors"]
        guard let fileURL = candidates.map({ directory.appending(path: $0) })
            .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw SeparatorError.missingWeight("model_fp32.safetensors")
        }
        let store = WeightStore(arrays: try loadArrays(url: fileURL))
        guard let outShape = store.arrays["model.mask_net.conv1d_out.weight"]?.shape,
              outShape.count == 3, outShape[1] == 1, outShape[2] == 512,
              outShape[0] % 512 == 0 else {
            throw SeparatorError.missingWeight("model.mask_net.conv1d_out.weight")
        }
        let detectedSpeakers = outShape[0] / 512
        guard detectedSpeakers == 2 || detectedSpeakers == 3 else {
            throw SeparatorError.missingWeight("Unsupported speaker count \(detectedSpeakers)")
        }
        numSpeakers = detectedSpeakers
        // Allow optional config.json override; otherwise match ClearerVoice-Studio checkpoints (2spk=16k, 3spk=8k).
        var configuredRate: Int?
        let configURL = directory.appending(path: "config.json")
        if let data = try? Data(contentsOf: configURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let sr = json["sample_rate"] as? Int, sr == 8_000 || sr == 16_000 {
            configuredRate = sr
        }
        nativeSampleRate = configuredRate ?? (detectedSpeakers == 3 ? 8_000 : 16_000)

        encW = try store.f16("model.enc.conv1d.weight", shape: [512, 16, 1])
        decW = try store.f32("model.dec.weight", shape: [1, 16, 512]).squeezed(axis: 0).transposed(1, 0)
        maskNormW = try store.f32("model.mask_net.norm.weight", shape: [512])
        maskNormB = try store.f32("model.mask_net.norm.bias", shape: [512])
        conv1dEncW = try store.conv1x1T("model.mask_net.conv1d_encoder.weight", inDim: 512, outDim: 512)
        posInvFreq = try store.f32("model.mask_net.pos_enc.inv_freq", shape: [256])
        posScale = try store.f32("model.mask_net.pos_enc.scale", shape: [1])

        var flashes = [FlashLayer]()
        var fsmns = [FSMNLayer]()
        flashes.reserveCapacity(24)
        fsmns.reserveCapacity(24)
        for i in 0..<24 {
            flashes.append(try FlashLayer(store, index: i))
            fsmns.append(try FSMNLayer(store, index: i))
        }
        flashLayers = flashes
        fsmnLayers = fsmns

        intraMdlNormW = try store.f16("model.mask_net.mdl.intra_mdl.norm.weight", shape: [512])
        intraMdlNormB = try store.f16("model.mask_net.mdl.intra_mdl.norm.bias", shape: [512])
        intraNormW = try store.f32("model.mask_net.mdl.intra_norm.weight", shape: [512])
        intraNormB = try store.f32("model.mask_net.mdl.intra_norm.bias", shape: [512])
        maskPreluW = try store.f16("model.mask_net.prelu.weight", shape: [1])
        let expandedDim = detectedSpeakers * 512
        conv1dOutW = try store.conv1x1T("model.mask_net.conv1d_out.weight", inDim: 512, outDim: expandedDim)
        conv1dOutB = try store.f16("model.mask_net.conv1d_out.bias", shape: [expandedDim])
        let outW = try store.conv1x1T("model.mask_net.output.weight", inDim: 512, outDim: 512)
        let outB = try store.f16("model.mask_net.output.bias", shape: [512])
        let gateW = try store.conv1x1T("model.mask_net.output_gate.weight", inDim: 512, outDim: 512)
        let gateB = try store.f16("model.mask_net.output_gate.bias", shape: [512])
        outputGateCombW = MLX.concatenated([outW, gateW], axis: 1)
        outputGateCombB = MLX.concatenated([outB, gateB], axis: 0)
        conv1DecW = try store.conv1x1T("model.mask_net.conv1_decoder.weight", inDim: 512, outDim: 512)

        // Materialize all converted fp16 weights and immediately release fp32 staging buffers.
        eval(encW, decW, conv1dEncW, conv1dOutW, outputGateCombW, outputGateCombB, conv1DecW, intraMdlNormW, intraMdlNormB)
        for i in 0..<24 {
            eval(flashLayers[i].hiddenQKW, flashLayers[i].hiddenQKB, flashLayers[i].hiddenQKDWConvWKC,
                 flashLayers[i].toOut.linearW, flashLayers[i].toOut.normWeight, flashLayers[i].toOut.dwConvWKC,
                 fsmnLayers[i].conv1W, fsmnLayers[i].conv2W,
                 fsmnLayers[i].uvW, fsmnLayers[i].uvB, fsmnLayers[i].uvDWConvWKC,
                 fsmnLayers[i].denseConv0WKC, fsmnLayers[i].denseConv1W0KC, fsmnLayers[i].denseConv1W1KC)
        }
        Memory.clearCache()
    }

    private static let compiledGlobalNorm = MLX.compile(shapeless: true) {
        (x: MLXArray, weight: MLXArray, bias: MLXArray) -> MLXArray in
        let xf = x.asType(.float32)
        let mean = xf.mean(axes: [1, 2], keepDims: true)
        let diff = xf - mean
        let variance = (diff * diff).mean(axes: [1, 2], keepDims: true)
        return (diff * MLX.rsqrt(variance + 1e-8) * weight + bias).asType(.float16)
    }

    private static func globalNorm(_ x: MLXArray, weight: MLXArray, bias: MLXArray) -> MLXArray {
        compiledGlobalNorm(x, weight, bias)
    }

    /// 31-tap zero-phase Blackman-windowed sinc low-pass FIR (fc = 0.45 * 4 kHz) for clean 16 kHz <-> 8 kHz resampling.
    private static let halfBandFIR: [Float] = {
        let taps = 31
        let mid = taps / 2
        let cutoff: Double = 0.45 * 0.5 // cycles per 16 kHz sample
        var h = [Double](repeating: 0, count: taps)
        var sum = 0.0
        for i in 0..<taps {
            let n = Double(i - mid)
            let sinc = n == 0 ? 2.0 * cutoff : sin(2.0 * .pi * cutoff * n) / (.pi * n)
            let x = Double(i) / Double(taps - 1)
            let w = 0.42 - 0.5 * cos(2.0 * .pi * x) + 0.08 * cos(4.0 * .pi * x)
            h[i] = sinc * w
            sum += h[i]
        }
        return h.map { Float($0 / sum) }
    }()

    private static let halfBandEvenTapsScaled: [Float] = stride(from: 0, to: halfBandFIR.count, by: 2).map { halfBandFIR[$0] * 2.0 }
    private static let halfBandOddTapsScaled: [Float] = stride(from: 1, to: halfBandFIR.count, by: 2).map { halfBandFIR[$0] * 2.0 }

    static func downsample2x(_ input: [Float]) -> [Float] {
        let n = input.count
        guard n >= 2 else { return input }
        let taps = halfBandFIR
        let tapCount = taps.count
        let half = tapCount / 2
        let outCount = (n + 1) / 2
        var out = [Float](repeating: 0, count: outCount)

        input.withUnsafeBufferPointer { srcBuf in
            taps.withUnsafeBufferPointer { tapBuf in
                out.withUnsafeMutableBufferPointer { dstBuf in
                    guard let sPtr = srcBuf.baseAddress,
                          let tPtr = tapBuf.baseAddress,
                          let dPtr = dstBuf.baseAddress else { return }

                    let interiorStart = (half + 1) / 2
                    let interiorEnd = max(interiorStart, (n - tapCount + half) / 2 + 1)
                    let clampedEnd = min(outCount, interiorEnd)

                    if interiorStart < clampedEnd {
                        vDSP_desamp(
                            sPtr + (interiorStart * 2 - half),
                            2,
                            tPtr,
                            dPtr + interiorStart,
                            vDSP_Length(clampedEnd - interiorStart),
                            vDSP_Length(tapCount)
                        )
                    }
                    for o in 0..<min(outCount, interiorStart) {
                        let center = o * 2
                        var acc: Float = 0
                        for k in 0..<tapCount {
                            let idx = min(max(center + k - half, 0), n - 1)
                            acc += sPtr[idx] * tPtr[k]
                        }
                        dPtr[o] = acc
                    }
                    for o in clampedEnd..<outCount {
                        let center = o * 2
                        var acc: Float = 0
                        for k in 0..<tapCount {
                            let idx = min(max(center + k - half, 0), n - 1)
                            acc += sPtr[idx] * tPtr[k]
                        }
                        dPtr[o] = acc
                    }
                }
            }
        }
        return out
    }

    static func upsample2x(_ input: [Float], targetCount: Int) -> [Float] {
        let n = input.count
        guard n > 0, targetCount > 0 else { return [] }
        let taps = halfBandFIR
        let half = taps.count / 2
        let evenTaps = halfBandEvenTapsScaled
        let oddTaps = halfBandOddTapsScaled
        var out = [Float](repeating: 0, count: targetCount)

        input.withUnsafeBufferPointer { srcBuf in
            evenTaps.withUnsafeBufferPointer { evenBuf in
                oddTaps.withUnsafeBufferPointer { oddBuf in
                    let sPtr = srcBuf.baseAddress!
                    let ePtr = evenBuf.baseAddress!
                    let oPtr = oddBuf.baseAddress!
                    let eCount = evenTaps.count
                    let oCount = oddTaps.count

                    for o in 0..<targetCount {
                        let firstK = ((o - half) & 1) == 0 ? 0 : 1
                        let startSrc = (o + firstK - half) >> 1
                        let pCount = firstK == 0 ? eCount : oCount
                        let pPtr = firstK == 0 ? ePtr : oPtr
                        if startSrc >= 0 && startSrc + pCount <= n {
                            var acc: Float = 0
                            vDSP_dotpr(sPtr + startSrc, 1, pPtr, 1, &acc, vDSP_Length(pCount))
                            out[o] = acc
                        } else {
                            var acc: Float = 0
                            var k = firstK
                            while k < taps.count {
                                let src = (o + k - half) >> 1
                                let clamped = min(max(src, 0), n - 1)
                                acc += sPtr[clamped] * taps[k]
                                k += 2
                            }
                            out[o] = acc * 2.0
                        }
                    }
                }
            }
        }
        return out
    }

    /// Separates a mono 16 kHz waveform `[T]` into two calibrated 16 kHz waveforms `(stem0, stem1)`.
    func separate(_ audio: MLXArray) throws -> (MLXArray, MLXArray) {
        let stems = try separateAll(audio)
        guard stems.count >= 2 else {
            throw SeparatorError.invalidAudio("Expected at least 2 separated stems.")
        }
        return (MLXArray(stems[0]), MLXArray(stems[1]))
    }

    /// Separates a mono 16 kHz waveform `[T]` into `numSpeakers` (2 or 3) calibrated 16 kHz waveforms.
    func separateAll(_ audio: MLXArray, samples: [Float]? = nil) throws -> [[Float]] {
        guard audio.ndim == 1, audio.dim(0) >= 64, audio.dim(0) <= 480_000 else {
            throw SeparatorError.invalidAudio("Provide 64 samples to 30 seconds of mono 16 kHz audio.")
        }
        // Temporarily allow Metal to recycle intermediate layer buffers across the 24 blocks,
        // then restore the lean steady-state limit and flush immediately on exit.
        let previousLimit = Memory.cacheLimit
        Memory.cacheLimit = max(previousLimit, 512 * 1024 * 1024)
        defer {
            Memory.cacheLimit = previousLimit
            Memory.clearCache()
        }

        let targetCount = audio.dim(0)
        let inputSamples: [Float]
        let modelInput: MLXArray
        if nativeSampleRate == 8_000 {
            let mono16 = samples ?? audio.asType(.float32).asArray(Float.self)
            inputSamples = Self.downsample2x(mono16)
            modelInput = MLXArray(inputSamples)
        } else {
            inputSamples = samples ?? audio.asType(.float32).asArray(Float.self)
            modelInput = audio
        }

        let maxDirectSamples = nativeSampleRate * 10 // 10 s at native rate
        let nativeStems: [[Float]]
        if modelInput.dim(0) > maxDirectSamples {
            nativeStems = try separateChunked(modelInput, samples: inputSamples)
        } else {
            let raw = forward(modelInput)
            eval(raw)
            var rawStems = [[Float]]()
            rawStems.reserveCapacity(numSpeakers)
            for k in 0..<numSpeakers {
                rawStems.append(raw[k].asArray(Float.self))
            }
            nativeStems = Self.calibrateStems(rawStems, mixture: inputSamples)
        }

        if nativeSampleRate == 8_000 {
            return nativeStems.map { Self.upsample2x($0, targetCount: targetCount) }
        }
        return nativeStems
    }

    private func forward(_ audio: MLXArray) -> MLXArray {
        let originalCount = audio.dim(0)
        // Encoder: [1, T, 1] -> [1, L, 512]
        let encoded = MLX.maximum(MLX.conv1d(audio.asType(.float16).reshaped(1, originalCount, 1), encW, stride: 8, padding: 0), Float(0))
        let seqLen = encoded.dim(1)

        // MaskNet input norm + 1x1 projection + scaled sinusoidal positional encoding
        var h = Self.globalNorm(encoded, weight: maskNormW, bias: maskNormB)
        h = MLX.matmul(h, conv1dEncW)
        let positions = MLXArray(0..<seqLen).asType(.float32).expandedDimensions(axis: 1)
        let sinusoids = positions * posInvFreq.expandedDimensions(axis: 0)
        let posEmb = (MLX.concatenated([MLX.sin(sinusoids), MLX.cos(sinusoids)], axis: -1) * posScale)
            .expandedDimensions(axis: 0).asType(.float16)
        h = h + posEmb
        let skip = h

        // 24 MossFormer2 layers (FLASH shared dual attention + Gated Dilated FSMN).
        // Asynchronous submission every 8 layers pipelines Metal command buffers with zero CPU->GPU drain stalls.
        for i in 0..<24 {
            h = flashLayers[i](h)
            h = fsmnLayers[i](h)
            if (i & 7) == 7 { asyncEval(h) }
        }

        // Intra norm + residual skip
        h = MLXFast.layerNorm(h, weight: intraMdlNormW, bias: intraMdlNormB, eps: 1e-8)
        h = Self.globalNorm(h, weight: intraNormW, bias: intraNormB) + skip

        // Multi-speaker mask head
        h = Self.compiledPReLU(h, maskPreluW)
        let expanded = MLX.addMM(conv1dOutB, h, conv1dOutW) // [1, L, numSpeakers * 512]
        // PyTorch reshapes [B, num_spks * C, L] -> [B * num_spks, C, L]
        let perSpk = expanded.transposed(0, 2, 1).reshaped(numSpeakers, 512, seqLen).transposed(0, 2, 1) // [K, L, 512]
        let outGate = MLX.addMM(outputGateCombB, perSpk, outputGateCombW) // [K, L, 1024]
        let gated = Self.compiledMaskTanhSigmoid(outGate[0..., 0..., 0..<512], outGate[0..., 0..., 512..<1024])
        let masks = Self.compiledReLU(MLX.matmul(gated, conv1DecW)) // [K, L, 512]

        // Zero-workspace overlap-add synthesis decoder (kernel=16, stride=8) in float32.
        // Avoids conv_transpose1d's multi-gigabyte upsampled workspace.
        let masked = encoded.asType(.float32) * masks.asType(.float32) // [K, L, 512]
        let frames = MLX.matmul(masked, decW) // [K, L, 16]
        let first8 = frames[0..., 0, 0..<8]
        let mid = (frames[0..., 0..<(seqLen - 1), 8..<16] + frames[0..., 1..<seqLen, 0..<8]).reshaped(numSpeakers, -1)
        let last8 = frames[0..., seqLen - 1, 8..<16]
        var decoded = MLX.concatenated([first8, mid, last8], axis: 1) // [K, 8*L + 8]

        let decodedLen = decoded.dim(1)
        if decodedLen < originalCount {
            decoded = MLX.padded(decoded, widths: [0, IntOrPair((0, originalCount - decodedLen))])
        } else if decodedLen > originalCount {
            decoded = decoded[0..., 0..<originalCount]
        }
        return decoded
    }

    private func separateChunked(_ audio: MLXArray, samples: [Float]) throws -> [[Float]] {
        let total = audio.dim(0)
        let chunkLen = nativeSampleRate * 8 // 8 s
        let overlap = nativeSampleRate      // 1 s
        let hop = chunkLen - overlap
        let kCount = numSpeakers
        var outs = Array(repeating: [Float](repeating: 0, count: total), count: kCount)
        var weightSum = [Float](repeating: 0, count: total)
        var prev: [[Float]]?

        var offset = 0
        while offset < total {
            let end = min(total, offset + chunkLen)
            let len = end - offset
            let slice = audio[offset..<end]
            let sliceSamples = Array(samples[offset..<end])
            let raw = forward(slice)
            eval(raw)
            var rawStems = [[Float]]()
            rawStems.reserveCapacity(kCount)
            for k in 0..<kCount { rawStems.append(raw[k].asArray(Float.self)) }
            var stems = Self.calibrateStems(rawStems, mixture: sliceSamples)

            // Resolve chunk-to-chunk permutation on the overlap region by correlation.
            if let p = prev {
                let ov = min(overlap, min(p[0].count, len))
                var corr = Array(repeating: Array(repeating: 0.0, count: kCount), count: kCount)
                for a in 0..<kCount {
                    let pStart = p[a].count - ov
                    for b in 0..<kCount {
                        var sum = 0.0
                        for i in 0..<ov { sum += Double(p[a][pStart + i]) * Double(stems[b][i]) }
                        corr[a][b] = sum
                    }
                }
                let perm = Self.bestPermutation(scores: corr)
                stems = perm.map { stems[$0] }
            }

            let fadeIn = offset > 0 ? min(overlap, len) : 0
            let fadeOut = end < total ? min(overlap, len) : 0
            for i in 0..<len {
                var w: Float = 1.0
                if fadeIn > 0 && i < fadeIn { w *= Float(i) / Float(fadeIn) }
                if fadeOut > 0 && i >= len - fadeOut { w *= Float(len - 1 - i) / Float(fadeOut) }
                for k in 0..<kCount {
                    outs[k][offset + i] += stems[k][i] * w
                }
                weightSum[offset + i] += w
            }
            prev = stems
            if end == total { break }
            offset += hop
        }
        for i in 0..<total where weightSum[i] > 1e-6 {
            let inv = 1.0 / weightSum[i]
            for k in 0..<kCount { outs[k][i] *= inv }
        }
        return outs
    }

    /// Least-squares gain calibration for K stems against the observed mono mixture (`G * g = rhs`).
    static func calibrateStems(_ stems: [[Float]], mixture: [Float]) -> [[Float]] {
        let kCount = stems.count
        let n = mixture.count
        guard kCount > 0, n > 0 else { return stems }
        let invN = 1.0 / Double(n)
        var g = Array(repeating: Array(repeating: 0.0, count: kCount), count: kCount)
        var rhs = [Double](repeating: 0.0, count: kCount)
        var trace = 0.0
        for i in 0..<kCount {
            var dotMix: Float = 0
            vDSP_dotpr(stems[i], 1, mixture, 1, &dotMix, vDSP_Length(n))
            rhs[i] = Double(dotMix) * invN
            for j in i..<kCount {
                var dot: Float = 0
                vDSP_dotpr(stems[i], 1, stems[j], 1, &dot, vDSP_Length(n))
                let val = Double(dot) * invN
                g[i][j] = val
                g[j][i] = val
            }
            trace += g[i][i]
        }
        let ridge = trace * 1e-8 + 1e-12
        for i in 0..<kCount { g[i][i] += ridge }

        // Small K x K (K <= 4) Gaussian elimination with partial pivoting.
        var aug = g.enumerated().map { $0.element + [rhs[$0.offset]] }
        for col in 0..<kCount {
            var pivot = col
            for row in (col + 1)..<kCount where abs(aug[row][col]) > abs(aug[pivot][col]) {
                pivot = row
            }
            if pivot != col { aug.swapAt(col, pivot) }
            let diag = aug[col][col]
            guard abs(diag) > 1e-18 else { continue }
            for row in (col + 1)..<kCount {
                let factor = aug[row][col] / diag
                for c in col...kCount { aug[row][c] -= factor * aug[col][c] }
            }
        }
        var gains = [Float](repeating: 1.0, count: kCount)
        for row in stride(from: kCount - 1, through: 0, by: -1) {
            var sum = aug[row][kCount]
            for c in (row + 1)..<kCount { sum -= aug[row][c] * Double(gains[c]) }
            let diag = aug[row][row]
            let solved = abs(diag) > 1e-18 ? Float(sum / diag) : 1.0
            gains[row] = min(max(solved, -4.0), 4.0)
        }
        return zip(stems, gains).map { stem, gain in
            var scaled = [Float](repeating: 0, count: n)
            var gScalar = gain
            vDSP_vsmul(stem, 1, &gScalar, &scaled, 1, vDSP_Length(n))
            return scaled
        }
    }

    /// Optimal assignment permutation maximizing `sum_i scores[i][perm[i]]` for small K (<= 4).
    static func bestPermutation(scores: [[Double]]) -> [Int] {
        let k = scores.count
        guard k > 1 else { return Array(0..<k) }
        var indices = Array(0..<k)
        var best = indices
        var bestScore = -Double.infinity

        func permute(_ start: Int) {
            if start == k {
                var s = 0.0
                for i in 0..<k { s += scores[i][indices[i]] }
                if s > bestScore {
                    bestScore = s
                    best = indices
                }
                return
            }
            for i in start..<k {
                indices.swapAt(start, i)
                permute(start + 1)
                indices.swapAt(start, i)
            }
        }
        permute(0)
        return best
    }

    /// Frame-level RMS envelope at 20 ms hop (320 samples at 16 kHz) for energy-verified solo gating.
    private static func frameRMS(_ samples: [Float], hop: Int) -> [Float] {
        let n = samples.count
        guard n > 0 else { return [] }
        let frames = (n + hop - 1) / hop
        var out = [Float](repeating: 0, count: frames)
        for f in 0..<frames {
            let b = f * hop
            let e = min(n, b + hop)
            var sumSq: Float = 0
            samples.withUnsafeBufferPointer { buf in
                vDSP_svesq(buf.baseAddress! + b, 1, &sumSq, vDSP_Length(e - b))
            }
            out[f] = sqrt(sumSq / Float(max(1, e - b)))
        }
        return out
    }

    /// Combines Sortformer's frame-level speaker regions with MossFormer2's separated stems:
    /// - Resolves speaker identity (`[spkA, spkB]`) by solo-region energy correlation, or an optional
    ///   voiceprint scorer when no solo speech exists in the clip (100% continuous overlap).
    /// - Energy-verified solo gating: a Sortformer "solo" region is only trusted as clean `mono`
    ///   when the other separated stem is actually silent there. If the other stem still carries
    ///   strong speech energy (Sortformer missed a continuing speaker), those frames are promoted
    ///   to overlapped so neither speaker is contaminated or prematurely cropped.
    /// - For partial overlaps (verified solo >= 0.35 s): blends clean `mono` on verified solo frames
    ///   and separated waveforms on overlapped frames with a 20 ms smooth crossfade.
    /// - For near-100% continuous overlap (verified solo < 0.35 s): retains the full separated stems.
    static func reconstructTracks(
        mono: [Float],
        stem0: [Float],
        stem1: [Float],
        regions: [SpeakerTracker.Region],
        sampleRate: Int = 16_000,
        voiceprintAlign: ((_ stems: [[Float]], _ speakers: [Int]) -> [Int]?)? = nil
    ) -> [SeparatedTrack] {
        let n = mono.count
        guard n > 0, stem0.count == n, stem1.count == n else { return [] }
        let duration = Double(n) / Double(sampleRate)

        var speakerDuration = [Int: Double]()
        for region in regions {
            let dur = max(0.0, region.end - region.start)
            for spk in region.speakers {
                speakerDuration[spk, default: 0] += dur
            }
        }
        let topSpeakers = speakerDuration.sorted {
            if $0.value != $1.value { return $0.value > $1.value }
            return $0.key < $1.key
        }.prefix(2).map(\.key)

        guard topSpeakers.count >= 2 else {
            let spk1 = topSpeakers.first ?? 1
            let spk2 = spk1 == 1 ? 2 : 1
            return [
                SeparatedTrack(speaker: spk1, start: 0, end: duration, audio: MLXArray(stem0), samples: stem0),
                SeparatedTrack(speaker: spk2, start: 0, end: duration, audio: MLXArray(stem1), samples: stem1),
            ]
        }

        let spkA = topSpeakers[0], spkB = topSpeakers[1]
        var soloA = [Float](repeating: 0, count: n)
        var soloB = [Float](repeating: 0, count: n)
        var ovA = [Float](repeating: 0, count: n)
        var ovB = [Float](repeating: 0, count: n)
        var boundsA = (start: n, end: 0)
        var boundsB = (start: n, end: 0)

        let pad = Int(0.10 * Double(sampleRate))
        for region in regions {
            let b = max(0, Int(region.start * Double(sampleRate)) - pad)
            let e = min(n, Int(region.end * Double(sampleRate)) + pad)
            guard e > b else { continue }
            let hasA = region.speakers.contains(spkA)
            let hasB = region.speakers.contains(spkB)
            if hasA && !hasB && region.speakers.count == 1 {
                for i in b..<e { soloA[i] = 1 }
                boundsA = (min(boundsA.start, b), max(boundsA.end, e))
            } else if hasB && !hasA && region.speakers.count == 1 {
                for i in b..<e { soloB[i] = 1 }
                boundsB = (min(boundsB.start, b), max(boundsB.end, e))
            } else if hasA || hasB {
                if hasA {
                    for i in b..<e { ovA[i] = 1 }
                    boundsA = (min(boundsA.start, b), max(boundsA.end, e))
                }
                if hasB {
                    for i in b..<e { ovB[i] = 1 }
                    boundsB = (min(boundsB.start, b), max(boundsB.end, e))
                }
            }
        }
        // Overlap mask overrides solo padding collar
        for i in 0..<n {
            if ovA[i] > 0 { soloA[i] = 0 }
            if ovB[i] > 0 { soloB[i] = 0 }
        }

        // Align (stem0, stem1) -> (spkA, spkB) by solo-region energy correlation (or voiceprint when solo is absent).
        var e0A: Float = 0, e0B: Float = 0, e1A: Float = 0, e1B: Float = 0
        for i in 0..<n {
            let s0Sq = stem0[i] * stem0[i]
            let s1Sq = stem1[i] * stem1[i]
            e0A += s0Sq * soloA[i]
            e0B += s0Sq * soloB[i]
            e1A += s1Sq * soloA[i]
            e1B += s1Sq * soloB[i]
        }
        let soloTotalEnergy = e0A + e0B + e1A + e1B
        let mapA: [Float]
        let mapB: [Float]
        if soloTotalEnergy > 1e-4 {
            if (e0A + e1B) >= (e0B + e1A) {
                mapA = stem0; mapB = stem1
            } else {
                mapA = stem1; mapB = stem0
            }
        } else if let perm = voiceprintAlign?([stem0, stem1], [spkA, spkB]), perm.count == 2 {
            let stems = [stem0, stem1]
            mapA = stems[perm[0]]; mapB = stems[perm[1]]
        } else {
            mapA = stem0; mapB = stem1
        }

        // Energy-verified solo gating (reverb-immune): only promote a Sortformer "solo" region to
        // overlapped when the other separated stem carries sustained, strong speech energy across
        // a substantial portion of that region (guarding against Sortformer dropping a continuing
        // speaker without being fooled by brief reverb tails or low-level crosstalk).
        let hop = max(1, sampleRate / 50) // 20 ms frames
        let rmsA = frameRMS(mapA, hop: hop)
        let rmsB = frameRMS(mapB, hop: hop)
        let peakA = rmsA.max() ?? 0
        let peakB = rmsB.max() ?? 0
        let strongFloorA = max(Float(0.024), peakA * 0.30)
        let strongFloorB = max(Float(0.024), peakB * 0.30)

        for region in regions where region.speakers.count == 1 {
            let spk = region.speakers[0]
            guard spk == spkA || spk == spkB else { continue }
            let rb = max(0, Int(region.start * Double(sampleRate)))
            let re = min(n, Int(region.end * Double(sampleRate)))
            guard re > rb else { continue }
            let fStart = rb / hop
            let fEnd = min(rmsA.count, (re + hop - 1) / hop)
            guard fEnd > fStart else { continue }

            let activeRMS = spk == spkA ? rmsA : rmsB
            let otherRMS = spk == spkA ? rmsB : rmsA
            let otherFloor = spk == spkA ? strongFloorB : strongFloorA
            var strongOtherFrames = 0
            var lastStrongFrame = fStart
            for f in fStart..<fEnd {
                if otherRMS[f] >= otherFloor && otherRMS[f] >= 0.38 * activeRMS[f] {
                    strongOtherFrames += 1
                    lastStrongFrame = f
                }
            }
            let totalFrames = fEnd - fStart
            let otherDur = Double(strongOtherFrames * hop) / Double(sampleRate)
            if otherDur >= 0.36 && Double(strongOtherFrames) / Double(totalFrames) >= 0.35 {
                // Verify the two stems carry independent voices rather than correlated solo cross-bleed.
                let regLen = re - rb
                var dotAB: Float = 0, sqA: Float = 0, sqB: Float = 0
                mapA.withUnsafeBufferPointer { aBuf in
                    mapB.withUnsafeBufferPointer { bBuf in
                        let aPtr = aBuf.baseAddress! + rb
                        let bPtr = bBuf.baseAddress! + rb
                        vDSP_dotpr(aPtr, 1, bPtr, 1, &dotAB, vDSP_Length(regLen))
                        vDSP_svesq(aPtr, 1, &sqA, vDSP_Length(regLen))
                        vDSP_svesq(bPtr, 1, &sqB, vDSP_Length(regLen))
                    }
                }
                let absCorr = abs(dotAB) / max(sqrt(sqA * sqB), 1e-12)
                if absCorr < 0.18 {
                    let pb = max(0, rb - pad)
                    let pe = min(n, max(re + pad, (lastStrongFrame + 1) * hop + pad))
                    for i in pb..<pe {
                        soloA[i] = 0; soloB[i] = 0
                        ovA[i] = 1; ovB[i] = 1
                    }
                    boundsA = (min(boundsA.start, pb), max(boundsA.end, pe))
                    boundsB = (min(boundsB.start, pb), max(boundsB.end, pe))
                }
            }
        }

        var verifiedSoloSamples = 0
        for i in 0..<n {
            if soloA[i] > 0 || soloB[i] > 0 { verifiedSoloSamples += 1 }
        }
        let verifiedSoloDuration = Double(verifiedSoloSamples) / Double(sampleRate)
        // Pure or near-100% simultaneous overlap: return full calibrated streams without tight cropping.
        if verifiedSoloDuration < 0.35 {
            let startA = boundsA.end > boundsA.start ? Double(boundsA.start) / Double(sampleRate) : 0
            let endA = boundsA.end > boundsA.start ? Double(boundsA.end) / Double(sampleRate) : duration
            let startB = boundsB.end > boundsB.start ? Double(boundsB.start) / Double(sampleRate) : 0
            let endB = boundsB.end > boundsB.start ? Double(boundsB.end) / Double(sampleRate) : duration
            return [
                SeparatedTrack(speaker: spkA, start: startA, end: endA, audio: MLXArray(mapA), samples: mapA),
                SeparatedTrack(speaker: spkB, start: startB, end: endB, audio: MLXArray(mapB), samples: mapB),
            ].sorted { ($0.start, $0.speaker) < ($1.start, $1.speaker) }
        }

        // Hybrid partial-overlap reconstruction with 20 ms smooth transition
        let fade = max(1, Int(0.02 * Double(sampleRate)))
        func smooth(_ mask: [Float]) -> [Float] {
            var out = [Float](repeating: 0, count: n)
            var windowSum: Float = 0
            let half = fade / 2
            for i in 0..<min(half, n) { windowSum += mask[i] }
            for i in 0..<n {
                let addIdx = i + half
                if addIdx < n { windowSum += mask[addIdx] }
                let remIdx = i - half - 1
                if remIdx >= 0 { windowSum -= mask[remIdx] }
                let count = min(n - 1, addIdx) - max(0, i - half) + 1
                out[i] = windowSum / Float(max(1, count))
            }
            return out
        }

        func build(_ spk: Int, _ solo: [Float], _ ov: [Float], _ sep: [Float], _ bounds: (start: Int, end: Int)) -> SeparatedTrack {
            guard bounds.end > bounds.start else {
                return SeparatedTrack(speaker: spk, start: 0, end: duration, audio: MLXArray(sep), samples: sep)
            }
            let sm = smooth(solo)
            let om = smooth(ov)
            let len = bounds.end - bounds.start
            var out = [Float](repeating: 0, count: len)
            for idx in 0..<len {
                let i = bounds.start + idx
                let total = sm[i] + om[i]
                guard total > 1e-4 else { continue }
                let denom = max(total, 1.0)
                let wSolo = sm[i] / denom
                let wOv = om[i] / denom
                out[idx] = wSolo * mono[i] + wOv * sep[i]
            }
            return SeparatedTrack(
                speaker: spk,
                start: Double(bounds.start) / Double(sampleRate),
                end: Double(bounds.end) / Double(sampleRate),
                audio: MLXArray(out),
                samples: out
            )
        }

        return [
            build(spkA, soloA, ovA, mapA, boundsA),
            build(spkB, soloB, ovB, mapB, boundsB),
        ].sorted { ($0.start, $0.speaker) < ($1.start, $1.speaker) }
    }

    /// Overlap-island partitioned multi-speaker track reconstruction supporting 2, 3, and 4+ speakers:
    /// - Clean solo regions are copied directly from `mono` with zero distortion.
    /// - Contiguous overlap islands (`|S| >= 2`) are each separated on a bounded context window
    ///   (±0.80 s solo collar, clamped before any unrelated speaker enters) using the caller's
    ///   adaptive separator (`2spk-16k` for 2-way, `3spk-8k` for 3-way, `3+2` cascade for 4-way).
    /// - Separated stems are aligned to their Sortformer speaker IDs via solo-context energy or
    ///   optional voiceprint similarity, then crossfaded smoothly into continuous per-speaker tracks.
    static func reconstructMultiSpeakerTracks(
        mono: [Float],
        regions: [SpeakerTracker.Region],
        sampleRate: Int = 16_000,
        separateWindow: (_ windowSamples: [Float], _ speakerCount: Int) throws -> [[Float]],
        voiceprintAlign: ((_ stems: [[Float]], _ speakers: [Int]) -> [Int]?)? = nil
    ) throws -> [SeparatedTrack] {
        let n = mono.count
        guard n > 0 else { return [] }
        let duration = Double(n) / Double(sampleRate)

        let allSpeakers = Array(Set(regions.flatMap(\.speakers))).sorted()
        guard allSpeakers.count >= 2 else { return [] }

        // Fast path for pure 2-speaker clips: run one separation over the full clip and use full hybrid gating.
        if allSpeakers.count == 2 {
            let stems = try separateWindow(mono, 2)
            guard stems.count >= 2 else { return [] }
            return reconstructTracks(
                mono: mono,
                stem0: stems[0],
                stem1: stems[1],
                regions: regions,
                sampleRate: sampleRate,
                voiceprintAlign: voiceprintAlign
            )
        }

        // Check if the entire clip is a single near-100% multi-speaker (3 or 4 speakers) simultaneous burst.
        let soloDuration = regions.reduce(0.0) { $0 + ($1.speakers.count == 1 ? max(0, $1.end - $1.start) : 0) }
        let maxSim = regions.map(\.speakers.count).max() ?? 2
        if soloDuration < 0.35 && maxSim >= 3 {
            let targetCount = min(maxSim, 4)
            let stems = try separateWindow(mono, targetCount)
            let activeSpeakers = Array(allSpeakers.prefix(stems.count))
            let perm = voiceprintAlign?(stems, activeSpeakers) ?? Array(0..<stems.count)
            var tracks = [SeparatedTrack]()
            for idx in 0..<min(stems.count, activeSpeakers.count) {
                let s = stems[perm[idx]]
                tracks.append(SeparatedTrack(speaker: activeSpeakers[idx], start: 0, end: duration,
                                             audio: MLXArray(s), samples: s))
            }
            return tracks.sorted { ($0.start, $0.speaker) < ($1.start, $1.speaker) }
        }

        // Build per-speaker continuous buffers initialized with clean mono on solo regions.
        var perSpeaker = [Int: [Float]]()
        var perWeight = [Int: [Float]]()
        var bounds = [Int: (start: Int, end: Int)]()
        for spk in allSpeakers {
            perSpeaker[spk] = [Float](repeating: 0, count: n)
            perWeight[spk] = [Float](repeating: 0, count: n)
            bounds[spk] = (n, 0)
        }

        for region in regions where region.speakers.count == 1 {
            let spk = region.speakers[0]
            let b = max(0, Int(region.start * Double(sampleRate)))
            let e = min(n, Int(region.end * Double(sampleRate)))
            guard e > b else { continue }
            for i in b..<e {
                perSpeaker[spk]![i] = mono[i]
                perWeight[spk]![i] = 1.0
            }
            let cur = bounds[spk]!
            bounds[spk] = (min(cur.start, b), max(cur.end, e))
        }

        // Merge consecutive overlap regions sharing the exact same speaker set across tiny (< 0.25 s) gaps.
        var islands = [SpeakerTracker.Region]()
        for region in regions where region.speakers.count >= 2 {
            if let last = islands.last, last.speakers == region.speakers, region.start - last.end < 0.25 {
                islands[islands.count - 1].end = max(last.end, region.end)
            } else {
                islands.append(region)
            }
        }

        let collar = Int(0.10 * Double(sampleRate))
        let contextPad = Int(0.80 * Double(sampleRate))
        let minIsland = Int(0.24 * Double(sampleRate))
        let fadeLen = max(1, Int(0.02 * Double(sampleRate)))

        for island in islands {
            let spks = island.speakers
            let b0 = max(0, Int(island.start * Double(sampleRate)) - collar)
            let e0 = min(n, Int(island.end * Double(sampleRate)) + collar)
            var wb = max(0, b0 - contextPad)
            var we = min(n, e0 + contextPad)
            // Keep unrelated speakers outside the context window so a 2-speaker island stays strictly 2-speaker.
            for other in regions where other.speakers.contains(where: { !spks.contains($0) }) {
                let ob = Int(other.start * Double(sampleRate))
                let oe = Int(other.end * Double(sampleRate))
                if oe <= b0 { wb = max(wb, oe) }
                if ob >= e0 { we = min(we, ob) }
            }
            guard we - wb >= minIsland else { continue }
            let windowSlice = Array(mono[wb..<we])
            let stems = try separateWindow(windowSlice, min(spks.count, 4))
            let kCount = min(stems.count, spks.count)
            guard kCount >= 2 else { continue }

            // Align stems -> island speakers by solo-context energy correlation, falling back to voiceprints.
            var scores = Array(repeating: Array(repeating: 0.0, count: kCount), count: kCount)
            var totalScore = 0.0
            for other in regions where other.speakers.count == 1 {
                guard let spkIdx = spks.prefix(kCount).firstIndex(of: other.speakers[0]) else { continue }
                let ob = max(wb, Int(other.start * Double(sampleRate))) - wb
                let oe = min(we, Int(other.end * Double(sampleRate))) - wb
                guard oe > ob else { continue }
                for sIdx in 0..<kCount {
                    var sumSq: Float = 0
                    stems[sIdx].withUnsafeBufferPointer { buf in
                        vDSP_svesq(buf.baseAddress! + ob, 1, &sumSq, vDSP_Length(oe - ob))
                    }
                    scores[spkIdx][sIdx] += Double(sumSq)
                    totalScore += Double(sumSq)
                }
            }
            let perm: [Int]
            if totalScore > 1e-4 {
                perm = bestPermutation(scores: scores)
            } else if let vp = voiceprintAlign?(Array(stems.prefix(kCount)), Array(spks.prefix(kCount))), vp.count == kCount {
                perm = vp
            } else {
                perm = Array(0..<kCount)
            }

            let lb = b0 - wb
            let segLen = e0 - b0
            let fade = min(fadeLen, segLen / 4)
            for spkIdx in 0..<kCount {
                let spk = spks[spkIdx]
                let stem = stems[perm[spkIdx]]
                let hasLeft = b0 > 0 && perWeight[spk]![b0 - 1] > 0
                let hasRight = e0 < n && perWeight[spk]![e0] > 0
                for idx in 0..<segLen {
                    var w: Float = 1.0
                    if fade > 0 && hasLeft && idx < fade { w = Float(idx) / Float(fade) }
                    if fade > 0 && hasRight && idx >= segLen - fade { w = min(w, Float(segLen - 1 - idx) / Float(fade)) }
                    let dst = b0 + idx
                    perSpeaker[spk]![dst] = perSpeaker[spk]![dst] * (1.0 - w) + stem[lb + idx] * w
                    perWeight[spk]![dst] = max(perWeight[spk]![dst], 1.0)
                }
                let cur = bounds[spk]!
                bounds[spk] = (min(cur.start, b0), max(cur.end, e0))
            }
        }

        var tracks = [SeparatedTrack]()
        for spk in allSpeakers {
            guard let b = bounds[spk], b.end > b.start else { continue }
            let slice = Array(perSpeaker[spk]![b.start..<b.end])
            tracks.append(SeparatedTrack(
                speaker: spk,
                start: Double(b.start) / Double(sampleRate),
                end: Double(b.end) / Double(sampleRate),
                audio: MLXArray(slice),
                samples: slice
            ))
        }
        return tracks.sorted { ($0.start, $0.speaker) < ($1.start, $1.speaker) }
    }
}
