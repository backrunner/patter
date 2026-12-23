import Accelerate
import Foundation
import MLX

/// Native Swift MLX implementation of Alibaba 3D-Speaker CAM++ bilingual (Chinese + English)
/// speaker verification encoder (Apache-2.0, `actnowai/CAMPPlus-zh-en-16k-MLX-fp16`, ~13.3 MiB fp16).
///
/// Maps 16 kHz mono speech into a 192-dimensional L2-normalized speaker voiceprint in ~8–15 ms on
/// Apple Silicon:
/// - Accelerate `vDSP` Kaldi-exact 80-dim log-mel filterbank (25 ms / 10 ms, Povey window, preemphasis 0.97, CMN)
/// - Load-time BatchNorm folding (`scale * x + shift`) across all 2D ResNet + 52 Dense-TDNN layers
/// - Exact `ceil_mode=true` multi-granularity segment pooling (`seg_len = 100`) & unbiased `StatsPool`
final class CAMPlusPlusEncoder: VoiceprintEncoder {
    let embeddingDimension = 192
    let recommendedMatchThreshold: Float = 0.66
    let recommendedSplitThreshold: Float = 0.65
    enum EncoderError: LocalizedError {
        case missingWeight(String)
        case invalidAudio(String)
        var errorDescription: String? {
            switch self {
            case .missingWeight(let key): return "Missing or mismatched CAM++ weight: \(key)"
            case .invalidAudio(let msg): return msg
            }
        }
    }

    private static let compiledBNReLU: @Sendable (MLXArray, MLXArray, MLXArray) -> MLXArray = MLX.compile(shapeless: true) { x, s, b in
        MLX.maximum(x * s + b, Float(0))
    }

    private static let compiledBNAddReLU: @Sendable (MLXArray, MLXArray, MLXArray, MLXArray) -> MLXArray = MLX.compile(shapeless: true) { x, s, b, sc in
        MLX.maximum((x * s + b) + sc, Float(0))
    }

    private static let compiledReLU: @Sendable (MLXArray) -> MLXArray = MLX.compile(shapeless: true) { x in
        MLX.maximum(x, Float(0))
    }

    private static let compiledMaskGate: @Sendable (MLXArray, MLXArray) -> MLXArray = MLX.compile(shapeless: true) { y, logits in
        y * MLX.sigmoid(logits)
    }

    private struct FoldedBN {
        let scale: MLXArray
        let shift: MLXArray

        init(_ arrays: [String: MLXArray], prefix: String, channels: Int, affine: Bool = true, asFloat32: Bool = false) throws {
            guard let meanRaw = arrays["\(prefix).running_mean"], meanRaw.shape == [channels],
                  let varRaw = arrays["\(prefix).running_var"], varRaw.shape == [channels] else {
                throw EncoderError.missingWeight("\(prefix).running_mean/running_var")
            }
            let mean = meanRaw.asType(.float32)
            let invStd = MLX.rsqrt(varRaw.asType(.float32) + Float(1e-5))
            let s: MLXArray
            let b: MLXArray
            if affine {
                guard let wRaw = arrays["\(prefix).weight"], wRaw.shape == [channels],
                      let bRaw = arrays["\(prefix).bias"], bRaw.shape == [channels] else {
                    throw EncoderError.missingWeight("\(prefix).weight/bias")
                }
                s = wRaw.asType(.float32) * invStd
                b = bRaw.asType(.float32) - mean * s
            } else {
                s = invStd
                b = -mean * invStd
            }
            scale = asFloat32 ? s : s.asType(.float16)
            shift = asFloat32 ? b : b.asType(.float16)
        }

        func callAsFunction(_ x: MLXArray) -> MLXArray {
            x * scale + shift
        }

        func relu(_ x: MLXArray) -> MLXArray {
            CAMPlusPlusEncoder.compiledBNReLU(x, scale, shift)
        }
    }

    private struct ResBlock2D {
        let conv1W: MLXArray
        let bn1: FoldedBN
        let conv2W: MLXArray
        let bn2: FoldedBN
        let shortcutW: MLXArray?
        let shortcutBN: FoldedBN?
        let freqStride: Int

        init(_ arrays: [String: MLXArray], prefix: String, channels: Int, freqStride: Int) throws {
            self.freqStride = freqStride
            conv1W = try CAMPlusPlusEncoder.loadF16(arrays, "\(prefix).conv1.weight", shape: [channels, 3, 3, channels])
            bn1 = try FoldedBN(arrays, prefix: "\(prefix).bn1", channels: channels)
            conv2W = try CAMPlusPlusEncoder.loadF16(arrays, "\(prefix).conv2.weight", shape: [channels, 3, 3, channels])
            bn2 = try FoldedBN(arrays, prefix: "\(prefix).bn2", channels: channels)
            if freqStride != 1 {
                shortcutW = try CAMPlusPlusEncoder.loadF16(arrays, "\(prefix).shortcut_conv.weight", shape: [channels, 1, 1, channels])
                shortcutBN = try FoldedBN(arrays, prefix: "\(prefix).shortcut_bn", channels: channels)
            } else {
                shortcutW = nil
                shortcutBN = nil
            }
        }

