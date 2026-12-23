import Accelerate
import Foundation
import MLX

/// Common interface for local MLX speaker-embedding (voiceprint) encoders.
protocol VoiceprintEncoder: AnyObject {
    var embeddingDimension: Int { get }
    var recommendedMatchThreshold: Float { get }
    var recommendedSplitThreshold: Float { get }
    func embed(_ samples: [Float]) -> [Float]?
    func embedBatch(_ clips: [[Float]]) -> [[Float]?]
}

extension VoiceprintEncoder {
    func embedBatch(_ clips: [[Float]]) -> [[Float]?] {
        clips.map { embed($0) }
    }
}

enum VoiceprintFactory {
    enum ModelType: String, Equatable {
        case camPlusPlus = "campplus"
        case weSpeakerResNet34 = "wespeaker-resnet34-lm"
    }

    static func detectType(in directory: URL) -> ModelType {
        let configURL = directory.appending(path: "config.json")
        if let data = try? Data(contentsOf: configURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let rawType = (json["model_type"] as? String)?.lowercased() {
            if rawType.contains("wespeaker") {
                return .weSpeakerResNet34
            }
            if rawType.contains("campplus") || rawType.contains("cam++") {
                return .camPlusPlus
            }
        }
        return .camPlusPlus
    }

    static func load(from directory: URL) throws -> any VoiceprintEncoder {
        switch detectType(in: directory) {
        case .weSpeakerResNet34:
            return try WeSpeakerResNet34Encoder(directory: directory)
        case .camPlusPlus:
            return try CAMPlusPlusEncoder(directory: directory)
        }
    }
}

/// Native Swift MLX implementation of WeSpeaker ResNet34-LM multilingual speaker verification
/// encoder (MIT, `aufklarer/WeSpeaker-ResNet34-LM-MLX`, converted from `pyannote/wespeaker-voxceleb-resnet34-LM`).
///
/// Maps 16 kHz mono speech in any language into a 256-dimensional L2-normalized voiceprint in ~3–6 ms on
/// Apple Silicon:
/// - Accelerate `vDSP` + `vvlogf` Kaldi 80-dim Hamming log-mel filterbank (25 ms / 10 ms, preemphasis 0.97, CMN)
/// - Pre-fused BatchNorm Conv2d backbone quantized to FP16 at load time (~13.3 MiB active GPU weights)
/// - Compiled Metal residual kernels (`convBiasReLU`, `residualBiasReLU`) eliminating intermediate launches
/// - Exact FP32 C*F Temporal Statistics Pooling (`mean + std` -> 5120) + linear projection + L2 norm
final class WeSpeakerResNet34Encoder: VoiceprintEncoder {
    enum EncoderError: LocalizedError {
        case missingWeight(String)
        var errorDescription: String? {
            switch self {
            case .missingWeight(let key): return "Missing or mismatched WeSpeaker weight: \(key)"
            }
        }
    }

    let embeddingDimension = 256
    let recommendedMatchThreshold: Float = 0.58
    let recommendedSplitThreshold: Float = 0.56

    // Compiled shapeless Metal kernels fusing Conv2d bias addition, residual skip, and ReLU.
    private static let biasReLU: @Sendable (MLXArray, MLXArray) -> MLXArray = MLX.compile(shapeless: true) { x, bias in
        MLX.maximum(x + bias, Float(0))
    }

    private static let residualBiasReLU: @Sendable (MLXArray, MLXArray, MLXArray) -> MLXArray = MLX.compile(shapeless: true) { out, bias, residual in
        MLX.maximum((out + bias) + residual, Float(0))
    }

    private static let maskedBiasReLU: @Sendable (MLXArray, MLXArray, MLXArray) -> MLXArray = MLX.compile(shapeless: true) { x, bias, mask in
        MLX.maximum(x + bias, Float(0)) * mask
    }

    private static let maskedResidualBiasReLU: @Sendable (MLXArray, MLXArray, MLXArray, MLXArray) -> MLXArray = MLX.compile(shapeless: true) { out, bias, residual, mask in
        MLX.maximum((out + bias) + residual, Float(0)) * mask
    }

