/*
Adapted from mlx-audio-swift CohereTranscribe2Audio and CohereTranscribe2AudioMath.
MIT License

Copyright (c) 2025 Prince Canuma
Copyright (c) 2023 Apple Inc.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
*/

import Foundation
import MLX
import MLXAudioCore
import MLXRandom

/// The Cohere Transcribe 2 feature extractor: dither, 0.97 pre-emphasis, a centered 512-point
/// STFT with a symmetric 400-sample Hann window and 160-sample hop, 128 Slaney mel filters,
/// natural log, then per-feature normalization over the complete hop frames (sample variance).
/// Frames past those are zeroed. Matches `CohereAsrFeatureExtractor` as mlx-audio runs it.
enum CohereFrontend {
    static let sampleRate = 16000
    static let nFft = 512
    static let winLength = 400
    static let hopLength = 160
    static let preemphasis: Float = 0.97
    static let logGuard: Float = pow(2, -24)
    static let normalizeEps: Float = 1e-5

    static func melFilterbank(numMels: Int) -> MLXArray {
        // Match the reference's float32 MLX operations and double-precision scalar constants.
        // CPU Float exp/linspace arithmetic can perturb BF16 features and CTC boundaries.
        let spacing = 200.0 / 3.0
        let logStep = log(6.4) / 27.0
        let minLogMel = 1000.0 / spacing
        let maxMel = minLogMel + log(Double(sampleRate) / 2000) / logStep
        let mels = MLX.linspace(Float(0), Float(maxMel), count: numMels + 2)
        let hz = MLX.where(mels .>= Float(minLogMel),
                           1000 * MLX.exp(Float(logStep) * (mels - Float(minLogMel))), Float(spacing) * mels)
        let frequencies = MLX.linspace(Float(0), Float(sampleRate / 2), count: nFft / 2 + 1)
        let differences = hz[1...] - hz[..<(numMels + 1)]
        let slopes = hz.expandedDimensions(axis: 0) - frequencies.expandedDimensions(axis: 1)
        let down = -slopes[0..., ..<numMels] / differences[..<numMels]
        let up = slopes[0..., 2...] / differences[1...]
        let bank = MLX.maximum(MLXArray(Float(0)), MLX.minimum(down, up))
        let normalization = 2 / (hz[2...] - hz[..<numMels])
        return (bank * normalization.expandedDimensions(axis: 0)).T
    }

    static func window() -> MLXArray {
        let left = (nFft - winLength) / 2
        return MLX.concatenated([
            MLXArray.zeros([left], type: Float.self),
            MLXArray((0..<winLength).map { Float(0.5 * (1 - cos(2 * Double.pi * Double($0) / Double(winLength - 1)))) }),
            MLXArray.zeros([nFft - winLength - left], type: Float.self),
        ])
    }

    /// Features `[1, frames, mels]` and the number of valid frames for a mono waveform.
    static func features(_ audio: MLXArray, filters: MLXArray, window: MLXArray, dither: Float) -> (MLXArray, Int) {
        var x = audio.asType(.float32)
        let count = x.dim(0)
        if dither > 0 {
            // A fixed key per length, as the reference does, so results are reproducible.
            x = x + dither * CohereFrontendMath.normal(count: count)
        }
        if count > 1 {
            x = MLX.concatenated([x[0 ..< 1], x[1...] - preemphasis * x[..<(count - 1)]])
        }
        let spectrum = stft(audio: x, window: window, nFft: nFft, hopLength: hopLength, padMode: .constant)
        // Keep [mel, time] through normalization, matching the reference's reduction order.
        var mel = CohereFrontendMath.log(MLX.matmul(filters, MLX.abs(spectrum).square().T) + logGuard)
        let frames = mel.dim(1)
        let valid = min(count / hopLength, frames)
        if valid > 0 {
            let head = mel[0..., ..<valid]
            let mean = head.mean(axis: 1, keepDims: true)
            let variance = valid > 1
                // Python uses ** 2 here: Metal's power and square kernels round differently.
                ? (CohereFrontendMath.powerOfTwo(head - mean).sum(axis: 1, keepDims: true) / Float(valid - 1))
                : MLXArray.zeros(like: mean)
            mel = (mel - mean) / (CohereFrontendMath.sqrt(variance) + normalizeEps)
        }
        if valid < frames {
            let keep = MLXArray(0 ..< Int32(frames)) .< Int32(valid)
            mel = MLX.where(keep.expandedDimensions(axis: 0), mel, MLXArray(Float(0)))
        }
        return (mel.T.expandedDimensions(axis: 0), valid)
    }
}