        func callAsFunction(_ x: MLXArray) -> MLXArray {
            let s1 = IntOrPair((freqStride, 1))
            let out1 = bn1.relu(MLX.conv2d(x, conv1W, stride: s1, padding: IntOrPair((1, 1))))
            let conv2Out = MLX.conv2d(out1, conv2W, stride: IntOrPair((1, 1)), padding: IntOrPair((1, 1)))
            let sc: MLXArray
            if let sw = shortcutW, let sbn = shortcutBN {
                sc = sbn(MLX.conv2d(x, sw, stride: s1, padding: IntOrPair((0, 0))))
            } else {
                sc = x
            }
            return CAMPlusPlusEncoder.compiledBNAddReLU(conv2Out, bn2.scale, bn2.shift, sc)
        }
    }

    private struct CAMLayer {
        let bn1: FoldedBN
        let linear1W: MLXArray    // f16 [inCh, 128]
        let bn2: FoldedBN
        let localW: MLXArray      // f16 [32, 3, 128]
        let camL1W: MLXArray      // f16 [128, 64]
        let camL1B: MLXArray      // f16 [64]
        let camL2W: MLXArray      // f16 [64, 32]
        let camL2B: MLXArray      // f16 [32]
        let dilation: Int

        init(_ arrays: [String: MLXArray], prefix: String, inChannels: Int, dilation: Int) throws {
            self.dilation = dilation
            bn1 = try FoldedBN(arrays, prefix: "\(prefix).bn1", channels: inChannels)
            linear1W = try CAMPlusPlusEncoder.loadConv1x1T(arrays, "\(prefix).linear1.weight", inDim: inChannels, outDim: 128)
            bn2 = try FoldedBN(arrays, prefix: "\(prefix).bn2", channels: 128)
            localW = try CAMPlusPlusEncoder.loadF16(arrays, "\(prefix).cam.linear_local.weight", shape: [32, 3, 128])
            camL1W = try CAMPlusPlusEncoder.loadConv1x1T(arrays, "\(prefix).cam.linear1.weight", inDim: 128, outDim: 64)
            camL1B = try CAMPlusPlusEncoder.loadF16(arrays, "\(prefix).cam.linear1.bias", shape: [64])
            camL2W = try CAMPlusPlusEncoder.loadConv1x1T(arrays, "\(prefix).cam.linear2.weight", inDim: 64, outDim: 32)
            camL2B = try CAMPlusPlusEncoder.loadF16(arrays, "\(prefix).cam.linear2.bias", shape: [32])
        }

        func callAsFunction(_ x: MLXArray) -> MLXArray {
            var h = MLX.matmul(bn1.relu(x), linear1W)
            h = bn2.relu(h)
            let y = MLX.conv1d(h, localW, stride: 1, padding: dilation, dilation: dilation)
            let globalMean = h.mean(axis: 1, keepDims: true)
            let seg = CAMPlusPlusEncoder.segmentAveragePool(h, segLen: 100)
            let ctx = globalMean + seg
            let m1 = CAMPlusPlusEncoder.compiledReLU(MLX.addMM(camL1B, ctx, camL1W))
            let gated = CAMPlusPlusEncoder.compiledMaskGate(y, MLX.addMM(camL2B, m1, camL2W))
            return MLX.concatenated([x, gated], axis: -1)
        }
    }

    private struct TransitLayer {
        let bn: FoldedBN
        let linearW: MLXArray

        init(_ arrays: [String: MLXArray], prefix: String, inChannels: Int, outChannels: Int) throws {
            bn = try FoldedBN(arrays, prefix: "\(prefix).bn", channels: inChannels)
            linearW = try CAMPlusPlusEncoder.loadConv1x1T(arrays, "\(prefix).linear.weight", inDim: inChannels, outDim: outChannels)
        }

        func callAsFunction(_ x: MLXArray) -> MLXArray {
            MLX.matmul(bn.relu(x), linearW)
        }
    }

    private let headConv1W: MLXArray
    private let headBN1: FoldedBN
    private let headLayer1_0: ResBlock2D
    private let headLayer1_1: ResBlock2D
    private let headLayer2_0: ResBlock2D
    private let headLayer2_1: ResBlock2D
    private let headConv2W: MLXArray
    private let headBN2: FoldedBN
    private let tdnnW: MLXArray
    private let tdnnBN: FoldedBN
    private let blocks: [[CAMLayer]]
    private let transits: [TransitLayer]
    private let outBN: FoldedBN
    private let denseWT: MLXArray
    private let denseBN: FoldedBN

    private static func loadF16(_ arrays: [String: MLXArray], _ key: String, shape: [Int]) throws -> MLXArray {
        guard let arr = arrays[key], arr.shape == shape else {
            throw EncoderError.missingWeight(key)
        }
        return arr.dtype == .float16 ? arr : arr.asType(.float16)
    }

    private static func loadConv1x1T(_ arrays: [String: MLXArray], _ key: String, inDim: Int, outDim: Int) throws -> MLXArray {
        try loadF16(arrays, key, shape: [outDim, 1, inDim]).squeezed(axis: 1).transposed(1, 0)
    }

    init(directory: URL) throws {
        let candidates = ["model.safetensors", "model_fp16.safetensors", "model_fp32.safetensors"]
        guard let fileURL = candidates.map({ directory.appending(path: $0) })
            .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw EncoderError.missingWeight("model.safetensors")
        }
        let arrays = try loadArrays(url: fileURL)

