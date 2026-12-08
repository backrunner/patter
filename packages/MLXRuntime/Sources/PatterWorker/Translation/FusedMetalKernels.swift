import Foundation
import MLX
import MLXFast

/// Custom Apple Silicon Metal kernels built with `MLXFast.metalKernel` to fuse multi-pass
/// transformer hot-path operations into single SIMD-warp register passes (zero shared memory,
/// zero threadgroup barriers, zero intermediate global memory traffic).
enum FusedMetalKernels {
    /// Single-warp fused QK-RMSNorm + Split-Half RoPE kernel for `B == 1` (scalar `offset`),
    /// zero per-call `MLXArray` allocations:
    /// - `NORM_FIRST = true`  (Qwen3-ASR, Qwen3): `RoPE(RMSNorm(x, w, eps), pos)`
    /// - `NORM_FIRST = false` (Hy-MT3 / Hunyuan): `RMSNorm(RoPE(x, pos), w, eps)`
    private static let qkNormRoPEScalarKernel: MLXFast.MLXFastKernel = MLXFast.metalKernel(
        name: "patter_fused_qk_norm_rope_scalar",
        inputNames: ["x", "w", "inv_freq", "offset_val", "eps_val", "seq_len_val"],
        outputNames: ["out"],
        source: """
            constexpr uint HALF_D = D / 2;
            constexpr uint PAIRS = HALF_D / 32;

            uint lane = thread_position_in_threadgroup.x;
            uint seq_idx = thread_position_in_grid.y;
            uint head_idx = thread_position_in_grid.z;
            uint seq_len = uint(seq_len_val);

            float pos = float(int(offset_val) + int(seq_idx));
            float eps = float(eps_val);
            uint base = (head_idx * seq_len + seq_idx) * D;

            float a[PAIRS];
            float b[PAIRS];
            float sum_sq = 0.0f;

            for (uint p = 0; p < PAIRS; ++p) {
                uint i = lane + p * 32;
                uint j = i + HALF_D;
                float va = float(x[base + i]);
                float vb = float(x[base + j]);
                a[p] = va;
                b[p] = vb;
                sum_sq += va * va + vb * vb;
            }

            // RoPE is an orthogonal 2D rotation so L2 energy is invariant across both orderings.
            float total_sq = simd_sum(sum_sq);
            float inv_rms = metal::rsqrt(total_sq * (1.0f / float(D)) + eps);

            for (uint p = 0; p < PAIRS; ++p) {
                uint i = lane + p * 32;
                uint j = i + HALF_D;
                float angle = pos * inv_freq[i];
                float s = metal::sin(angle);
                float c = metal::cos(angle);
                float wi = float(w[i]);
                float wj = float(w[j]);

                if (NORM_FIRST) {
                    float na = a[p] * inv_rms * wi;
                    float nb = b[p] * inv_rms * wj;
                    out[base + i] = T(na * c - nb * s);
                    out[base + j] = T(nb * c + na * s);
                } else {
                    float ra = a[p] * c - b[p] * s;
                    float rb = b[p] * c + a[p] * s;
                    out[base + i] = T(ra * inv_rms * wi);
                    out[base + j] = T(rb * inv_rms * wj);
                }
            }
        """,
        header: "#include <metal_stdlib>\nusing namespace metal;\n",
        ensureRowContiguous: true
    )