/// Python MLX precompiles these operations with precise math. MLX Swift's JIT
/// defaults to fast FP32 functions even when the Xcode build uses safe math.
/// Keep the frontend in float32 and select precise functions explicitly so BF16
/// rounding does not amplify a one-ULP difference into different encoder states.
private enum CohereFrontendMath {
    private static let kernel = MLXFast.metalKernel(
        name: "cohere_transcribe2_precise_audio", inputNames: ["input", "exponent"],
        outputNames: ["output"],
        source: """
            uint i = thread_position_in_grid.x;
            if constexpr (operation == 0) output[i] = metal::precise::log(input[i]);
            if constexpr (operation == 1) output[i] = metal::precise::sqrt(input[i]);
            if constexpr (operation == 2) output[i] = metal::precise::pow(input[i], exponent);
            if constexpr (operation == 3) output[i] = cohere_erfinv(input[i]);
            """,
        // Inverse-erf approximation from MLX's backend/metal/kernels/erf.h.
        // Copyright © 2023 Apple Inc. (MIT license).
        header: """
            float cohere_erfinv(float a) {
              auto t = metal::fma(a, 0.0f - a, 1.0f);
              t = metal::precise::log(t);
              float p;
              if (metal::abs(t) > 6.125f) { // maximum ulp error = 2.35793
                p = 3.03697567e-10f; //  0x1.4deb44p-32
                p = metal::fma(p, t, 2.93243101e-8f); //  0x1.f7c9aep-26
                p = metal::fma(p, t, 1.22150334e-6f); //  0x1.47e512p-20
                p = metal::fma(p, t, 2.84108955e-5f); //  0x1.dca7dep-16
                p = metal::fma(p, t, 3.93552968e-4f); //  0x1.9cab92p-12
                p = metal::fma(p, t, 3.02698812e-3f); //  0x1.8cc0dep-9
                p = metal::fma(p, t, 4.83185798e-3f); //  0x1.3ca920p-8
                p = metal::fma(p, t, -2.64646143e-1f); // -0x1.0eff66p-2
                p = metal::fma(p, t, 8.40016484e-1f); //  0x1.ae16a4p-1
              } else { // maximum ulp error = 2.35002
                p = 5.43877832e-9f; //  0x1.75c000p-28
                p = metal::fma(p, t, 1.43285448e-7f); //  0x1.33b402p-23
                p = metal::fma(p, t, 1.22774793e-6f); //  0x1.499232p-20
                p = metal::fma(p, t, 1.12963626e-7f); //  0x1.e52cd2p-24
                p = metal::fma(p, t, -5.61530760e-5f); // -0x1.d70bd0p-15
                p = metal::fma(p, t, -1.47697632e-4f); // -0x1.35be90p-13
                p = metal::fma(p, t, 2.31468678e-3f); //  0x1.2f6400p-9
                p = metal::fma(p, t, 1.15392581e-2f); //  0x1.7a1e50p-7
                p = metal::fma(p, t, -2.32015476e-1f); // -0x1.db2aeep-3
                p = metal::fma(p, t, 8.86226892e-1f); //  0x1.c5bf88p-1
              }
              return a * p;
            }
            """)

    private static func apply(_ input: MLXArray, operation: Int) -> MLXArray {
        guard input.size > 0 else { return input.asType(.float32) }
        return kernel(
            [input.asType(.float32), MLXArray(Float(2))], template: [("operation", operation)],
            grid: (input.size, 1, 1), threadGroup: (min(input.size, 256), 1, 1),
            outputShapes: [input.shape], outputDTypes: [.float32])[0]
    }

    static func log(_ input: MLXArray) -> MLXArray {
        Device.defaultDevice() == .gpu ? apply(input, operation: 0) : MLX.log(input)
    }

    static func sqrt(_ input: MLXArray) -> MLXArray {
        Device.defaultDevice() == .gpu ? apply(input, operation: 1) : MLX.sqrt(input)
    }

    static func powerOfTwo(_ input: MLXArray) -> MLXArray {
        Device.defaultDevice() == .gpu ? apply(input, operation: 2) : MLX.pow(input, Float(2))
    }

    static func normal(count: Int) -> MLXArray {
        let key = MLXRandom.key(UInt64(count))
        guard Device.defaultDevice() == .gpu else { return MLXRandom.normal([count], key: key) }
        // The same Threefry uniform samples and inverse-erf transform as MLXRandom.normal.
        let uniform = MLXRandom.uniform(Float(-1).nextUp ..< Float(1), [count], key: key)
        return Float(Double(2).squareRoot()) * apply(uniform, operation: 3)
    }
}