        headConv1W = try Self.loadF16(arrays, "head.conv1.weight", shape: [32, 3, 3, 1])
        headBN1 = try FoldedBN(arrays, prefix: "head.bn1", channels: 32)
        headLayer1_0 = try ResBlock2D(arrays, prefix: "head.layer1.0", channels: 32, freqStride: 2)
        headLayer1_1 = try ResBlock2D(arrays, prefix: "head.layer1.1", channels: 32, freqStride: 1)
        headLayer2_0 = try ResBlock2D(arrays, prefix: "head.layer2.0", channels: 32, freqStride: 2)
        headLayer2_1 = try ResBlock2D(arrays, prefix: "head.layer2.1", channels: 32, freqStride: 1)
        headConv2W = try Self.loadF16(arrays, "head.conv2.weight", shape: [32, 3, 3, 32])
        headBN2 = try FoldedBN(arrays, prefix: "head.bn2", channels: 32)

        tdnnW = try Self.loadF16(arrays, "tdnn.linear.weight", shape: [128, 5, 320])
        tdnnBN = try FoldedBN(arrays, prefix: "tdnn.bn", channels: 128)

        let blockSpecs: [(layers: Int, dilation: Int)] = [(12, 1), (24, 2), (16, 2)]
        var ch = 128
        var builtBlocks = [[CAMLayer]]()
        var builtTransits = [TransitLayer]()
        for (bIdx, spec) in blockSpecs.enumerated() {
            var layers = [CAMLayer]()
            layers.reserveCapacity(spec.layers)
            for lIdx in 0..<spec.layers {
                layers.append(try CAMLayer(arrays, prefix: "blocks.\(bIdx).layers.\(lIdx)", inChannels: ch, dilation: spec.dilation))
                ch += 32
            }
            builtBlocks.append(layers)
            builtTransits.append(try TransitLayer(arrays, prefix: "transits.\(bIdx)", inChannels: ch, outChannels: ch / 2))
            ch /= 2
        }
        blocks = builtBlocks
        transits = builtTransits

        outBN = try FoldedBN(arrays, prefix: "out_bn", channels: 512)
        denseWT = try Self.loadF16(arrays, "dense.weight", shape: [192, 1024]).transposed(1, 0)
        denseBN = try FoldedBN(arrays, prefix: "dense_bn", channels: 192, affine: false, asFloat32: true)