    private struct BasicBlock {
        let conv1W: MLXArray
        let conv1B: MLXArray
        let conv2W: MLXArray
        let conv2B: MLXArray
        let shortcutW: MLXArray?
        let shortcutB: MLXArray?
        let stride: Int

        init(_ arrays: [String: MLXArray], prefix: String, inCh: Int, outCh: Int, stride: Int) throws {
            self.stride = stride
            conv1W = try WeSpeakerResNet34Encoder.loadF16(arrays, "\(prefix).conv1.weight", shape: [outCh, 3, 3, inCh])
            conv1B = try WeSpeakerResNet34Encoder.loadF16(arrays, "\(prefix).conv1.bias", shape: [outCh])
            conv2W = try WeSpeakerResNet34Encoder.loadF16(arrays, "\(prefix).conv2.weight", shape: [outCh, 3, 3, outCh])
            conv2B = try WeSpeakerResNet34Encoder.loadF16(arrays, "\(prefix).conv2.bias", shape: [outCh])
            if stride != 1 || inCh != outCh {
                shortcutW = try WeSpeakerResNet34Encoder.loadF16(arrays, "\(prefix).shortcut.weight", shape: [outCh, 1, 1, inCh])
                shortcutB = try WeSpeakerResNet34Encoder.loadF16(arrays, "\(prefix).shortcut.bias", shape: [outCh])
            } else {
                shortcutW = nil
                shortcutB = nil
            }
        }

        func callAsFunction(_ x: MLXArray, mask: MLXArray? = nil) -> MLXArray {
            let s1 = IntOrPair((stride, stride))
            var out: MLXArray
            if let mask {
                out = WeSpeakerResNet34Encoder.maskedBiasReLU(
                    MLX.conv2d(x, conv1W, stride: s1, padding: IntOrPair((1, 1))),
                    conv1B,
                    mask
                )
            } else {
                out = WeSpeakerResNet34Encoder.biasReLU(
                    MLX.conv2d(x, conv1W, stride: s1, padding: IntOrPair((1, 1))),
                    conv1B
                )
            }
            out = MLX.conv2d(out, conv2W, stride: IntOrPair((1, 1)), padding: IntOrPair((1, 1)))
            let residual: MLXArray
            if let sw = shortcutW, let sb = shortcutB {
                residual = MLX.conv2d(x, sw, stride: s1, padding: IntOrPair((0, 0))) + sb
            } else {
                residual = x
            }
            if let mask {
                return WeSpeakerResNet34Encoder.maskedResidualBiasReLU(out, conv2B, residual, mask)
            }
            return WeSpeakerResNet34Encoder.residualBiasReLU(out, conv2B, residual)
        }
    }

    private let conv1W: MLXArray
    private let conv1B: MLXArray
    private let layer1: [BasicBlock]
    private let layer2: [BasicBlock]
    private let layer3: [BasicBlock]
    private let layer4: [BasicBlock]
    private let embeddingWT: MLXArray // FP32 [5120, 256]
    private let embeddingB: MLXArray  // FP32 [256]

    private static func loadF16(_ arrays: [String: MLXArray], _ key: String, shape: [Int]) throws -> MLXArray {
        guard let arr = arrays[key], arr.shape == shape else {
            throw EncoderError.missingWeight(key)
        }
        return arr.dtype == .float16 ? arr : arr.asType(.float16)
    }

    private static func loadF32(_ arrays: [String: MLXArray], _ key: String, shape: [Int]) throws -> MLXArray {
        guard let arr = arrays[key], arr.shape == shape else {
            throw EncoderError.missingWeight(key)
        }
        return arr.dtype == .float32 ? arr : arr.asType(.float32)
    }

    init(directory: URL) throws {
        let candidates = ["model.safetensors", "model_fp16.safetensors", "model_fp32.safetensors"]
        guard let fileURL = candidates.map({ directory.appending(path: $0) })
            .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw EncoderError.missingWeight("model.safetensors")
        }
        let arrays = try loadArrays(url: fileURL)

