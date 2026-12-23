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
            size_t base = (size_t(head_idx) * size_t(seq_len) + size_t(seq_idx)) * size_t(D);

            float a[PAIRS];
            float b[PAIRS];
            float sum_sq = 0.0f;

            for (uint p = 0; p < PAIRS; ++p) {
                uint k = lane + p * 32;
                uint i = TRADITIONAL ? (k << 1) : k;
                uint j = TRADITIONAL ? (i + 1) : (k + HALF_D);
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
                uint k = lane + p * 32;
                uint i = TRADITIONAL ? (k << 1) : k;
                uint j = TRADITIONAL ? (i + 1) : (k + HALF_D);
                float angle = pos * inv_freq[k];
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
            size_t base = (size_t(bh) * size_t(seq_len) + size_t(seq_idx)) * size_t(D);

            float a[PAIRS];
            float b[PAIRS];
            float sum_sq = 0.0f;

            for (uint p = 0; p < PAIRS; ++p) {
                uint k = lane + p * 32;
                uint i = TRADITIONAL ? (k << 1) : k;
                uint j = TRADITIONAL ? (i + 1) : (k + HALF_D);
                float va = float(x[base + i]);
                float vb = float(x[base + j]);
                a[p] = va;
                b[p] = vb;
                sum_sq += va * va + vb * vb;
            }

            float total_sq = simd_sum(sum_sq);
            float inv_rms = metal::rsqrt(total_sq * (1.0f / float(D)) + eps);

            for (uint p = 0; p < PAIRS; ++p) {
                uint k = lane + p * 32;
                uint i = TRADITIONAL ? (k << 1) : k;
                uint j = TRADITIONAL ? (i + 1) : (k + HALF_D);
                float angle = pos * inv_freq[k];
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

    /// Single-pass fused QKV-Split + Transpose + optional QK-RMSNorm + Split-Half RoPE for `B == 1`:
    /// Reads row-contiguous `qkv: [1, L, (H_Q + 2 * H_KV) * D]` directly from `Linear` / `QuantizedLinear`
    /// and writes row-contiguous `(q_out: [1, H_Q, L, D], k_out: [1, H_KV, L, D], v_out: [1, H_KV, L, D])`
    /// in ONE Metal kernel dispatch (eliminating 3 slice/transpose `copy_gpu` launches + separate K launch).
    private static let qkvSplitNormRoPEScalarKernel: MLXFast.MLXFastKernel = MLXFast.metalKernel(
        name: "patter_fused_qkv_split_norm_rope_scalar",
        inputNames: ["qkv", "q_w", "k_w", "inv_freq", "offset_val", "eps_val", "seq_len_val"],
        outputNames: ["q_out", "k_out", "v_out"],
        source: """
            constexpr uint HALF_D = D / 2;
            constexpr uint PAIRS = HALF_D / 32;
            constexpr uint TOTAL_H = H_Q + 2 * H_KV;

            uint lane = thread_position_in_threadgroup.x;
            uint seq_idx = thread_position_in_grid.y;
            uint h_local = thread_position_in_grid.z;
            uint seq_len = uint(seq_len_val);

            size_t in_base = (size_t(seq_idx) * size_t(TOTAL_H) + size_t(h_local)) * size_t(D);

            if (h_local >= H_Q + H_KV) {
                uint hv = h_local - (H_Q + H_KV);
                size_t out_base = (size_t(hv) * size_t(seq_len) + size_t(seq_idx)) * size_t(D);
                for (uint p = 0; p < PAIRS; ++p) {
                    uint i = lane + p * 32;
                    uint j = i + HALF_D;
                    v_out[out_base + i] = qkv[in_base + i];
                    v_out[out_base + j] = qkv[in_base + j];
                }
                return;
            }

            bool is_q = (h_local < H_Q);
            uint h_dst = is_q ? h_local : (h_local - H_Q);
            size_t out_base = (size_t(h_dst) * size_t(seq_len) + size_t(seq_idx)) * size_t(D);
            device T* dst = is_q ? q_out : k_out;

            float pos = float(int(offset_val) + int(seq_idx));
            float a[PAIRS];
            float b[PAIRS];
            float sum_sq = 0.0f;

            for (uint p = 0; p < PAIRS; ++p) {
                uint k = lane + p * 32;
                uint i = TRADITIONAL ? (k << 1) : k;
                uint j = TRADITIONAL ? (i + 1) : (k + HALF_D);
                float va = float(qkv[in_base + i]);
                float vb = float(qkv[in_base + j]);
                a[p] = va;
                b[p] = vb;
                if (HAS_NORM) {
                    sum_sq += va * va + vb * vb;
                }
            }

            float inv_rms = 1.0f;
            if (HAS_NORM) {
                float total_sq = simd_sum(sum_sq);
                inv_rms = metal::rsqrt(total_sq * (1.0f / float(D)) + float(eps_val));
            }

            for (uint p = 0; p < PAIRS; ++p) {
                uint k = lane + p * 32;
                uint i = TRADITIONAL ? (k << 1) : k;
                uint j = TRADITIONAL ? (i + 1) : (k + HALF_D);
                float angle = pos * inv_freq[k];
                float s = metal::sin(angle);
                float c = metal::cos(angle);

                if (!HAS_NORM) {
                    dst[out_base + i] = T(a[p] * c - b[p] * s);
                    dst[out_base + j] = T(b[p] * c + a[p] * s);
                } else {
                    float wi = is_q ? float(q_w[i]) : float(k_w[i]);
                    float wj = is_q ? float(q_w[j]) : float(k_w[j]);
                    if (NORM_FIRST) {
                        float na = a[p] * inv_rms * wi;
                        float nb = b[p] * inv_rms * wj;
                        dst[out_base + i] = T(na * c - nb * s);
                        dst[out_base + j] = T(nb * c + na * s);
                    } else {
                        float ra = a[p] * c - b[p] * s;
                        float rb = b[p] * c + a[p] * s;
                        dst[out_base + i] = T(ra * inv_rms * wi);
                        dst[out_base + j] = T(rb * inv_rms * wj);
                    }
                }
            }
        """,
        header: "#include <metal_stdlib>\nusing namespace metal;\n",
        ensureRowContiguous: true
    )

    /// Batched single-pass QKV-Split + Transpose + optional QK-RMSNorm + Split-Half RoPE for `[B, L, totalDim]`.
    private static let qkvSplitNormRoPEBatchKernel: MLXFast.MLXFastKernel = MLXFast.metalKernel(
        name: "patter_fused_qkv_split_norm_rope_batch",
        inputNames: ["qkv", "q_w", "k_w", "inv_freq", "offsets", "eps_val", "seq_len_val"],
        outputNames: ["q_out", "k_out", "v_out"],
        source: """
            constexpr uint HALF_D = D / 2;
            constexpr uint PAIRS = HALF_D / 32;
            constexpr uint TOTAL_H = H_Q + 2 * H_KV;

            uint lane = thread_position_in_threadgroup.x;
            uint seq_idx = thread_position_in_grid.y;
            uint z = thread_position_in_grid.z;
            uint seq_len = uint(seq_len_val);

            uint batch_idx = z / TOTAL_H;
            uint h_local = z - batch_idx * TOTAL_H;
            size_t in_base = ((size_t(batch_idx) * size_t(seq_len) + size_t(seq_idx)) * size_t(TOTAL_H) + size_t(h_local)) * size_t(D);

            if (h_local >= H_Q + H_KV) {
                uint hv = h_local - (H_Q + H_KV);
                size_t out_base = ((size_t(batch_idx) * size_t(H_KV) + size_t(hv)) * size_t(seq_len) + size_t(seq_idx)) * size_t(D);
                for (uint p = 0; p < PAIRS; ++p) {
                    uint i = lane + p * 32;
                    uint j = i + HALF_D;
                    v_out[out_base + i] = qkv[in_base + i];
                    v_out[out_base + j] = qkv[in_base + j];
                }
                return;
            }

            bool is_q = (h_local < H_Q);
            uint h_dst = is_q ? h_local : (h_local - H_Q);
            uint h_count = is_q ? H_Q : H_KV;
            size_t out_base = ((size_t(batch_idx) * size_t(h_count) + size_t(h_dst)) * size_t(seq_len) + size_t(seq_idx)) * size_t(D);
            device T* dst = is_q ? q_out : k_out;

            float pos = float(offsets[batch_idx] + int(seq_idx));
            float a[PAIRS];
            float b[PAIRS];
            float sum_sq = 0.0f;

            for (uint p = 0; p < PAIRS; ++p) {
                uint k = lane + p * 32;
                uint i = TRADITIONAL ? (k << 1) : k;
                uint j = TRADITIONAL ? (i + 1) : (k + HALF_D);
                float va = float(qkv[in_base + i]);
                float vb = float(qkv[in_base + j]);
                a[p] = va;
                b[p] = vb;
                if (HAS_NORM) {
                    sum_sq += va * va + vb * vb;
                }
            }

            float inv_rms = 1.0f;
            if (HAS_NORM) {
                float total_sq = simd_sum(sum_sq);
                inv_rms = metal::rsqrt(total_sq * (1.0f / float(D)) + float(eps_val));
            }

            for (uint p = 0; p < PAIRS; ++p) {
                uint k = lane + p * 32;
                uint i = TRADITIONAL ? (k << 1) : k;
                uint j = TRADITIONAL ? (i + 1) : (k + HALF_D);
                float angle = pos * inv_freq[k];
                float s = metal::sin(angle);
                float c = metal::cos(angle);

                if (!HAS_NORM) {
                    dst[out_base + i] = T(a[p] * c - b[p] * s);
                    dst[out_base + j] = T(b[p] * c + a[p] * s);
                } else {
                    float wi = is_q ? float(q_w[i]) : float(k_w[i]);
                    float wj = is_q ? float(q_w[j]) : float(k_w[j]);
                    if (NORM_FIRST) {
                        float na = a[p] * inv_rms * wi;
                        float nb = b[p] * inv_rms * wj;
                        dst[out_base + i] = T(na * c - nb * s);
                        dst[out_base + j] = T(nb * c + na * s);
                    } else {
                        float ra = a[p] * c - b[p] * s;
                        float rb = b[p] * c + a[p] * s;
                        dst[out_base + i] = T(ra * inv_rms * wi);
                        dst[out_base + j] = T(rb * inv_rms * wj);
                    }
                }
            }
        """,
        header: "#include <metal_stdlib>\nusing namespace metal;\n",
        ensureRowContiguous: true
    )

    /// Single-pass QKV-Split + `[B, L, H, D] -> [B, H, L, D]` transpose for non-RoPE encoders
    /// (supports arbitrary `headDim > 0`, e.g. `D = 24` in Sortformer and `D = 64` in Qwen3-ASR ViT).
    private static let qkvSplitTransposeKernel: MLXFast.MLXFastKernel = MLXFast.metalKernel(
        name: "patter_fused_qkv_split_transpose",
        inputNames: ["qkv", "seq_len_val"],
        outputNames: ["q_out", "k_out", "v_out"],
        source: """
            constexpr uint TOTAL_H = H_Q + 2 * H_KV;

            uint lane = thread_position_in_threadgroup.x;
            uint seq_idx = thread_position_in_grid.y;
            uint z = thread_position_in_grid.z;
            uint seq_len = uint(seq_len_val);

            uint batch_idx = z / TOTAL_H;
            uint h_local = z - batch_idx * TOTAL_H;
            size_t in_base = ((size_t(batch_idx) * size_t(seq_len) + size_t(seq_idx)) * size_t(TOTAL_H) + size_t(h_local)) * size_t(D);

            device T* dst;
            uint h_dst;
            uint h_count;
            if (h_local < H_Q) {
                dst = q_out;
                h_dst = h_local;
                h_count = H_Q;
            } else if (h_local < H_Q + H_KV) {
                dst = k_out;
                h_dst = h_local - H_Q;
                h_count = H_KV;
            } else {
                dst = v_out;
                h_dst = h_local - (H_Q + H_KV);
                h_count = H_KV;
            }
            size_t out_base = ((size_t(batch_idx) * size_t(h_count) + size_t(h_dst)) * size_t(seq_len) + size_t(seq_idx)) * size_t(D);

            for (uint d = lane; d < D; d += 32) {
                dst[out_base + d] = qkv[in_base + d];
            }
        """,
        header: "#include <metal_stdlib>\nusing namespace metal;\n",
        ensureRowContiguous: true
    )

    /// Coalesced 4-wide vector GateUp-Split + SwiGLU (`silu(gate) * up`) directly from contiguous `[..., 2 * M]`,
    /// avoiding strided slice `elem_to_loc` integer division when `B * L > 1`.
    private static let gateUpSwiGLUKernel: MLXFast.MLXFastKernel = MLXFast.metalKernel(
        name: "patter_fused_gate_up_swiglu",
        inputNames: ["gate_up", "half_dim_val"],
        outputNames: ["out"],
        source: """
            uint col4 = thread_position_in_grid.x;
            uint row = thread_position_in_grid.y;
            uint half_dim = uint(half_dim_val);
            uint col = col4 << 2;
            if (col >= half_dim) return;

            size_t in_row = size_t(row) * size_t(half_dim << 1);
            size_t out_row = size_t(row) * size_t(half_dim);

            #pragma unroll
            for (uint k = 0; k < 4; ++k) {
                uint c = col + k;
                float g = float(gate_up[in_row + c]);
                float u = float(gate_up[in_row + half_dim + c]);
                float s = (g / (1.0f + metal::exp(-g))) * u;
                out[out_row + c] = T(s);
            }
        """,
        header: "#include <metal_stdlib>\nusing namespace metal;\n",
        ensureRowContiguous: true
    )

    /// Coalesced 4-wide vector GateUp-Split + GeGLU (`geluApproximate(gate) * up`) directly from contiguous `[..., 2 * M]`.
    private static let gateUpGeGLUKernel: MLXFast.MLXFastKernel = MLXFast.metalKernel(
        name: "patter_fused_gate_up_geglu",
        inputNames: ["gate_up", "half_dim_val"],
        outputNames: ["out"],
        source: """
            constexpr float SQRT_2_OVER_PI = 0.7978845608028654f;
            uint col4 = thread_position_in_grid.x;
            uint row = thread_position_in_grid.y;
            uint half_dim = uint(half_dim_val);
            uint col = col4 << 2;
            if (col >= half_dim) return;

            size_t in_row = size_t(row) * size_t(half_dim << 1);
            size_t out_row = size_t(row) * size_t(half_dim);

            #pragma unroll
            for (uint k = 0; k < 4; ++k) {
                uint c = col + k;
                float g = float(gate_up[in_row + c]);
                float u = float(gate_up[in_row + half_dim + c]);
                float z = metal::clamp(SQRT_2_OVER_PI * (g + 0.044715f * g * g * g), -20.0f, 20.0f);
                float ez = metal::exp(-2.0f * metal::abs(z));
                float tz = (1.0f - ez) / (1.0f + ez);
                float tanh_z = z >= 0.0f ? tz : -tz;
                float act = 0.5f * g * (1.0f + tanh_z);
                out[out_row + c] = T(act * u);
            }
        """,
        header: "#include <metal_stdlib>\nusing namespace metal;\n",
        ensureRowContiguous: true
    )

    /// Coalesced 4-wide vector GLU-Split (`a * sigmoid(b)`) directly from contiguous `[..., 2 * M]`.
    private static let gluSplitKernel: MLXFast.MLXFastKernel = MLXFast.metalKernel(
        name: "patter_fused_glu_split",
        inputNames: ["ab", "half_dim_val"],
        outputNames: ["out"],
        source: """
            uint col4 = thread_position_in_grid.x;
            uint row = thread_position_in_grid.y;
            uint half_dim = uint(half_dim_val);
            uint col = col4 << 2;
            if (col >= half_dim) return;

            size_t in_row = size_t(row) * size_t(half_dim << 1);
            size_t out_row = size_t(row) * size_t(half_dim);

            #pragma unroll
            for (uint k = 0; k < 4; ++k) {
                uint c = col + k;
                float a = float(ab[in_row + c]);
                float b = float(ab[in_row + half_dim + c]);
                float s = a / (1.0f + metal::exp(-b));
                out[out_row + c] = T(s);
            }
        """,
        header: "#include <metal_stdlib>\nusing namespace metal;\n",
        ensureRowContiguous: true
    )

    /// Single-warp fused MossFormer2 Token-Shift (shift channels `0..<256` right by 1 frame, keep `256..<512`)
    /// + unit ScaleNorm (`rmsNorm(eps: 1e-12)`) for `[1, L, 512]`, eliminating 3 intermediate `[1, L, 512]` copies/layer.
    private static let tokenShiftRMSNorm512Kernel: MLXFast.MLXFastKernel = MLXFast.metalKernel(
        name: "patter_mossformer_tokenshift_rmsnorm512",
        inputNames: ["x", "eps_val"],
        outputNames: ["out"],
        source: """
            uint lane = thread_position_in_threadgroup.x;
            uint t = thread_position_in_grid.y;
            size_t cur_base = size_t(t) * 512;
            size_t prev_base = (t > 0) ? (size_t(t - 1) * 512) : 0;

            float vals[16];
            float sum_sq = 0.0f;

            #pragma unroll
            for (uint k = 0; k < 8; ++k) {
                uint c = lane + k * 32;
                float v = (t == 0) ? 0.0f : float(x[prev_base + c]);
                vals[k] = v;
                sum_sq += v * v;
            }
            #pragma unroll
            for (uint k = 8; k < 16; ++k) {
                uint c = lane + k * 32;
                float v = float(x[cur_base + c]);
                vals[k] = v;
                sum_sq += v * v;
            }

            float total_sq = simd_sum(sum_sq);
            float inv_rms = metal::rsqrt(total_sq * (1.0f / 512.0f) + float(eps_val));

            #pragma unroll
            for (uint k = 0; k < 16; ++k) {
                uint c = lane + k * 32;
                out[cur_base + c] = T(vals[k] * inv_rms);
            }
        """,
        header: "#include <metal_stdlib>\nusing namespace metal;\n",
        ensureRowContiguous: true
    )

    /// 4-frame-tiled coalesced 1D depthwise convolution (`groups == C`, `stride == 1`, `dilation == 1`)
    /// with optional fused `+ x` residual for `[1, L, C]` and pre-transposed `w_kc: [K, C]`.
    /// Replaces MLX's generic `groups = 2176 / 512 / 256` conv1d path with 4x weight reuse & 3.4x sliding-window reuse.
    private static let depthwiseConv1dTiledKernel: MLXFast.MLXFastKernel = MLXFast.metalKernel(
        name: "patter_depthwise_conv1d_tiled4",
        inputNames: ["x", "w_kc", "seq_len_val", "channels_val"],
        outputNames: ["out"],
        source: """
            uint c = thread_position_in_grid.x;
            uint t_blk = thread_position_in_grid.y;
            uint L = uint(seq_len_val);
            uint C = uint(channels_val);
            uint t0 = t_blk << 2;
            if (c >= C || t0 >= L) return;

            constexpr uint SPAN = K + 3;
            float x_win[SPAN];
            int base_t = int(t0) - int(PAD);

            #pragma unroll
            for (uint s = 0; s < SPAN; ++s) {
                int ti = base_t + int(s);
                x_win[s] = (ti >= 0 && uint(ti) < L) ? float(x[size_t(uint(ti)) * size_t(C) + size_t(c)]) : 0.0f;
            }

            float acc0 = ADD_RESIDUAL ? x_win[PAD]     : 0.0f;
            float acc1 = ADD_RESIDUAL ? x_win[PAD + 1] : 0.0f;
            float acc2 = ADD_RESIDUAL ? x_win[PAD + 2] : 0.0f;
            float acc3 = ADD_RESIDUAL ? x_win[PAD + 3] : 0.0f;

            #pragma unroll
            for (uint k = 0; k < K; ++k) {
                float wk = float(w_kc[size_t(k) * size_t(C) + size_t(c)]);
                acc0 = metal::fma(x_win[k],     wk, acc0);
                acc1 = metal::fma(x_win[k + 1], wk, acc1);
                acc2 = metal::fma(x_win[k + 2], wk, acc2);
                acc3 = metal::fma(x_win[k + 3], wk, acc3);
            }

            out[size_t(t0) * size_t(C) + size_t(c)] = T(acc0);
            if (t0 + 1 < L) out[size_t(t0 + 1) * size_t(C) + size_t(c)] = T(acc1);
            if (t0 + 2 < L) out[size_t(t0 + 2) * size_t(C) + size_t(c)] = T(acc2);
            if (t0 + 3 < L) out[size_t(t0 + 3) * size_t(C) + size_t(c)] = T(acc3);
        """,
        header: "#include <metal_stdlib>\nusing namespace metal;\n",
        ensureRowContiguous: true
    )

    /// Coalesced 2-channel-per-group dilated 1D convolution (`K = 39, padding = 38, dilation = 2, groups = 256`)
    /// reading directly from `(d0: [1, L, 256], p1: [1, L, 256])` without materializing `concatenated([d0, p1])`.
    private static let dilatedGrouped2Conv1d256Kernel: MLXFast.MLXFastKernel = MLXFast.metalKernel(
        name: "patter_dilated2_grouped2_conv1d_256",
        inputNames: ["d0", "p1", "w0_kc", "w1_kc", "seq_len_val"],
        outputNames: ["out"],
        source: """
            uint c = thread_position_in_grid.x;
            uint t = thread_position_in_grid.y;
            uint L = uint(seq_len_val);
            if (c >= 256 || t >= L) return;

            device const T* src = (c < 128) ? d0 : p1;
            uint c0 = (c < 128) ? (c << 1) : ((c - 128) << 1);
            uint c1 = c0 + 1;

            float acc = 0.0f;
            int base_t = int(t) - 38;
            #pragma unroll
            for (uint k = 0; k < 39; ++k) {
                int ti = base_t + int(k << 1);
                if (ti >= 0 && uint(ti) < L) {
                    size_t row = size_t(uint(ti)) << 8;
                    float v0 = float(src[row + c0]);
                    float v1 = float(src[row + c1]);
                    acc = metal::fma(v0, float(w0_kc[(k << 8) + c]), acc);
                    acc = metal::fma(v1, float(w1_kc[(k << 8) + c]), acc);
                }
            }
            out[(size_t(t) << 8) + size_t(c)] = T(acc);
        """,
        header: "#include <metal_stdlib>\nusing namespace metal;\n",
        ensureRowContiguous: true
    )

    /// Single-threadgroup (128 threads = 4 SIMD warps) recurrent Silero-VAD LSTM(128) + ReLU + FinalConv + Sigmoid kernel.
    /// Runs all `num_steps` recurrent steps entirely in registers + 1 KiB threadgroup memory with 1 barrier/step.
    private static let sileroLSTM128HeadKernel: MLXFast.MLXFastKernel = MLXFast.metalKernel(
        name: "patter_silero_lstm128_head",
        inputNames: ["x_proj", "wh_perm", "final_w", "final_b", "num_steps_val"],
        outputNames: ["out_probs"],
        source: """
            threadgroup float shared_h[2][128];
            threadgroup float warp_sums[2][4];

            uint tid = thread_position_in_threadgroup.x;
            uint simd_lane = tid & 31;
            uint simd_id = tid >> 5;
            uint num_steps = uint(num_steps_val);

            device const float4* x_proj4 = (device const float4*)x_proj;
            device const float4* wh4 = (device const float4*)wh_perm;
            float fw = final_w[tid];
            float fb = final_b[0];
            float c = 0.0f;

            for (uint s = 0; s < num_steps; ++s) {
                float4 ifgo = x_proj4[s * 128 + tid];
                if (s > 0) {
                    uint prev_buf = (s - 1) & 1;
                    for (uint j = 0; j < 128; ++j) {
                        ifgo += wh4[j * 128 + tid] * shared_h[prev_buf][j];
                    }
                }

                float gi = 1.0f / (1.0f + metal::exp(-ifgo.x));
                float gf = 1.0f / (1.0f + metal::exp(-ifgo.y));

                float gz = metal::clamp(ifgo.z, -20.0f, 20.0f);
                float ez = metal::exp(-2.0f * metal::abs(gz));
                float tz = (1.0f - ez) / (1.0f + ez);
                float gg = gz >= 0.0f ? tz : -tz;

                float go = 1.0f / (1.0f + metal::exp(-ifgo.w));

                c = (s == 0) ? (gi * gg) : (gf * c + gi * gg);

                float cz = metal::clamp(c, -20.0f, 20.0f);
                float ec = metal::exp(-2.0f * metal::abs(cz));
                float tc = (1.0f - ec) / (1.0f + ec);
                float tanh_c = cz >= 0.0f ? tc : -tc;

                float h_new = go * tanh_c;
                shared_h[s & 1][tid] = h_new;

                float prod = metal::max(h_new, 0.0f) * fw;
                float wsum = simd_sum(prod);
                uint buf = s & 1;
                if (simd_lane == 0) {
                    warp_sums[buf][simd_id] = wsum;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);

                if (tid == 0) {
                    float logit = (warp_sums[buf][0] + warp_sums[buf][1]) + (warp_sums[buf][2] + warp_sums[buf][3]) + fb;
                    out_probs[s] = 1.0f / (1.0f + metal::exp(-logit));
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
        normFirst: Bool,
        traditional: Bool = false
    ) -> MLXArray? {
        guard x.ndim == 4, x.dim(0) == 1 else { return nil }
        let h = x.dim(1)
        let l = x.dim(2)
        let d = x.dim(3)
        guard h > 0, l > 0, d == 64 || d == 128 || d == 256,
              weight.size >= d, invFreq.size >= d / 2 else { return nil }
        let dtype = x.dtype
        guard dtype == .float16 || dtype == .bfloat16 || dtype == .float32 else { return nil }

        return qkNormRoPEScalarKernel(
            [x, weight, invFreq, Int32(offset), eps, Int32(l)],
            template: [
                ("T", dtype),
                ("D", d),
                ("NORM_FIRST", normFirst),
                ("TRADITIONAL", traditional),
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
        normFirst: Bool,
        traditional: Bool = false
    ) -> MLXArray? {
        guard x.ndim == 4 else { return nil }
        let b = x.dim(0)
        let h = x.dim(1)
        let l = x.dim(2)
        let d = x.dim(3)
        guard b > 0, h > 0, l > 0, d == 64 || d == 128 || d == 256,
              weight.size >= d, invFreq.size >= d / 2, batchOffsets.size >= b else { return nil }
        let dtype = x.dtype
        guard dtype == .float16 || dtype == .bfloat16 || dtype == .float32 else { return nil }

        return qkNormRoPEBatchKernel(
            [x, weight, invFreq, batchOffsets.asType(.int32), eps, Int32(h), Int32(l)],
            template: [
                ("T", dtype),
                ("D", d),
                ("NORM_FIRST", normFirst),
                ("TRADITIONAL", traditional),
            ],
            grid: (32, l, b * h),
            threadGroup: (32, 1, 1),
            outputShapes: [[b, h, l, d]],
            outputDTypes: [dtype]
        ).first
    }

    /// Single-launch fused QKV-Split + Transpose + optional QK-RMSNorm + RoPE for `B == 1, L >= 1`.
    static func qkvSplitNormRoPE(
        _ qkv: MLXArray,
        qWeight: MLXArray?,
        kWeight: MLXArray?,
        invFreq: MLXArray,
        offset: Int,
        eps: Float,
        numHeads: Int,
        numKvHeads: Int,
        headDim: Int,
        normFirst: Bool,
        traditional: Bool = false
    ) -> (MLXArray, MLXArray, MLXArray)? {
        guard qkv.ndim == 3, qkv.dim(0) == 1 else { return nil }
        let l = qkv.dim(1)
        let totalH = numHeads + 2 * numKvHeads
        guard headDim == 64 || headDim == 128 || headDim == 256,
              totalH > 0, l > 0,
              invFreq.size >= headDim / 2,
              qkv.dim(2) == totalH * headDim else { return nil }
        let dtype = qkv.dtype
        guard dtype == .float16 || dtype == .bfloat16 || dtype == .float32 else { return nil }
        let hasNorm = qWeight != nil && kWeight != nil
        if (qWeight != nil) != (kWeight != nil) { return nil }
        if let qWeight, let kWeight, (qWeight.size < headDim || kWeight.size < headDim) { return nil }

        let outs = qkvSplitNormRoPEScalarKernel(
            [qkv, qWeight ?? invFreq, kWeight ?? invFreq, invFreq, Int32(offset), eps, Int32(l)],
            template: [
                ("T", dtype),
                ("D", headDim),
                ("H_Q", numHeads),
                ("H_KV", numKvHeads),
                ("NORM_FIRST", normFirst),
                ("HAS_NORM", hasNorm),
                ("TRADITIONAL", traditional),
            ],
            grid: (32, l, totalH),
            threadGroup: (32, 1, 1),
            outputShapes: [
                [1, numHeads, l, headDim],
                [1, numKvHeads, l, headDim],
                [1, numKvHeads, l, headDim],
            ],
            outputDTypes: [dtype, dtype, dtype]
        )
        guard outs.count == 3 else { return nil }
        return (outs[0], outs[1], outs[2])
    }

    /// Single-launch batched fused QKV-Split + Transpose + optional QK-RMSNorm + RoPE for `[B, L, totalDim]`.
    static func qkvSplitNormRoPE(
        _ qkv: MLXArray,
        qWeight: MLXArray?,
        kWeight: MLXArray?,
        invFreq: MLXArray,
        batchOffsets: MLXArray,
        eps: Float,
        numHeads: Int,
        numKvHeads: Int,
        headDim: Int,
        normFirst: Bool,
        traditional: Bool = false
    ) -> (MLXArray, MLXArray, MLXArray)? {
        guard qkv.ndim == 3 else { return nil }
        let b = qkv.dim(0)
        let l = qkv.dim(1)
        let totalH = numHeads + 2 * numKvHeads
        guard headDim == 64 || headDim == 128 || headDim == 256,
              b > 0, totalH > 0, l > 0,
              invFreq.size >= headDim / 2,
              batchOffsets.size >= b,
              qkv.dim(2) == totalH * headDim else { return nil }
        let dtype = qkv.dtype
        guard dtype == .float16 || dtype == .bfloat16 || dtype == .float32 else { return nil }
        let hasNorm = qWeight != nil && kWeight != nil
        if (qWeight != nil) != (kWeight != nil) { return nil }
        if let qWeight, let kWeight, (qWeight.size < headDim || kWeight.size < headDim) { return nil }

        let outs = qkvSplitNormRoPEBatchKernel(
            [qkv, qWeight ?? invFreq, kWeight ?? invFreq, invFreq, batchOffsets.asType(.int32), eps, Int32(l)],
            template: [
                ("T", dtype),
                ("D", headDim),
                ("H_Q", numHeads),
                ("H_KV", numKvHeads),
                ("NORM_FIRST", normFirst),
                ("HAS_NORM", hasNorm),
                ("TRADITIONAL", traditional),
            ],
            grid: (32, l, b * totalH),
            threadGroup: (32, 1, 1),
            outputShapes: [
                [b, numHeads, l, headDim],
                [b, numKvHeads, l, headDim],
                [b, numKvHeads, l, headDim],
            ],
            outputDTypes: [dtype, dtype, dtype]
        )
        guard outs.count == 3 else { return nil }
        return (outs[0], outs[1], outs[2])
    }

    /// Single-launch QKV-Split + Transpose `[B, L, (Hq + 2*Hkv)*D] -> ([B, Hq, L, D], [B, Hkv, L, D], [B, Hkv, L, D])`.
    static func qkvSplitTranspose(
        _ qkv: MLXArray,
        numHeads: Int,
        numKvHeads: Int,
        headDim: Int
    ) -> (MLXArray, MLXArray, MLXArray)? {
        guard qkv.ndim == 3 else { return nil }
        let b = qkv.dim(0)
        let l = qkv.dim(1)
        let totalH = numHeads + 2 * numKvHeads
        guard b > 0, l > 0, headDim > 0, qkv.dim(2) == totalH * headDim else { return nil }
        let dtype = qkv.dtype
        guard dtype == .float16 || dtype == .bfloat16 || dtype == .float32 else { return nil }

        let outs = qkvSplitTransposeKernel(
            [qkv, Int32(l)],
            template: [
                ("T", dtype),
                ("D", headDim),
                ("H_Q", numHeads),
                ("H_KV", numKvHeads),
            ],
            grid: (32, l, b * totalH),
            threadGroup: (32, 1, 1),
            outputShapes: [
                [b, numHeads, l, headDim],
                [b, numKvHeads, l, headDim],
                [b, numKvHeads, l, headDim],
            ],
            outputDTypes: [dtype, dtype, dtype]
        )
        guard outs.count == 3 else { return nil }
        return (outs[0], outs[1], outs[2])
    }

    /// Single-launch 4-wide GateUp-Split + SwiGLU for `[..., 2 * M]` (`M % 4 == 0`).
    static func gateUpSwiGLU(_ gateUp: MLXArray) -> MLXArray? {
        guard gateUp.ndim >= 2 else { return nil }
        let fullDim = gateUp.dim(-1)
        guard fullDim >= 8, fullDim % 8 == 0 else { return nil }
        let dtype = gateUp.dtype
        guard dtype == .float16 || dtype == .bfloat16 || dtype == .float32 else { return nil }

        let halfDim = fullDim / 2
        let rows = gateUp.size / fullDim
        guard rows > 0 else { return nil }
        var outShape = gateUp.shape
        outShape[outShape.count - 1] = halfDim

        let cols4 = halfDim / 4
        let tgX = min(256, max(32, ((cols4 + 31) / 32) * 32))
        return gateUpSwiGLUKernel(
            [gateUp, Int32(halfDim)],
            template: [("T", dtype)],
            grid: (cols4, rows, 1),
            threadGroup: (tgX, 1, 1),
            outputShapes: [outShape],
            outputDTypes: [dtype]
        ).first
    }

    /// Single-launch 4-wide GateUp-Split + GeGLU (`geluApproximate(gate) * up`) for `[..., 2 * M]` (`M % 4 == 0`).
    static func gateUpGeGLU(_ gateUp: MLXArray) -> MLXArray? {
        guard gateUp.ndim >= 2 else { return nil }
        let fullDim = gateUp.dim(-1)
        guard fullDim >= 8, fullDim % 8 == 0 else { return nil }
        let dtype = gateUp.dtype
        guard dtype == .float16 || dtype == .bfloat16 || dtype == .float32 else { return nil }

        let halfDim = fullDim / 2
        let rows = gateUp.size / fullDim
        guard rows > 0 else { return nil }
        var outShape = gateUp.shape
        outShape[outShape.count - 1] = halfDim

        let cols4 = halfDim / 4
        let tgX = min(256, max(32, ((cols4 + 31) / 32) * 32))
        return gateUpGeGLUKernel(
            [gateUp, Int32(halfDim)],
            template: [("T", dtype)],
            grid: (cols4, rows, 1),
            threadGroup: (tgX, 1, 1),
            outputShapes: [outShape],
            outputDTypes: [dtype]
        ).first
    }

    /// Single-launch 4-wide GLU-Split (`a * sigmoid(b)`) for `[..., 2 * M]` (`M % 4 == 0`).
    static func gluSplit(_ ab: MLXArray) -> MLXArray? {
        guard ab.ndim >= 2 else { return nil }
        let fullDim = ab.dim(-1)
        guard fullDim >= 8, fullDim % 8 == 0 else { return nil }
        let dtype = ab.dtype
        guard dtype == .float16 || dtype == .bfloat16 || dtype == .float32 else { return nil }

        let halfDim = fullDim / 2
        let rows = ab.size / fullDim
        guard rows > 0 else { return nil }
        var outShape = ab.shape
        outShape[outShape.count - 1] = halfDim

        let cols4 = halfDim / 4
        let tgX = min(256, max(32, ((cols4 + 31) / 32) * 32))
        return gluSplitKernel(
            [ab, Int32(halfDim)],
            template: [("T", dtype)],
            grid: (cols4, rows, 1),
            threadGroup: (tgX, 1, 1),
            outputShapes: [outShape],
            outputDTypes: [dtype]
        ).first
    }

    /// Single-launch MossFormer2 Token-Shift + unit ScaleNorm (`rmsNorm(eps: 1e-12)`) for `[1, L, 512]`.
    static func tokenShiftRMSNorm512(_ x: MLXArray, eps: Float = 1e-12) -> MLXArray? {
        guard x.ndim == 3, x.dim(0) == 1, x.dim(2) == 512 else { return nil }
        let l = x.dim(1)
        guard l > 0 else { return nil }
        let dtype = x.dtype
        guard dtype == .float16 || dtype == .bfloat16 || dtype == .float32 else { return nil }

        return tokenShiftRMSNorm512Kernel(
            [x, eps],
            template: [("T", dtype)],
            grid: (32, l, 1),
            threadGroup: (32, 1, 1),
            outputShapes: [[1, l, 512]],
            outputDTypes: [dtype]
        ).first
    }

    /// 4-frame-tiled coalesced 1D depthwise convolution (`groups == C`) with optional `+ x` residual for `[1, L, C]`.
    /// `weightKC` must be pre-transposed to `[K, C]`.
    static func depthwiseConv1d(
        _ x: MLXArray,
        weightKC: MLXArray,
        kernelSize: Int,
        padding: Int,
        addResidual: Bool
    ) -> MLXArray? {
        guard x.ndim == 3, x.dim(0) == 1 else { return nil }
        let l = x.dim(1)
        let c = x.dim(2)
        guard l > 0, c > 0,
              (kernelSize == 17 && padding == 8) || (kernelSize == 39 && padding == 19),
              weightKC.shape == [kernelSize, c] else { return nil }
        let dtype = x.dtype
        guard dtype == .float16 || dtype == .bfloat16 || dtype == .float32 else { return nil }

        let tBlocks = (l + 3) / 4
        let tgX = min(256, max(32, ((c + 31) / 32) * 32))
        let gridX = ((c + tgX - 1) / tgX) * tgX
        return depthwiseConv1dTiledKernel(
            [x, weightKC, Int32(l), Int32(c)],
            template: [
                ("T", dtype),
                ("K", kernelSize),
                ("PAD", padding),
                ("ADD_RESIDUAL", addResidual),
            ],
            grid: (gridX, tBlocks, 1),
            threadGroup: (tgX, 1, 1),
            outputShapes: [[1, l, c]],
            outputDTypes: [dtype]
        ).first
    }

    /// Coalesced dilated 2-channel-per-group 1D convolution (`K = 39, padding = 38, dilation = 2, groups = 256`)
    /// directly over `(d0: [1, L, 256], p1: [1, L, 256])` without concatenating them first.
    static func dilatedGrouped2Conv1d256(
        d0: MLXArray,
        p1: MLXArray,
        weight0KC: MLXArray,
        weight1KC: MLXArray
    ) -> MLXArray? {
        guard d0.ndim == 3, d0.dim(0) == 1, d0.dim(2) == 256,
              p1.shape == d0.shape,
              p1.dtype == d0.dtype,
              weight0KC.shape == [39, 256],
              weight1KC.shape == [39, 256] else { return nil }
        let l = d0.dim(1)
        guard l > 0 else { return nil }
        let dtype = d0.dtype
        guard dtype == .float16 || dtype == .bfloat16 || dtype == .float32 else { return nil }

        return dilatedGrouped2Conv1d256Kernel(
            [d0, p1, weight0KC, weight1KC, Int32(l)],
            template: [("T", dtype)],
            grid: (256, l, 1),
            threadGroup: (64, 1, 1),
            outputShapes: [[1, l, 256]],
            outputDTypes: [dtype]
        ).first
    }

    /// Fused recurrent Silero-VAD 128-unit LSTM + ReLU + FinalConv + Sigmoid over `numSteps` frames.
    static func sileroLSTM128Head(
        xProj: MLXArray,
        whPerm: MLXArray,
        finalW: MLXArray,
        finalB: MLXArray
    ) -> MLXArray? {
        guard xProj.ndim == 2, xProj.dim(1) == 512,
              whPerm.shape == [128, 512],
              finalW.size == 128,
              finalB.size == 1 else { return nil }
        let steps = xProj.dim(0)
        guard steps > 0 else { return MLXArray.zeros([0], dtype: .float32) }

        return sileroLSTM128HeadKernel(
            [
                xProj.asType(.float32),
                whPerm,
                finalW,
                finalB,
                Int32(steps),
            ],
            grid: (128, 1, 1),
            threadGroup: (128, 1, 1),
            outputShapes: [[steps]],
            outputDTypes: [.float32]
        ).first
    }
}