        // Materialize pre-folded parameters and drop load-time buffers immediately.
        eval(headConv1W, headConv2W, tdnnW, denseWT, denseBN.scale, denseBN.shift)
        for t in transits { eval(t.linearW, t.bn.scale, t.bn.shift) }
        Memory.clearCache()
    }

    /// Exact PyTorch `F.avg_pool1d(x, seg_len, stride=seg_len, ceil_mode=True)` broadcast back to `[B, T, C]`.
    private static func segmentAveragePool(_ x: MLXArray, segLen: Int) -> MLXArray {
        let b = x.dim(0)
        let t = x.dim(1)
        let c = x.dim(2)
        let fullCount = t / segLen
        let rem = t % segLen
        if fullCount == 0 {
            return MLX.broadcast(x.mean(axis: 1, keepDims: true), to: [b, t, c])
        }
        let fullLen = fullCount * segLen
        let fullPart = x[0..., 0..<fullLen, 0...].reshaped(b, fullCount, segLen, c)
        let fullMean = MLX.broadcast(fullPart.mean(axis: 2, keepDims: true), to: [b, fullCount, segLen, c])
            .reshaped(b, fullLen, c)
        if rem == 0 {
            return fullMean
        }
        let tailMean = MLX.broadcast(x[0..., fullLen..<t, 0...].mean(axis: 1, keepDims: true), to: [b, rem, c])
        return MLX.concatenated([fullMean, tailMean], axis: 1)
    }

    // MARK: - Kaldi 80-dim Log-Mel Filterbank (16 kHz, 25 ms / 10 ms, Povey, preemphasis 0.97, CMN)

    private static let poveyWindow: [Float] = {
        let n = 400
        return (0..<n).map { i in
            let hann = 0.5 - 0.5 * cos(2.0 * Double.pi * Double(i) / Double(n - 1))
            return Float(pow(max(hann, 0.0), 0.85))
        }
    }()

    /// Row-major `[257, 80]` Kaldi triangular mel filterbank matrix (20 Hz – 8000 Hz).
    private static let kaldiMelBank: [Float] = {
        let numBins = 257
        let numMel = 80
        let sr = 16_000.0
        let nfft = 512.0
        func hz2mel(_ f: Double) -> Double { 1127.0 * log(1.0 + f / 700.0) }
        let lowM = hz2mel(20.0)
        let highM = hz2mel(sr / 2.0)
        let edges = (0...(numMel + 1)).map { lowM + (highM - lowM) * Double($0) / Double(numMel + 1) }
        var fb = [Float](repeating: 0, count: numBins * numMel)
        for k in 0..<numBins {
            let mFreq = hz2mel(Double(k) * sr / nfft)
            for m in 0..<numMel {
                let l = edges[m], c = edges[m + 1], r = edges[m + 2]
                let up = (mFreq - l) / (c - l)
                let dn = (r - mFreq) / (r - c)
                fb[k * numMel + m] = Float(max(0.0, min(up, dn)))
            }
        }
        return fb
    }()

    // vDSP FFTSetup is immutable after creation and safe to reuse across calls.
    private nonisolated(unsafe) static let fftSetup: FFTSetup = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2))!

    /// Computes `[numFrames, 80]` mean-normalized Kaldi log-mel filterbank features.
    static func kaldiFBank(_ samples: [Float]) -> (data: [Float], frames: Int) {
        let frameLen = 400
        let frameShift = 160
        let nfft = 512
        let halfN = 256
        let numBins = 257
        let numMel = 80

        let padded: [Float] = samples.count < frameLen
            ? samples + [Float](repeating: 0, count: frameLen - samples.count)
            : samples
        let numFrames = 1 + (padded.count - frameLen) / frameShift
        let window = poveyWindow
        let melBank = kaldiMelBank

        var powerMatrix = [Float](repeating: 0, count: numFrames * numBins)
        var frameBuf = [Float](repeating: 0, count: nfft)
        var realp = [Float](repeating: 0, count: halfN)
        var imagp = [Float](repeating: 0, count: halfN)

        for f in 0..<numFrames {
            let start = f * frameShift
            var mean: Float = 0
            padded.withUnsafeBufferPointer { src in
                vDSP_meanv(src.baseAddress! + start, 1, &mean, vDSP_Length(frameLen))
            }
            // DC removal + preemphasis 0.97 + Povey window
            var prev = padded[start] - mean
            frameBuf[0] = prev * (1.0 - 0.97) * window[0]
            for i in 1..<frameLen {
                let cur = padded[start + i] - mean
                frameBuf[i] = (cur - 0.97 * prev) * window[i]
                prev = cur
            }
            for i in frameLen..<nfft { frameBuf[i] = 0 }

            realp.withUnsafeMutableBufferPointer { rBuf in
                imagp.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    frameBuf.withUnsafeBytes { raw in
                        let cPtr = raw.bindMemory(to: DSPComplex.self).baseAddress!
                        vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(halfN))
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, 9, FFTDirection(kFFTDirection_Forward))
                    let rowBase = f * numBins
                    // vDSP_fft_zrip scales output by 2.0 -> divide power by 4.0.
                    powerMatrix[rowBase] = 0.25 * rBuf[0] * rBuf[0]
                    powerMatrix[rowBase + halfN] = 0.25 * iBuf[0] * iBuf[0]
                    for k in 1..<halfN {
                        let r = rBuf[k], im = iBuf[k]
                        powerMatrix[rowBase + k] = 0.25 * (r * r + im * im)
                    }
                }
            }
        }

        // Matrix multiply [numFrames, 257] x [257, 80] -> [numFrames, 80] via Accelerate.
        var feats = [Float](repeating: 0, count: numFrames * numMel)
        vDSP_mmul(powerMatrix, 1, melBank, 1, &feats, 1,
                  vDSP_Length(numFrames), vDSP_Length(numMel), vDSP_Length(numBins))

        // Vectorized floor + natural log via Accelerate vvlogf + per-mel-bin CMN.
        var lo: Float = 1e-10
        var hi: Float = Float.greatestFiniteMagnitude
        let totalCount = feats.count
        vDSP_vclip(feats, 1, &lo, &hi, &feats, 1, vDSP_Length(totalCount))
        var n32 = Int32(totalCount)
        vvlogf(&feats, feats, &n32)

        var colMeans = [Float](repeating: 0, count: numMel)
        for f in 0..<numFrames {
            let base = f * numMel
            feats.withUnsafeBufferPointer { src in
                vDSP_vadd(colMeans, 1, src.baseAddress! + base, 1, &colMeans, 1, vDSP_Length(numMel))
            }
        }
        var invF = 1.0 / Float(max(1, numFrames))
        vDSP_vsmul(colMeans, 1, &invF, &colMeans, 1, vDSP_Length(numMel))
        for f in 0..<numFrames {
            let base = f * numMel
            feats.withUnsafeMutableBufferPointer { dst in
                vDSP_vsub(colMeans, 1, dst.baseAddress! + base, 1, dst.baseAddress! + base, 1, vDSP_Length(numMel))
            }
        }
        return (feats, numFrames)
    }

    /// Computes a 192-dimensional L2-normalized speaker voiceprint from 16 kHz mono PCM samples.
    func embed(_ samples: [Float]) -> [Float]? {
        guard samples.count >= 4_000 else { return nil } // >= 0.25 s required for reliable voiceprint
        // Cap long tracks at 15 s centered/trimmed for bounded latency (~12 ms).
        let capped = samples.count > 240_000 ? Array(samples.prefix(240_000)) : samples
        let (feats, numFrames) = Self.kaldiFBank(capped)
        guard numFrames >= 10 else { return nil }

        // [numFrames, 80] -> [1, 80, numFrames, 1] (NHWC with H=freq, W=time)
        var x = MLXArray(feats, [numFrames, 80]).transposed(1, 0).reshaped(1, 80, numFrames, 1).asType(.float16)
        x = headBN1.relu(MLX.conv2d(x, headConv1W, stride: IntOrPair((1, 1)), padding: IntOrPair((1, 1))))
        x = headLayer1_0(x)
        x = headLayer1_1(x)
        x = headLayer2_0(x)
        x = headLayer2_1(x)
        x = headBN2.relu(MLX.conv2d(x, headConv2W, stride: IntOrPair((2, 1)), padding: IntOrPair((1, 1))))

        // [1, 10, T, 32] -> [1, T, 32 * 10 = 320] (matches PyTorch (B, C, F, T).reshape(B, C*F, T))
        let fDim = x.dim(1), tDim = x.dim(2), cDim = x.dim(3)
        x = x.transposed(0, 2, 3, 1).reshaped(1, tDim, cDim * fDim)
        x = tdnnBN.relu(MLX.conv1d(x, tdnnW, stride: 2, padding: 2))

        for bIdx in 0..<blocks.count {
            for layer in blocks[bIdx] {
                x = layer(x)
            }
            x = transits[bIdx](x)
            asyncEval(x)
        }

        let outF32 = outBN.relu(x).asType(.float32) // [1, T', 512]
        let tOut = max(1, outF32.dim(1))
        let mean = outF32.mean(axis: 1) // [1, 512]
        let diff = outF32 - mean.expandedDimensions(axis: 1)
        let denom = Float(max(1, tOut - 1))
        let std = MLX.sqrt(MLX.maximum((diff * diff).sum(axis: 1) / denom, Float(1e-12)))
        let stats = MLX.concatenated([mean, std], axis: -1).asType(.float16) // [1, 1024]

        let rawEmb = MLX.matmul(stats, denseWT).asType(.float32)
        let normed = denseBN(rawEmb)
        let l2 = normed / MLX.maximum(MLX.sqrt((normed * normed).sum(axis: -1, keepDims: true)), Float(1e-12))
        eval(l2)
        return l2[0].asArray(Float.self)
    }

    /// Batched GPU voiceprint extraction for CAM++ with length bucketing & exact masked unbiased StatsPool.
    func embedBatch(_ clips: [[Float]]) -> [[Float]?] {
        guard !clips.isEmpty else { return [] }
        if clips.count == 1 { return [embed(clips[0])] }

        var results = [[Float]?](repeating: nil, count: clips.count)
        struct Prepared {
            let index: Int
            let feats: [Float]
            let frames: Int
        }
        var valid = [Prepared]()
        valid.reserveCapacity(clips.count)
        for (idx, clip) in clips.enumerated() {
            guard clip.count >= 4_000 else { continue }
            let capped = clip.count > 240_000 ? Array(clip.prefix(240_000)) : clip
            let (feats, numFrames) = Self.kaldiFBank(capped)
            guard numFrames >= 10 else { continue }
            valid.append(Prepared(index: idx, feats: feats, frames: numFrames))
        }
        guard !valid.isEmpty else { return results }
        if valid.count == 1 {
            results[valid[0].index] = embed(clips[valid[0].index])
            return results
        }

        let sorted = valid.sorted { $0.frames < $1.frames }
        var buckets = [[Prepared]]()
        var currentBucket = [sorted[0]]
        for item in sorted.dropFirst() {
            if Double(item.frames) <= Double(currentBucket[0].frames) * 1.5 && currentBucket.count < 8 {
                currentBucket.append(item)
            } else {
                buckets.append(currentBucket)
                currentBucket = [item]
            }
        }
        buckets.append(currentBucket)

        for bucket in buckets {
            if bucket.count == 1 {
                results[bucket[0].index] = embed(clips[bucket[0].index])
                continue
            }
            let b = bucket.count
            let maxFrames = bucket.map(\.frames).max()!
            var paddedBatch = [Float](repeating: 0, count: b * maxFrames * 80)
            paddedBatch.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                for (row, item) in bucket.enumerated() {
                    let count = item.frames * 80
                    item.feats.withUnsafeBufferPointer { src in
                        guard let srcBase = src.baseAddress else { return }
                        dstBase.advanced(by: row * maxFrames * 80).update(from: srcBase, count: count)
                    }
                }
            }
            var x = MLXArray(paddedBatch, [b, maxFrames, 80]).transposed(0, 2, 1).reshaped(b, 80, maxFrames, 1).asType(.float16)
            x = headBN1.relu(MLX.conv2d(x, headConv1W, stride: IntOrPair((1, 1)), padding: IntOrPair((1, 1))))
            x = headLayer1_0(x)
            x = headLayer1_1(x)
            x = headLayer2_0(x)
            x = headLayer2_1(x)
            x = headBN2.relu(MLX.conv2d(x, headConv2W, stride: IntOrPair((2, 1)), padding: IntOrPair((1, 1))))

            let fDim = x.dim(1), tDim = x.dim(2), cDim = x.dim(3)
            x = x.transposed(0, 2, 3, 1).reshaped(b, tDim, cDim * fDim)
            x = tdnnBN.relu(MLX.conv1d(x, tdnnW, stride: 2, padding: 2))

            for bIdx in 0..<blocks.count {
                for layer in blocks[bIdx] {
                    x = layer(x)
                }
                x = transits[bIdx](x)
                asyncEval(x)
            }

            let outF32 = outBN.relu(x).asType(.float32) // [B, tOutMax, 512]
            let tOutMax = max(1, outF32.dim(1))
            var maskData = [Float](repeating: 0, count: b * tOutMax)
            var countsData = [Float](repeating: 1, count: b)
            var unbiasedData = [Float](repeating: 1, count: b)
            for (row, item) in bucket.enumerated() {
                let validT = max(1, min(tOutMax, (item.frames + 1) / 2))
                countsData[row] = Float(validT)
                unbiasedData[row] = Float(max(1, validT - 1))
                for t in 0..<validT { maskData[row * tOutMax + t] = 1.0 }
            }
            let mask = MLXArray(maskData, [b, tOutMax, 1])
            let counts = MLXArray(countsData, [b, 1])
            let denoms = MLXArray(unbiasedData, [b, 1])

            let mean = (outF32 * mask).sum(axis: 1) / counts
            let diff = (outF32 - mean.expandedDimensions(axis: 1)) * mask
            let std = MLX.sqrt(MLX.maximum((diff * diff).sum(axis: 1) / denoms, Float(1e-12)))
            let stats = MLX.concatenated([mean, std], axis: -1).asType(.float16)

            let rawEmb = MLX.matmul(stats, denseWT).asType(.float32)
            let normed = denseBN(rawEmb)
            let l2 = normed / MLX.maximum(MLX.sqrt((normed * normed).sum(axis: -1, keepDims: true)), Float(1e-12))
            eval(l2)
            let flat = l2.asArray(Float.self)
            for (row, item) in bucket.enumerated() {
                let start = row * 192
                results[item.index] = Array(flat[start..<(start + 192)])
            }
        }
        return results
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return dot
    }
}