        conv1W = try Self.loadF16(arrays, "conv1.weight", shape: [32, 3, 3, 1])
        conv1B = try Self.loadF16(arrays, "conv1.bias", shape: [32])

        var b1 = [BasicBlock]()
        for i in 0..<3 {
            b1.append(try BasicBlock(arrays, prefix: "layer1.\(i)", inCh: 32, outCh: 32, stride: 1))
        }
        layer1 = b1

        var b2 = [BasicBlock]()
        for i in 0..<4 {
            b2.append(try BasicBlock(arrays, prefix: "layer2.\(i)", inCh: i == 0 ? 32 : 64, outCh: 64, stride: i == 0 ? 2 : 1))
        }
        layer2 = b2

        var b3 = [BasicBlock]()
        for i in 0..<6 {
            b3.append(try BasicBlock(arrays, prefix: "layer3.\(i)", inCh: i == 0 ? 64 : 128, outCh: 128, stride: i == 0 ? 2 : 1))
        }
        layer3 = b3

        var b4 = [BasicBlock]()
        for i in 0..<3 {
            b4.append(try BasicBlock(arrays, prefix: "layer4.\(i)", inCh: i == 0 ? 128 : 256, outCh: 256, stride: i == 0 ? 2 : 1))
        }
        layer4 = b4

        embeddingWT = try Self.loadF32(arrays, "embedding.weight", shape: [256, 5120]).transposed(1, 0)
        embeddingB = try Self.loadF32(arrays, "embedding.bias", shape: [256])

        // Materialize converted FP16 backbone & FP32 head immediately and free temporary FP32 buffers.
        var toEval: [MLXArray] = [conv1W, conv1B, embeddingWT, embeddingB]
        for group in [layer1, layer2, layer3, layer4] {
            for blk in group {
                toEval.append(contentsOf: [blk.conv1W, blk.conv1B, blk.conv2W, blk.conv2B])
                if let sw = blk.shortcutW, let sb = blk.shortcutB {
                    toEval.append(contentsOf: [sw, sb])
                }
            }
        }
        eval(toEval)
        Memory.clearCache()
    }

    // MARK: - Kaldi 80-dim Hamming Log-Mel Filterbank (16 kHz, 25 ms / 10 ms, preemphasis 0.97, CMN)

    private static let hammingWindow: [Float] = {
        let n = 400
        return (0..<n).map { i in
            Float(0.54 - 0.46 * cos(2.0 * Double.pi * Double(i) / Double(n - 1)))
        }
    }()

    /// Row-major `[257, 80]` Kaldi HTK triangular mel filterbank (20 Hz – 8000 Hz).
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

