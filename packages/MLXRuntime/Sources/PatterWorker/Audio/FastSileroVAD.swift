import Accelerate
import Foundation
import MLX
import MLXAudioVAD
import MLXNN

/// High-throughput GPU-batched runner for `SileroVAD` (`branch16k` & `branch8k`):
/// 1. Sub-20-microsecond `vDSP_maxmgv` digital-silence short-circuit (`< 1 LSB` of PCM16).
/// 2. Zero-loop strided framing (`asStrided`) + batched `stft_conv` & 4-stage CNN across all `N` chunks at once.
/// 3. Single batched `addMM` input projection + single-threadgroup custom Metal kernel
///    (`FusedMetalKernels.sileroLSTM128Head`) keeping recurrent `h` & `c` in registers/threadgroup memory
///    across all `N` time steps (collapsing ~94 sequential graph iterations into 1 Metal dispatch).
final class FastSileroVADRunner {
    private struct FastBranch {
        let config: SileroVADBranchConfig
        let stftConv: Conv1d
        let conv1: Conv1d
        let conv2: Conv1d
        let conv3: Conv1d
        let conv4: Conv1d
        let wxPermT: MLXArray      // [128, 512] float32 ([in, unit*4(ifgo)])
        let biasPerm: MLXArray     // [512] float32 ([unit*4(ifgo)])
        let whPerm: MLXArray       // [128, 512] float32 ([prev_h, unit*4(ifgo)])
        let finalW: MLXArray       // [128] float32
        let finalB: MLXArray       // [1] float32
        let reflectIndices: MLXArray // [pad] int32

        private static let compiledReLU: @Sendable (MLXArray) -> MLXArray = MLX.compile(shapeless: true) { x in
            MLX.maximum(x, Float(0))
        }

        private static let compiledMag: @Sendable (MLXArray, MLXArray) -> MLXArray = MLX.compile(shapeless: true) { r, im in
            MLX.sqrt(r * r + im * im)
        }

        init?(wrapping branchModule: Module, config: SileroVADBranchConfig) {
            guard config.chunkSize > 0,
                  config.contextSize >= 0,
                  config.pad > 0,
                  config.chunkSize + config.contextSize > config.pad,
                  let stftConv = FusedOps.childModule(branchModule, key: "stft_conv") as? Conv1d,
                  let conv1 = FusedOps.childModule(branchModule, key: "conv1") as? Conv1d,
                  let conv2 = FusedOps.childModule(branchModule, key: "conv2") as? Conv1d,
                  let conv3 = FusedOps.childModule(branchModule, key: "conv3") as? Conv1d,
                  let conv4 = FusedOps.childModule(branchModule, key: "conv4") as? Conv1d,
                  let lstm = FusedOps.childModule(branchModule, key: "lstm") as? LSTM,
                  let finalConv = FusedOps.childModule(branchModule, key: "final_conv") as? Conv1d,
                  lstm.hiddenSize == 128,
                  lstm.wx.shape == [512, 128],
                  lstm.wh.shape == [512, 128],
                  finalConv.weight.shape == [1, 1, 128] else {
                return nil
            }

            let wxP = MLX.contiguous(
                lstm.wx.asType(.float32).reshaped(4, 128, 128).transposed(2, 1, 0).reshaped(128, 512)
            )
            let whP = MLX.contiguous(
                lstm.wh.asType(.float32).reshaped(4, 128, 128).transposed(2, 1, 0).reshaped(128, 512)
            )
            let bRaw = lstm.bias?.asType(.float32) ?? MLXArray.zeros([512], dtype: .float32)
            guard bRaw.shape == [512] else { return nil }
            let bP = MLX.contiguous(bRaw.reshaped(4, 128).transposed(1, 0).reshaped(512))

            let fW = MLX.contiguous(finalConv.weight.asType(.float32).reshaped(128))
            let fB = MLX.contiguous((finalConv.bias?.asType(.float32) ?? MLXArray.zeros([1], dtype: .float32)).reshaped(1))

            let winLen = config.contextSize + config.chunkSize
            let refl = MLXArray(Array(stride(from: Int32(winLen - 2), to: Int32(winLen - config.pad - 2), by: -1)))
            eval(wxP, whP, bP, fW, fB, refl)

            self.config = config
            self.stftConv = stftConv
            self.conv1 = conv1
            self.conv2 = conv2
            self.conv3 = conv3
            self.conv4 = conv4
            self.wxPermT = wxP
            self.biasPerm = bP
            self.whPerm = whP
            self.finalW = fW
            self.finalB = fB
            self.reflectIndices = refl
        }