/// Persistent voiceprint-backed speaker identity resolver & sub-track speaker-change splitter.
///
/// Solves three core limitations of fixed-slot neural diarizers (like 4-speaker Sortformer):
/// 1. **Same-gender collapse recovery**: splits long tracks at internal silence pauses whenever
///    the left and right speech bursts carry distinct speaker voiceprints (`cosine < splitThreshold`).
/// 2. **Unlimited persistent speaker IDs**: maps local diarizer IDs onto persistent per-source
///    voiceprint centroids (`Speaker 1..N`, no 4-speaker ceiling, no cross-chunk ID drift).
/// 3. **100%-overlap stem alignment**: matches separated stems directly to known meeting centroids
///    even when no solo speech exists in the current chunk.
final class SpeakerIdentityResolver {
    struct Profile {
        let id: Int
        var centroid: [Float]
        var updates: Int
    }

    private struct SourceState {
        var profiles: [Profile] = []
        var hintMap: [Int: Int] = [:] // local diarizer speaker ID -> persistent global ID
        var nextID: Int = 1
    }

    private var sources: [String: SourceState] = [:]
    private var recentSources: [String] = []
    private let maxSources = 16
    private let maxProfilesPerSource = 32

    var matchThreshold: Float
    var splitThreshold: Float
    private var activeDimension: Int?