    /// Batched variant accepting per-row `offsets: [B]` int32 for batched MT prefill & decode.
    private static let qkNormRoPEBatchKernel: MLXFast.MLXFastKernel = MLXFast.metalKernel(
        name: "patter_fused_qk_norm_rope_batch",
        inputNames: ["x", "w", "inv_freq", "offsets", "eps_val", "num_heads_val", "seq_len_val"],
        outputNames: ["out"],
        source: """
            constexpr uint HALF_D = D / 2;
            constexpr uint PAIRS = HALF_D / 32;

            uint lane = thread_position_in_threadgroup.x;
            uint seq_idx = thread_position_in_grid.y;
            uint bh = thread_position_in_grid.z;

            uint num_heads = uint(num_heads_val);
            uint seq_len = uint(seq_len_val);
            uint batch_idx = bh / num_heads;

            float pos = float(offsets[batch_idx] + int(seq_idx));
            float eps = float(eps_val);
            uint base = (bh * seq_len + seq_idx) * D;

            float a[PAIRS];
            float b[PAIRS];
            float sum_sq = 0.0f;

            for (uint p = 0; p < PAIRS; ++p) {
                uint i = lane + p * 32;
                uint j = i + HALF_D;
                float va = float(x[base + i]);
                float vb = float(x[base + j]);
                a[p] = va;
                b[p] = vb;
                sum_sq += va * va + vb * vb;
            }

            float total_sq = simd_sum(sum_sq);
            float inv_rms = metal::rsqrt(total_sq * (1.0f / float(D)) + eps);

            for (uint p = 0; p < PAIRS; ++p) {
                uint i = lane + p * 32;
                uint j = i + HALF_D;
                float angle = pos * inv_freq[i];
                float s = metal::sin(angle);
                float c = metal::cos(angle);
                float wi = float(w[i]);
                float wj = float(w[j]);

                if (NORM_FIRST) {
                    float na = a[p] * inv_rms * wi;
                    float nb = b[p] * inv_rms * wj;
                    out[base + i] = T(na * c - nb * s);
                    out[base + j] = T(nb * c + na * s);
                } else {
                    float ra = a[p] * c - b[p] * s;
                    float rb = b[p] * c + a[p] * s;
                    out[base + i] = T(ra * inv_rms * wi);
                    out[base + j] = T(rb * inv_rms * wj);
                }
            }
        """,
        header: "#include <metal_stdlib>\nusing namespace metal;\n",
        ensureRowContiguous: true
    )

    /// Precomputes `[headDim / 2]` float32 inverse RoPE frequencies `scale * base^(-2i / headDim)`.
    static func makeInvFreq(headDim: Int, base: Float, scale: Float = 1.0) -> MLXArray {
        let exponents = MLXArray(stride(from: 0, to: headDim, by: 2)).asType(.float32) / Float(headDim)
        let invFreq = Float(scale) * MLX.pow(MLXArray(base), -exponents)
        eval(invFreq)
        return invFreq
    }

    /// Converts MLX `freqs` (periods used by `MLXFast.RoPE(..., freqs: freqs)`) to `invFreq = scale / freqs`.
    static func invFreq(fromRoPEPeriods freqs: MLXArray, scale: Float = 1.0) -> MLXArray {
        let inv = Float(scale) / freqs.asType(.float32)
        eval(inv)
        return inv
    }

    /// Zero-allocation scalar-offset fused QK-RMSNorm + RoPE for `[1, H, L, D]` (and broadcastable `B == 1`).
    static func qkNormRoPE(
        _ x: MLXArray,
        weight: MLXArray,
        invFreq: MLXArray,
        offset: Int,
        eps: Float,
        normFirst: Bool
    ) -> MLXArray? {
        guard x.ndim == 4, x.dim(0) == 1 else { return nil }
        let h = x.dim(1)
        let l = x.dim(2)
        let d = x.dim(3)
        guard d == 64 || d == 128 || d == 256 else { return nil }
        let dtype = x.dtype
        guard dtype == .float16 || dtype == .bfloat16 || dtype == .float32 else { return nil }

        return qkNormRoPEScalarKernel(
            [x, weight, invFreq, Int32(offset), eps, Int32(l)],
            template: [
                ("T", dtype),
                ("D", d),
                ("NORM_FIRST", normFirst),
            ],
            grid: (32, l, h),
            threadGroup: (32, 1, 1),
            outputShapes: [[1, h, l, d]],
            outputDTypes: [dtype]
        ).first
    }

    /// Batched fused QK-RMSNorm + RoPE for `[B, H, L, D]` with per-row `offsets: [B]` int32.
    static func qkNormRoPE(
        _ x: MLXArray,
        weight: MLXArray,
        invFreq: MLXArray,
        batchOffsets: MLXArray,
        eps: Float,
        normFirst: Bool
    ) -> MLXArray? {
        guard x.ndim == 4 else { return nil }
        let b = x.dim(0)
        let h = x.dim(1)
        let l = x.dim(2)
        let d = x.dim(3)
        guard d == 64 || d == 128 || d == 256 else { return nil }
        let dtype = x.dtype
        guard dtype == .float16 || dtype == .bfloat16 || dtype == .float32 else { return nil }

        return qkNormRoPEBatchKernel(
            [x, weight, invFreq, batchOffsets.asType(.int32), eps, Int32(h), Int32(l)],
            template: [
                ("T", dtype),
                ("D", d),
                ("NORM_FIRST", normFirst),
            ],
            grid: (32, l, b * h),
            threadGroup: (32, 1, 1),
            outputShapes: [[b, h, l, d]],
            outputDTypes: [dtype]
        ).first
    }
}