        func predictProba1D(_ audio1D: MLXArray) -> MLXArray? {
            let nSamples = audio1D.dim(0)
            if nSamples == 0 {
                return MLXArray.zeros([0], dtype: .float32)
            }

            let cs = config.chunkSize
            let ctx = config.contextSize
            let winLen = ctx + cs
            let tailPad = (cs - (nSamples % cs)) % cs
            let numChunks = (nSamples + tailPad) / cs

            // Pad [ctx zeros, audio, tailPad zeros] in one op and view all N windows via zero-copy strides.
            let paddedWave = MLX.padded(audio1D.asType(.float32), widths: [IntOrPair((ctx, tailPad))])
            let windows = MLX.asStrided(paddedWave, [numChunks, winLen], strides: [cs, 1])
            let reflected = MLX.take(windows, reflectIndices, axis: -1)
            let framed = MLX.concatenated([windows, reflected], axis: -1).expandedDimensions(axis: -1) // [N, winLen+pad, 1]

            let stft = stftConv(framed)
            let cutoff = config.cutoff
            var x = Self.compiledMag(stft[0..., 0..., 0..<cutoff], stft[0..., 0..., cutoff..<(cutoff * 2)])
            x = Self.compiledReLU(conv1(x))
            x = Self.compiledReLU(conv2(x))
            x = Self.compiledReLU(conv3(x))
            x = Self.compiledReLU(conv4(x)) // [N, T_conv, 128]

            let tConv = x.dim(1)
            guard tConv >= 1, x.dim(2) == 128 else { return nil }
            let totalSteps = numChunks * tConv
            let xFlat = x.reshaped(totalSteps, 128)
            let xProj = MLX.addMM(biasPerm, xFlat, wxPermT) // [totalSteps, 512]

            guard let stepProbs = FusedMetalKernels.sileroLSTM128Head(
                xProj: xProj,
                whPerm: whPerm,
                finalW: finalW,
                finalB: finalB
            ) else {
                return nil
            }
            return tConv == 1 ? stepProbs : stepProbs.reshaped(numChunks, tConv).mean(axis: 1)
        }
    }

    private let vad: SileroVAD
    private let branch16k: FastBranch
    private let branch8k: FastBranch

    init?(wrapping vad: SileroVAD) {
        guard let raw16 = FusedOps.childModule(vad, key: "branch16k"),
              let raw8 = FusedOps.childModule(vad, key: "branch8k"),
              let b16 = FastBranch(wrapping: raw16, config: vad.config.branch16k),
              let b8 = FastBranch(wrapping: raw8, config: vad.config.branch8k) else {
            return nil
        }
        self.vad = vad
        self.branch16k = b16
        self.branch8k = b8
    }

    /// Computes frame probabilities matching `SileroVAD.predictProba` for 1D or `B == 1` 2D waveforms.
    func predictProba(_ audio: MLXArray, sampleRate: Int = 16000) throws -> MLXArray {
        let branch: FastBranch
        switch sampleRate {
        case 16000: branch = branch16k
        case 8000: branch = branch8k
        default: throw SileroVADError.unsupportedSampleRate(sampleRate)
        }

        if audio.ndim == 1, let probs = branch.predictProba1D(audio) {
            return probs
        }
        if audio.ndim == 2, audio.dim(0) == 1, let probs = branch.predictProba1D(audio[0]) {
            return probs.expandedDimensions(axis: 0)
        }
        return try vad.predictProba(audio, sampleRate: sampleRate)
    }

    /// Extracts speech sample spans with a fast `vDSP` digital-silence short-circuit (`< 1e-5`, below 1 LSB of PCM16).
    func getSpeechTimestamps(
        _ audio: MLXArray,
        samples: [Float]? = nil,
        sampleRate: Int = 16000,
        threshold: Float? = nil,
        minSpeechDurationMs: Int? = nil,
        minSilenceDurationMs: Int? = nil,
        speechPadMs: Int? = nil
    ) throws -> [SileroVADTimestamp] {
        let audioLen = audio.ndim == 1 ? audio.dim(0) : audio.dim(-1)
        if audioLen == 0 { return [] }

        let effThreshold = threshold ?? vad.config.threshold
        if let samples, samples.count == audioLen, !samples.isEmpty, effThreshold >= 0.05 {
            var maxAbs: Float = 0
            vDSP_maxmgv(samples, 1, &maxAbs, vDSP_Length(samples.count))
            if maxAbs < 1e-5 {
                return []
            }
        }

        let probs = try predictProba(audio, sampleRate: sampleRate)
        eval(probs)
        return SileroVAD.probsToTimestamps(
            probs,
            audioLen: audioLen,
            sampleRate: sampleRate,
            threshold: effThreshold,
            minSpeechDurationMs: minSpeechDurationMs ?? vad.config.minSpeechDurationMs,
            minSilenceDurationMs: minSilenceDurationMs ?? vad.config.minSilenceDurationMs,
            speechPadMs: speechPadMs ?? vad.config.speechPadMs
        )
    }
}