    init(matchThreshold: Float = 0.66, splitThreshold: Float = 0.65) {
        self.matchThreshold = matchThreshold
        self.splitThreshold = splitThreshold
    }

    func configure(for encoder: any VoiceprintEncoder) {
        matchThreshold = encoder.recommendedMatchThreshold
        splitThreshold = encoder.recommendedSplitThreshold
        if let prev = activeDimension, prev != encoder.embeddingDimension {
            reset()
        }
        activeDimension = encoder.embeddingDimension
    }

    func reset() {
        sources.removeAll()
        recentSources.removeAll()
    }

    private func touch(_ source: String) {
        recentSources.removeAll { $0 == source }
        recentSources.append(source)
        if recentSources.count > maxSources {
            sources.removeValue(forKey: recentSources.removeFirst())
        }
    }

    private static func sliceRMS(_ samples: [Float], range: Range<Int>) -> Float {
        let count = range.count
        guard count > 0 else { return 0 }
        var sumSq: Float = 0
        samples.withUnsafeBufferPointer { buf in
            vDSP_svesq(buf.baseAddress! + range.lowerBound, 1, &sumSq, vDSP_Length(count))
        }
        return sqrt(sumSq / Float(count))
    }

    /// Recursively splits long collapsed tracks (>= 4.8 s) whenever two distinct speakers were
    /// merged onto the same diarizer track (e.g. two same-gender speakers talking sequentially).
    /// Evaluates both genuine silence pauses (>= 140 ms) and coarse 0.5 s sliding boundaries
    /// (snapped to local quiet minima) so even zero-gap handoffs split accurately without
    /// ever chopping short single-speaker utterances.
    func splitCollapsedTrack(
        _ track: MossFormer2Separator.SeparatedTrack,
        sampleRate: Int = 16_000,
        embed: ([Float]) -> [Float]?,
        embedBatch: (([[Float]]) -> [[Float]?])? = nil
    ) -> [MossFormer2Separator.SeparatedTrack] {
        let samples = track.samples
        let minTrackLen = Int(4.8 * Double(sampleRate))
        let minBurst = Int(1.8 * Double(sampleRate))
        guard samples.count >= minTrackLen, samples.count >= minBurst * 2 else { return [track] }

        let hop = max(1, sampleRate / 50) // 20 ms
        let frames = (samples.count + hop - 1) / hop
        var rms = [Float](repeating: 0, count: frames)
        let trackRMS = Self.sliceRMS(samples, range: 0..<samples.count)
        guard trackRMS > 0.008 else { return [track] }

        for f in 0..<frames {
            let b = f * hop
            let e = min(samples.count, b + hop)
            rms[f] = Self.sliceRMS(samples, range: b..<e)
        }

        let quietThresh = max(Float(0.004), trackRMS * 0.16)
        let minEdgeFrames = minBurst / hop
        var candidates = [Int]()
        var f = minEdgeFrames
        while f < frames - minEdgeFrames {
            if rms[f] < quietThresh {
                let valleyStart = f
                var minIdx = f
                while f < frames - minEdgeFrames && rms[f] < quietThresh {
                    if rms[f] < rms[minIdx] { minIdx = f }
                    f += 1
                }
                if f - valleyStart >= 7 { // >= 140 ms pause
                    candidates.append(minIdx * hop)
                }
            } else {
                f += 1
            }
        }

        // 2-stage coarse-to-fine search on long tracks (>= 5.5 s):
        // Stage 1 probes coarse 1.5 s intervals (3x fewer CAM++ calls than 0.5 s grid);
        // Stage 2 refines locally (±0.5 s in 0.25 s steps) only when a voiceprint drop appears.
        if samples.count >= Int(5.5 * Double(sampleRate)) {
            let coarseStep = (sampleRate * 3) / 2 // 1.5 s
            let snapRadius = max(1, Int(0.25 * Double(sampleRate)) / hop)
            var pos = minBurst
            while pos <= samples.count - minBurst {
                let centerF = pos / hop
                let lo = max(minEdgeFrames, centerF - snapRadius)
                let hi = min(frames - minEdgeFrames - 1, centerF + snapRadius)
                var bestF = centerF
                if lo <= hi {
                    for idx in lo...hi where rms[idx] < rms[bestF] { bestF = idx }
                }
                let cut = bestF * hop
                if !candidates.contains(where: { abs($0 - cut) < sampleRate / 3 }) {
                    candidates.append(cut)
                }
                pos += coarseStep
            }
        }
        guard !candidates.isEmpty else { return [track] }

        func similarity(at cut: Int) -> Float? {
            guard cut >= minBurst, samples.count - cut >= minBurst else { return nil }
            let leftStart = max(0, cut - sampleRate * 4)
            let rightEnd = min(samples.count, cut + sampleRate * 4)
            guard Self.sliceRMS(samples, range: leftStart..<cut) >= 0.015,
                  Self.sliceRMS(samples, range: cut..<rightEnd) >= 0.015 else { return nil }
            guard let embL = embed(Array(samples[leftStart..<cut])),
                  let embR = embed(Array(samples[cut..<rightEnd])) else { return nil }
            return CAMPlusPlusEncoder.cosine(embL, embR)
        }

        // Stage 1: coarse evaluation (batched on GPU when `embedBatch` is provided!)
        var bestCut: Int?
        var lowestSim: Float = 2.0
        if let embedBatch, candidates.count >= 2 {
            var validCuts = [Int]()
            var batchClips = [[Float]]()
            batchClips.reserveCapacity(candidates.count * 2)
            for cut in candidates {
                guard cut >= minBurst, samples.count - cut >= minBurst else { continue }
                let leftStart = max(0, cut - sampleRate * 4)
                let rightEnd = min(samples.count, cut + sampleRate * 4)
                guard Self.sliceRMS(samples, range: leftStart..<cut) >= 0.015,
                      Self.sliceRMS(samples, range: cut..<rightEnd) >= 0.015 else { continue }
                validCuts.append(cut)
                batchClips.append(Array(samples[leftStart..<cut]))
                batchClips.append(Array(samples[cut..<rightEnd]))
            }
            if !batchClips.isEmpty {
                let embs = embedBatch(batchClips)
                for (i, cut) in validCuts.enumerated() {
                    guard let embL = embs[i * 2], let embR = embs[i * 2 + 1] else { continue }
                    let sim = CAMPlusPlusEncoder.cosine(embL, embR)
                    if sim < lowestSim {
                        lowestSim = sim
                        bestCut = cut
                    }
                }
            }
        } else {
            for cut in candidates {
                guard let sim = similarity(at: cut) else { continue }
                if sim < lowestSim {
                    lowestSim = sim
                    bestCut = cut
                }
            }
        }

        // Stage 2: local refinement around the strongest drop to snap tightly to the turn boundary
        if let anchor = bestCut, lowestSim < splitThreshold + 0.08 {
            let fineStep = sampleRate / 4 // 0.25 s
            let snapRadius = max(1, Int(0.12 * Double(sampleRate)) / hop)
            for delta in [-2 * fineStep, -fineStep, fineStep, 2 * fineStep] {
                let rawCut = anchor + delta
                guard rawCut >= minBurst, samples.count - rawCut >= minBurst else { continue }
                let centerF = rawCut / hop
                let lo = max(minEdgeFrames, centerF - snapRadius)
                let hi = min(frames - minEdgeFrames - 1, centerF + snapRadius)
                var bestF = centerF
                if lo <= hi {
                    for idx in lo...hi where rms[idx] < rms[bestF] { bestF = idx }
                }
                let refinedCut = bestF * hop
                if abs(refinedCut - anchor) < sampleRate / 8 { continue }
                if let sim = similarity(at: refinedCut), sim < lowestSim {
                    lowestSim = sim
                    bestCut = refinedCut
                }
            }
        }

        guard let cut = bestCut, lowestSim < splitThreshold else { return [track] }
        let splitTime = track.start + Double(cut) / Double(sampleRate)
        let leftSamples = Array(samples[0..<cut])
        let rightSamples = Array(samples[cut..<samples.count])
        let leftTrack = MossFormer2Separator.SeparatedTrack(
            speaker: track.speaker, start: track.start, end: splitTime,
            audio: MLXArray(leftSamples), samples: leftSamples
        )
        let rightTrack = MossFormer2Separator.SeparatedTrack(
            speaker: -1, start: splitTime, end: track.end,
            audio: MLXArray(rightSamples), samples: rightSamples
        )
        return splitCollapsedTrack(leftTrack, sampleRate: sampleRate, embed: embed, embedBatch: embedBatch)
            + splitCollapsedTrack(rightTrack, sampleRate: sampleRate, embed: embed, embedBatch: embedBatch)
    }