    private nonisolated(unsafe) static let fftSetup: FFTSetup = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2))!

    /// Computes `[numFrames, 80]` mean-normalized Kaldi Hamming log-mel filterbank features
    /// matching `pyannote/wespeaker-voxceleb-resnet34-LM` (`torchaudio.compliance.kaldi.fbank(..., window_type='hamming')`).
    static func kaldiHammingFBank(_ samples: [Float]) -> (data: [Float], frames: Int) {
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
        let window = hammingWindow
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
            // Kaldi DC removal + preemphasis 0.97 + Hamming window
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
                    powerMatrix[rowBase] = 0.25 * rBuf[0] * rBuf[0]
                    powerMatrix[rowBase + halfN] = 0.25 * iBuf[0] * iBuf[0]
                    for k in 1..<halfN {
                        let r = rBuf[k], im = iBuf[k]
                        powerMatrix[rowBase + k] = 0.25 * (r * r + im * im)
                    }
                }
            }
        }

        // Vectorized matrix multiply [numFrames, 257] x [257, 80] -> [numFrames, 80]
        var feats = [Float](repeating: 0, count: numFrames * numMel)
        vDSP_mmul(powerMatrix, 1, melBank, 1, &feats, 1,
                  vDSP_Length(numFrames), vDSP_Length(numMel), vDSP_Length(numBins))

        // Vectorized floor + natural log via Accelerate vvlogf
        var lo: Float = 1e-10
        var hi: Float = Float.greatestFiniteMagnitude
        let totalCount = feats.count
        vDSP_vclip(feats, 1, &lo, &hi, &feats, 1, vDSP_Length(totalCount))
        var n32 = Int32(totalCount)
        vvlogf(&feats, feats, &n32)

        // Per-mel-bin temporal mean normalization (CMN)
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

    /// Computes a 256-dimensional L2-normalized speaker voiceprint from 16 kHz mono PCM samples.
    func embed(_ samples: [Float]) -> [Float]? {
        guard samples.count >= 4_000 else { return nil } // >= 0.25 s required
        let capped = samples.count > 240_000 ? Array(samples.prefix(240_000)) : samples
        let (feats, numFrames) = Self.kaldiHammingFBank(capped)
        guard numFrames >= 16 else { return nil } // need at least 2 frames after /8 stride

        // [numFrames, 80] -> [1, 80, numFrames, 1] (NHWC with H=F=80, W=T, C=1)
        var x = MLXArray(feats, [numFrames, 80]).transposed(1, 0).reshaped(1, 80, numFrames, 1).asType(.float16)
        x = Self.biasReLU(MLX.conv2d(x, conv1W, stride: IntOrPair((1, 1)), padding: IntOrPair((1, 1))), conv1B)

        for block in layer1 { x = block(x) }
        for block in layer2 { x = block(x) }
        for block in layer3 { x = block(x) }
        asyncEval(x)
        for block in layer4 { x = block(x) }

        // x: [1, F'=10, T'=T/8, 256] -> FP32 [1, T', 256 * 10 = 2560] in C*F order
        let tp = x.dim(2)
        let featF32 = x.asType(.float32).transposed(0, 2, 3, 1).reshaped(1, tp, -1)

        // Temporal statistics pooling: mean + std -> [1, 5120]
        let mean = featF32.mean(axis: 1)
        let variance = featF32.variance(axis: 1)
        let std = MLX.sqrt(variance + Float(1e-10))
        let pooled = MLX.concatenated([mean, std], axis: -1)

        let rawEmb = MLX.addMM(embeddingB, pooled, embeddingWT)
        let l2 = rawEmb / MLX.sqrt((rawEmb * rawEmb).sum(axis: -1, keepDims: true) + Float(1e-10))
        eval(l2)
        return l2[0].asArray(Float.self)
    }

    /// Batched GPU voiceprint extraction with exact per-clip temporal masking (2–3x faster than
    /// sequential single-clip calls during `splitCollapsedTrack` candidate evaluation and stem alignment).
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
            let (feats, numFrames) = Self.kaldiHammingFBank(capped)
            guard numFrames >= 16 else { continue }
            valid.append(Prepared(index: idx, feats: feats, frames: numFrames))
        }
        guard !valid.isEmpty else { return results }
        if valid.count == 1 {
            results[valid[0].index] = embed(clips[valid[0].index])
            return results
        }

        // Bucket by frame length (ratio <= 2.5x) so typical 1–2.8s clips coalesce into one GPU pass;
        // per-stage FP16 masking makes variable-length batches mathematically identical to single-clip runs.
        let sorted = valid.sorted { $0.frames < $1.frames }
        var buckets = [[Prepared]]()
        var currentBucket = [sorted[0]]
        for item in sorted.dropFirst() {
            if Double(item.frames) <= Double(currentBucket[0].frames) * 2.5 && currentBucket.count < 8 {
                currentBucket.append(item)
            } else {
                buckets.append(currentBucket)
                currentBucket = [item]
            }
        }
        buckets.append(currentBucket)

        func makeStageMask(batchSize: Int, totalLen: Int, validLens: [Int]) -> MLXArray {
            var data = [Float](repeating: 0, count: batchSize * totalLen)
            for row in 0..<batchSize {
                let lim = max(1, min(totalLen, validLens[row]))
                let base = row * totalLen
                for t in 0..<lim { data[base + t] = 1.0 }
            }
            return MLXArray(data, [batchSize, 1, totalLen, 1]).asType(.float16)
        }

        for bucket in buckets {
            if bucket.count == 1 {
                results[bucket[0].index] = embed(clips[bucket[0].index])
                continue
            }
            let b = bucket.count
            let minFrames = bucket.first!.frames
            let maxFrames = bucket.last!.frames
            let needsMask = minFrames < maxFrames

            // Fast contiguous row copy into [B, maxFrames, 80] and transpose on Metal GPU.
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

            let t0Lens = bucket.map(\.frames)
            let t1Lens = t0Lens.map { ($0 + 1) / 2 }
            let t2Lens = t1Lens.map { ($0 + 1) / 2 }
            let t3Lens = t2Lens.map { ($0 + 1) / 2 }
            let m0 = needsMask ? makeStageMask(batchSize: b, totalLen: maxFrames, validLens: t0Lens) : nil
            let m1 = needsMask ? makeStageMask(batchSize: b, totalLen: (maxFrames + 1) / 2, validLens: t1Lens) : nil
            let m2 = needsMask ? makeStageMask(batchSize: b, totalLen: (((maxFrames + 1) / 2) + 1) / 2, validLens: t2Lens) : nil
            let m3 = needsMask ? makeStageMask(batchSize: b, totalLen: (maxFrames + 7) / 8, validLens: t3Lens) : nil

            var x = MLXArray(paddedBatch, [b, maxFrames, 80]).transposed(0, 2, 1).reshaped(b, 80, maxFrames, 1).asType(.float16)
            if let m0 {
                x = Self.maskedBiasReLU(MLX.conv2d(x, conv1W, stride: IntOrPair((1, 1)), padding: IntOrPair((1, 1))), conv1B, m0)
            } else {
                x = Self.biasReLU(MLX.conv2d(x, conv1W, stride: IntOrPair((1, 1)), padding: IntOrPair((1, 1))), conv1B)
            }
            for block in layer1 { x = block(x, mask: m0) }
            for block in layer2 { x = block(x, mask: m1) }
            for block in layer3 { x = block(x, mask: m2) }
            for block in layer4 { x = block(x, mask: m3) }

            let tpMax = x.dim(2)
            let featF32 = x.asType(.float32).transposed(0, 2, 3, 1).reshaped(b, tpMax, -1) // [B, tpMax, 2560]

            let mean: MLXArray
            let variance: MLXArray
            if needsMask {
                var maskData = [Float](repeating: 0, count: b * tpMax)
                var countsData = [Float](repeating: 1, count: b)
                for row in 0..<b {
                    let validTp = max(1, min(tpMax, t3Lens[row]))
                    countsData[row] = Float(validTp)
                    for t in 0..<validTp { maskData[row * tpMax + t] = 1.0 }
                }
                let mask = MLXArray(maskData, [b, tpMax, 1])
                let counts = MLXArray(countsData, [b, 1])
                mean = (featF32 * mask).sum(axis: 1) / counts
                let diff = (featF32 - mean.expandedDimensions(axis: 1)) * mask
                variance = (diff * diff).sum(axis: 1) / counts
            } else {
                mean = featF32.mean(axis: 1)
                variance = featF32.variance(axis: 1)
            }
            let std = MLX.sqrt(variance + Float(1e-10))
            let pooled = MLX.concatenated([mean, std], axis: -1)

            let rawEmb = MLX.matmul(pooled, embeddingWT) + embeddingB
            let l2 = rawEmb / MLX.sqrt((rawEmb * rawEmb).sum(axis: -1, keepDims: true) + Float(1e-10))
            eval(l2)
            let flat = l2.asArray(Float.self)
            for (row, item) in bucket.enumerated() {
                let start = row * 256
                results[item.index] = Array(flat[start..<(start + 256)])
            }
        }
        return results
    }
}