    /// Maps an utterance's voiceprint to a persistent global speaker ID for `source`, registering
    /// a new speaker profile when cosine similarity falls below `matchThreshold`.
    /// Any speaker ID in `excluding` (e.g. an already-assigned simultaneously overlapping speaker)
    /// is never reused for this utterance.
    func resolveSpeaker(
        source: String,
        embedding: [Float],
        hintSpeaker: Int?,
        updateCentroid: Bool = true,
        excluding: Set<Int> = []
    ) -> Int {
        touch(source)
        var state = sources[source] ?? SourceState()
        let hintedGlobal = hintSpeaker.flatMap { state.hintMap[$0] }

        var bestIdx: Int?
        var bestSim: Float = -2.0
        for (idx, profile) in state.profiles.enumerated() where !excluding.contains(profile.id) {
            let sim = CAMPlusPlusEncoder.cosine(embedding, profile.centroid)
            if sim > bestSim {
                bestSim = sim
                bestIdx = idx
            }
        }

        let effectiveThreshold: Float = {
            if let idx = bestIdx, let hinted = hintedGlobal, state.profiles[idx].id == hinted {
                return max(0.56, matchThreshold - 0.10)
            }
            return matchThreshold
        }()

        let assignedID: Int
        if let idx = bestIdx, bestSim >= effectiveThreshold {
            assignedID = state.profiles[idx].id
            if updateCentroid {
                let alpha: Float = state.profiles[idx].updates < 4 ? 0.30 : 0.15
                var updated = zip(state.profiles[idx].centroid, embedding).map { (1.0 - alpha) * $0 + alpha * $1 }
                var normSq: Float = 0
                vDSP_svesq(updated, 1, &normSq, vDSP_Length(updated.count))
                let inv = 1.0 / sqrt(max(normSq, 1e-12))
                for i in 0..<updated.count { updated[i] *= inv }
                state.profiles[idx].centroid = updated
                state.profiles[idx].updates += 1
            }
        } else if state.profiles.count < maxProfilesPerSource {
            assignedID = state.nextID
            state.nextID += 1
            state.profiles.append(Profile(id: assignedID, centroid: embedding, updates: 1))
        } else if let idx = bestIdx {
            assignedID = state.profiles[idx].id
        } else {
            assignedID = hintSpeaker ?? 1
        }

        if let hint = hintSpeaker, hint > 0 {
            state.hintMap[hint] = assignedID
        }
        sources[source] = state
        return assignedID
    }

    /// Aligns `K` separated stems to `K` candidate diarizer speaker IDs using registered voiceprints
    /// (used when an overlap chunk has zero solo speech for energy correlation).
    func alignStems(
        source: String,
        stems: [[Float]],
        candidateSpeakers: [Int],
        embed: ([Float]) -> [Float]?,
        embedBatch: (([[Float]]) -> [[Float]?])? = nil
    ) -> [Int]? {
        guard let state = sources[source], !state.profiles.isEmpty else { return nil }
        let k = min(stems.count, candidateSpeakers.count)
        guard k >= 2 else { return nil }

        let stemClips = Array(stems.prefix(k))
        let stemEmbs = embedBatch?(stemClips) ?? stemClips.map { embed($0) }
        guard stemEmbs.allSatisfy({ $0 != nil }) else { return nil }

        var scores = Array(repeating: Array(repeating: 0.0, count: k), count: k)
        var anyKnown = false
        for spkIdx in 0..<k {
            let localID = candidateSpeakers[spkIdx]
            let targetGlobal = state.hintMap[localID] ?? localID
            guard let profile = state.profiles.first(where: { $0.id == targetGlobal }) else { continue }
            anyKnown = true
            for stemIdx in 0..<k {
                scores[spkIdx][stemIdx] = Double(CAMPlusPlusEncoder.cosine(stemEmbs[stemIdx]!, profile.centroid))
            }
        }
        guard anyKnown else { return nil }
        return MossFormer2Separator.bestPermutation(scores: scores)
    }
}
