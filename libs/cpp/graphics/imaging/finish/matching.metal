#include <metal_stdlib>

#include "graphics/imaging/finish/matching.h"
#include "graphics/shading/color.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr constant float2 match_r2_step = float2(0.754877666F, 0.569840291F);
constexpr constant uint match_bins = 64U;
constexpr constant uint match_zones = 5U;
constexpr constant float match_zone_centers[match_zones] = {0.14F, 0.32F, 0.50F, 0.68F, 0.86F};
constexpr constant float match_zone_sigma = 0.16F;
constexpr constant float match_fixed_scale = 65536.0F;

inline auto wrap_pi(const float angle) -> float { return angle - math_tau * metal::round(angle / math_tau); }

inline auto soft_sdr(const float3 rgb) -> float3 {
    const float3 positive = metal::max(rgb, 0.0F);
    const float peak = metal::max3(positive.r, positive.g, positive.b);
    return peak > 1.0F ? positive / peak : positive;
}

inline auto reduce_float4(threadgroup float4* const scratch, const uint index, const float4 value) -> float4 {
    scratch[index] = value;
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto folded = [&](const auto& self, const uint stride) -> uint {
        each(0U, uint(index < stride), 1U, [&](const uint) { scratch[index] += scratch[index + stride]; });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return stride > 1U ? self(self, stride >> 1U) : 0U;
    };
    static_cast<void>(folded(folded, 128U));
    return scratch[0];
}

inline auto zone_weight(const float lightness, const uint zone) -> float {
    const float d = (lightness - match_zone_centers[zone]) / match_zone_sigma;
    return metal::fast::exp(-0.5F * d * d);
}

inline auto inv_cdf(const threadgroup float* const cdf, const float probability) -> float {
    const float p = metal::saturate(probability);
    const uint upper = partition_point(0U, match_bins, [&](const uint bin) { return cdf[bin] < p; });
    const uint hi = metal::min(upper, match_bins - 1U);
    const uint lo = hi > 0U ? hi - 1U : 0U;
    const float c_lo = lo < hi ? cdf[lo] : 0.0F;
    const float c_hi = cdf[hi];
    const float frac = hi > lo ? safe_div(p - c_lo, c_hi - c_lo) : 0.0F;
    return (float(lo) + metal::saturate(frac)) / float(match_bins - 1U);
}

inline auto sym2_sqrt(const float3 m) -> float3 {
    const float det = metal::max(m.x * m.z - m.y * m.y, 1e-12F);
    const float s = metal::sqrt(det);
    const float t = metal::sqrt(metal::max(m.x + m.z + 2.0F * s, 1e-12F));
    return float3((m.x + s) / t, m.y / t, (m.z + s) / t);
}

inline auto sym2_inv(const float3 m) -> float3 {
    const float det = metal::max(m.x * m.z - m.y * m.y, 1e-12F);
    return float3(m.z, -m.y, m.x) / det;
}

inline auto sym2_sandwich(const float3 a, const float3 b) -> float3 {
    const float ab00 = a.x * b.x + a.y * b.y;
    const float ab01 = a.x * b.y + a.y * b.z;
    const float ab10 = a.y * b.x + a.z * b.y;
    const float ab11 = a.y * b.y + a.z * b.z;
    return float3(ab00 * a.x + ab01 * a.y, ab00 * a.y + ab01 * a.z, ab10 * a.y + ab11 * a.z);
}

inline auto sym2_clamp_eigenvalues(const float3 m, const float low, const float high) -> float3 {
    const float half_trace = 0.5F * (m.x + m.z);
    const float half_diff = 0.5F * (m.x - m.z);
    const float radius = metal::sqrt(half_diff * half_diff + m.y * m.y);
    const float l1 = metal::clamp(half_trace + radius, low, high);
    const float l2 = metal::clamp(half_trace - radius, low, high);
    const float avg = 0.5F * (l1 + l2);
    const float spread = 0.5F * (l1 - l2);
    const float scale = radius > 1e-7F ? spread / radius : 0.0F;
    return float3(avg + half_diff * scale, m.y * scale, avg - half_diff * scale);
}

inline auto monge_kantorovich_2d(const float3 cov_src, const float3 cov_ref) -> float3 {
    constexpr float reg = 0.0014F;
    const float3 s = cov_src + float3(reg, 0.0F, reg);
    const float3 r = cov_ref + float3(reg, 0.0F, reg);
    const float3 s_half = sym2_sqrt(s);
    const float3 s_inv_half = sym2_inv(s_half);
    const float3 inner_sqrt = sym2_sqrt(sym2_sandwich(s_half, r));
    return sym2_clamp_eigenvalues(sym2_sandwich(s_inv_half, inner_sqrt), 0.58F, 1.42F);
}

inline auto soft_cap_2d(const float2 value, const float cap) -> float2 {
    const float mag = metal::length(value);
    const float capped = cap > 0.0F ? cap * mag / (cap + mag) : 0.0F;
    return value * safe_div(capped, mag);
}

inline auto oklab_gamut_clip(const float3 lab) -> float3 {
    const float3 raw = oklab_to_rgb(lab);
    const bool inside = metal::all(raw >= 0.0F && raw <= 1.0F);
    const auto clipped = [&] {
        const float l = metal::saturate(lab.x);
        const auto search = [&](const auto& self, const float lo, const float hi, const uint step) -> float {
            const float mid = 0.5F * (lo + hi);
            const float3 rgb = oklab_to_rgb(float3(l, lab.yz * mid));
            const bool ok = metal::all(rgb >= 0.0F && rgb <= 1.0F);
            return step < 8U ? self(self, ok ? mid : lo, ok ? hi : mid, step + 1U) : lo;
        };
        const float scale = search(search, 0.0F, 1.0F, 0U);
        return metal::saturate(oklab_to_rgb(float3(l, lab.yz * scale)));
    };
    return inside ? raw : clipped();
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(256)]] void match_statistics(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> reference [[texture(2)]],
    const uint2 tile [[threadgroup_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]]) {
    constexpr uint samples_per_thread = 64U;
    threadgroup metal::atomic_uint l_hist[2U * match_bins];
    threadgroup metal::atomic_uint h_weight[2U * match_bins];
    threadgroup metal::atomic_uint h_chroma[2U * match_bins];
    threadgroup float4 scratch[256];
    threadgroup float4 zone_rows[30];
    threadgroup float4 global_rows[3];
    each(0U, uint(tile.x == 0U && tile.y == 0U), 1U, [&](const uint) {
        each(index, 2U * match_bins, 256U, [&](const uint slot) {
            metal::atomic_store_explicit(&l_hist[slot], 0U, metal::memory_order_relaxed);
            metal::atomic_store_explicit(&h_weight[slot], 0U, metal::memory_order_relaxed);
            metal::atomic_store_explicit(&h_chroma[slot], 0U, metal::memory_order_relaxed);
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const auto measure = [&](const metal::texture2d<float, metal::access::read> image, const uint side) {
            const uint2 extent = texture_extent(image);
            const uint2 limit = extent - 1U;
            const float2 size = float2(extent);
            const uint base = side * match_bins;
            float4 zm[match_zones];
            float4 zc[match_zones];
            float4 zl[match_zones];
            each(0U, match_zones, 1U, [&](const uint z) {
                zm[z] = float4(0.0F);
                zc[z] = float4(0.0F);
                zl[z] = float4(0.0F);
            });
            float4 g_lc(0.0F);
            float4 g_ab(0.0F);
            each(0U, samples_per_thread, 1U, [&](const uint s) {
                const uint id = index * samples_per_thread + s;
                const float2 uv = metal::fract(0.5F + float(id) * match_r2_step);
                const uint2 at = metal::min(uint2(uv * size), limit);
                const float4 texel = image.read(at);
                const bool valid = texel.a > 0.0F && present(texel);
                const float3 rgb = valid ? soft_sdr(unpremultiply_translucent(texel).rgb) : float3(0.0F);
                const float3 lab = valid ? rgb_to_oklab(rgb) : float3(0.0F);
                const float l = metal::saturate(lab.x);
                const float2 ab = lab.yz;
                const float chroma = metal::length(ab);
                const uint l_bin = metal::min(uint(l * float(match_bins - 1U) + 0.5F), match_bins - 1U);
                static_cast<void>(valid ? metal::atomic_fetch_add_explicit(&l_hist[base + l_bin], 1U, metal::memory_order_relaxed) : 0U);
                const float hue_norm = metal::fract(metal::precise::atan2(ab.y, ab.x) / math_tau);
                const uint h_bin = metal::min(uint(hue_norm * float(match_bins)), match_bins - 1U);
                const float cw = valid ? smootherstep(0.015F, 0.055F, chroma) : 0.0F;
                const uint cw_u = uint(cw * match_fixed_scale + 0.5F);
                const uint cc_u = uint(cw * metal::min(chroma, 0.5F) * match_fixed_scale + 0.5F);
                static_cast<void>(cw_u > 0U ? metal::atomic_fetch_add_explicit(&h_weight[base + h_bin], cw_u, metal::memory_order_relaxed) : 0U);
                static_cast<void>(cc_u > 0U ? metal::atomic_fetch_add_explicit(&h_chroma[base + h_bin], cc_u, metal::memory_order_relaxed) : 0U);
                const float low_gate = metal::fast::exp(-(chroma / 0.085F) * (chroma / 0.085F));
                each(0U, match_zones, 1U, [&](const uint z) {
                    const float w = valid ? zone_weight(l, z) : 0.0F;
                    const float wl = w * low_gate;
                    zm[z] += float4(ab * w, w, l * w);
                    zc[z] += float4(ab.x * ab.x * w, ab.x * ab.y * w, ab.y * ab.y * w, 0.0F);
                    zl[z] += float4(ab * wl, wl, 0.0F);
                });
                g_lc += valid ? float4(l, l * l, chroma, 1.0F) : float4(0.0F);
                g_ab += valid ? float4(ab, 0.0F, 0.0F) : float4(0.0F);
            });
            const float4 g_lc_sum = reduce_float4(scratch, index, g_lc);
            const float4 g_ab_sum = reduce_float4(scratch, index, g_ab);
            const float count = metal::max(g_lc_sum.w, 1.0F);
            const float mean_l = g_lc_sum.x / count;
            const float std_l = metal::sqrt(metal::max(g_lc_sum.y / count - mean_l * mean_l, 0.0F));
            each(0U, uint(index == 0U), 1U, [&](const uint) {
                global_rows[side] = float4(mean_l, std_l, g_lc_sum.z / count, g_lc_sum.w);
                global_rows[2] = side == 0U ? float4(g_ab_sum.xy / count, 0.0F, 0.0F) : float4(global_rows[2].xy, g_ab_sum.xy / count);
            });
            each(0U, match_zones, 1U, [&](const uint z) {
                const float4 sm = reduce_float4(scratch, index, zm[z]);
                const float4 sc = reduce_float4(scratch, index, zc[z]);
                const float4 sl = reduce_float4(scratch, index, zl[z]);
                each(0U, uint(index == 0U), 1U, [&](const uint) {
                    const float w = metal::max(sm.z, 1e-6F);
                    const float2 mean_ab = sm.xy / w;
                    const float3 cov = float3(metal::max(sc.x / w - mean_ab.x * mean_ab.x, 0.0F), sc.y / w - mean_ab.x * mean_ab.y, metal::max(sc.z / w - mean_ab.y * mean_ab.y, 0.0F));
                    const float wl = metal::max(sl.z, 1e-6F);
                    const uint dst = side * 15U + z * 3U;
                    zone_rows[dst + 0U] = float4(mean_ab, sm.z / count, sm.w / w);
                    zone_rows[dst + 1U] = float4(cov, 0.0F);
                    zone_rows[dst + 2U] = float4(sl.xy / wl, sl.z / count, 0.0F);
                });
            });
        };
        measure(source, 0U);
        measure(reference, 1U);
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const float src_total = metal::max(global_rows[0].w, 1.0F);
        const float ref_total = metal::max(global_rows[1].w, 1.0F);
        each(index, match_bins, 256U, [&](const uint bin) {
            const float sl = float(metal::atomic_load_explicit(&l_hist[bin], metal::memory_order_relaxed)) / src_total;
            const float rl = float(metal::atomic_load_explicit(&l_hist[match_bins + bin], metal::memory_order_relaxed)) / ref_total;
            output.write(float4(sl, rl, global_rows[0].w, global_rows[1].w), uint2(bin, 0U));
            const float sw = float(metal::atomic_load_explicit(&h_weight[bin], metal::memory_order_relaxed)) / (match_fixed_scale * src_total);
            const float sc = float(metal::atomic_load_explicit(&h_chroma[bin], metal::memory_order_relaxed)) / (match_fixed_scale * src_total);
            const float rw = float(metal::atomic_load_explicit(&h_weight[match_bins + bin], metal::memory_order_relaxed)) / (match_fixed_scale * ref_total);
            const float rc = float(metal::atomic_load_explicit(&h_chroma[match_bins + bin], metal::memory_order_relaxed)) / (match_fixed_scale * ref_total);
            output.write(float4(sw, sc, rw, rc), uint2(bin, 1U));
            output.write(bin < 30U ? zone_rows[bin] : float4(0.0F), uint2(bin, 2U));
            output.write(bin < 3U ? global_rows[bin] : float4(0.0F), uint2(bin, 3U));
        });
    });
}

[[kernel, max_total_threads_per_threadgroup(256)]] void match_solve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> stats [[texture(1)]],
    const uint2 tile [[threadgroup_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]]) {
    threadgroup float src_cdf[match_bins];
    threadgroup float ref_cdf[match_bins];
    threadgroup float raw_tone[match_bins];
    threadgroup float bounded_tone[match_bins];
    threadgroup float final_tone[match_bins];
    threadgroup float src_hw[match_bins];
    threadgroup float src_hc[match_bins];
    threadgroup float ref_hw[match_bins];
    threadgroup float ref_hc[match_bins];
    threadgroup float raw_dh[match_bins];
    threadgroup float raw_sh[match_bins];
    threadgroup float2 zone_delta[match_zones];
    threadgroup float3 zone_mat[match_zones];
    threadgroup float shared_meta[4];
    each(0U, uint(tile.x == 0U && tile.y == 0U), 1U, [&](const uint) {
        const float4 src_global = stats.read(uint2(0U, 3U));
        const float4 ref_global = stats.read(uint2(1U, 3U));
        const bool valid = src_global.w >= 1.0F && ref_global.w >= 1.0F;
        each(index, match_bins, 256U, [&](const uint bin) {
            const float4 h = stats.read(uint2(bin, 1U));
            src_hw[bin] = h.x;
            src_hc[bin] = h.y;
            ref_hw[bin] = h.z;
            ref_hc[bin] = h.w;
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        each(0U, uint(index == 0U), 1U, [&](const uint) {
            constexpr float floor_mass = 0.08F / float(match_bins);
            const auto build_cdf = [&](const auto& self, const uint bin, const float2 acc) -> float2 {
                const float4 row = stats.read(uint2(bin, 0U));
                const float2 next = acc + float2(row.x, row.y) + floor_mass;
                src_cdf[bin] = next.x;
                ref_cdf[bin] = next.y;
                return bin + 1U < match_bins ? self(self, bin + 1U, next) : next;
            };
            const float2 totals = build_cdf(build_cdf, 0U, float2(0.0F));
            each(0U, match_bins, 1U, [&](const uint bin) {
                src_cdf[bin] = safe_div(src_cdf[bin], totals.x, float(bin + 1U) / float(match_bins));
                ref_cdf[bin] = safe_div(ref_cdf[bin], totals.y, float(bin + 1U) / float(match_bins));
            });
            const float src_p05 = inv_cdf(src_cdf, 0.05F);
            const float src_p50 = inv_cdf(src_cdf, 0.50F);
            const float src_p95 = inv_cdf(src_cdf, 0.95F);
            const float ref_p05 = inv_cdf(ref_cdf, 0.05F);
            const float ref_p50 = inv_cdf(ref_cdf, 0.50F);
            const float ref_p95 = inv_cdf(ref_cdf, 0.95F);
            const float l_div = metal::abs(src_p50 - ref_p50) + 0.5F * (metal::abs(src_p05 - ref_p05) + metal::abs(src_p95 - ref_p95));
            const float tone_damp = valid ? 1.0F / (1.0F + 2.0F * l_div * l_div) : 0.0F;
            float src_h_tot = 0.0F;
            float ref_h_tot = 0.0F;
            each(0U, match_bins, 1U, [&](const uint bin) {
                src_h_tot += src_hw[bin];
                ref_h_tot += ref_hw[bin];
            });
            float overlap = 0.0F;
            each(0U, match_bins, 1U, [&](const uint bin) {
                float s_sm = 0.0F;
                float r_sm = 0.0F;
                float k_tot = 0.0F;
                each(0U, 13U, 1U, [&](const uint tap) {
                    const int d = int(tap) - 6;
                    const uint j = uint((int(bin) + d + int(match_bins)) % int(match_bins));
                    const float k = metal::fast::exp(-0.5F * float(d * d) / 9.0F);
                    s_sm += k * src_hw[j];
                    r_sm += k * ref_hw[j];
                    k_tot += k;
                });
                const float ps = safe_div(s_sm / k_tot, src_h_tot);
                const float pr = safe_div(r_sm / k_tot, ref_h_tot);
                overlap += metal::sqrt(metal::max(ps * pr, 0.0F));
            });
            const bool chromatic = src_h_tot > 0.015F && ref_h_tot > 0.015F;
            const float color_damp = valid ? metal::mix(0.50F, 1.0F, smootherstep(0.18F, 0.72F, chromatic ? overlap : 0.25F)) : 0.0F;
            shared_meta[0] = tone_damp;
            shared_meta[1] = color_damp;
            shared_meta[2] = float(valid);
            shared_meta[3] = overlap;
            each(0U, match_bins, 1U, [&](const uint bin) {
                const float l = float(bin) / float(match_bins - 1U);
                const float mapped = valid ? inv_cdf(ref_cdf, src_cdf[bin]) : l;
                const float black_fade = smootherstep(0.0F, 0.18F, l);
                const float white_fade = 1.0F - smootherstep(0.84F, 1.0F, l);
                const float raw_delta = mapped - l;
                const float black_cap = 0.055F * smootherstep(0.0F, 0.24F, l);
                const float limited = l < 0.24F && raw_delta > black_cap ? black_cap : raw_delta;
                const float anchor = metal::mix(0.28F, 1.0F, black_fade * white_fade);
                const float target = bin == 0U ? 0.0F : bin == match_bins - 1U ? 1.0F : metal::saturate(l + limited * tone_damp * anchor);
                raw_tone[bin] = target;
            });
            constexpr float step_unit = 1.0F / float(match_bins - 1U);
            bounded_tone[0] = 0.0F;
            const auto integrate = [&](const auto& self, const uint bin, const float acc) -> float {
                const float delta = metal::clamp(raw_tone[bin] - raw_tone[bin - 1U], 0.62F * step_unit, 1.60F * step_unit);
                const float next = acc + delta;
                bounded_tone[bin] = next;
                return bin + 1U < match_bins ? self(self, bin + 1U, next) : next;
            };
            const float span = integrate(integrate, 1U, 0.0F);
            each(0U, match_bins, 1U, [&](const uint bin) { bounded_tone[bin] = safe_div(bounded_tone[bin], span, float(bin) * step_unit); });
            final_tone[0] = 0.0F;
            final_tone[match_bins - 1U] = 1.0F;
            each(1U, match_bins - 1U, 1U, [&](const uint bin) {
                const auto smooth = [&](const auto& self, const uint tap, const float2 total) -> float {
                    const int d = int(tap) - 4;
                    const uint j = uint(metal::clamp(int(bin) + d, 0, int(match_bins) - 1));
                    const float k = metal::fast::exp(-0.5F * float(d * d) / 3.24F);
                    const float2 next = total + k * float2(bounded_tone[j], 1.0F);
                    return tap < 8U ? self(self, tap + 1U, next) : next.x / next.y;
                };
                final_tone[bin] = smooth(smooth, 0U, float2(0.0F));
            });
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const float tone_damp = shared_meta[0];
        const float color_damp = shared_meta[1];
        each(index, match_zones, 256U, [&](const uint z) {
            const float4 s_m = stats.read(uint2(z * 3U + 0U, 2U));
            const float4 s_c = stats.read(uint2(z * 3U + 1U, 2U));
            const float4 s_l = stats.read(uint2(z * 3U + 2U, 2U));
            const float4 r_m = stats.read(uint2(15U + z * 3U + 0U, 2U));
            const float4 r_c = stats.read(uint2(15U + z * 3U + 1U, 2U));
            const float4 r_l = stats.read(uint2(15U + z * 3U + 2U, 2U));
            const float support = smootherstep(0.015F, 0.075F, s_m.z) * smootherstep(0.015F, 0.075F, r_m.z);
            const float2 raw_shift = 0.70F * (r_l.xy - s_l.xy) + 0.30F * (r_m.xy - s_m.xy);
            zone_delta[z] = soft_cap_2d(raw_shift, 0.065F * color_damp) * support;
            const float3 mk = valid ? monge_kantorovich_2d(s_c.xyz, r_c.xyz) : float3(1.0F, 0.0F, 1.0F);
            const float blend = 0.80F * color_damp * support;
            zone_mat[z] = metal::mix(float3(1.0F, 0.0F, 1.0F), mk, blend);
        });
        each(index, match_bins, 256U, [&](const uint bin) {
            const float h_i = (float(bin) + 0.5F) / float(match_bins) * math_tau;
            float sum_sin = 0.0F;
            float sum_cos = 0.0F;
            float sum_w = 0.0F;
            float sum_rc = 0.0F;
            each(0U, match_bins, 1U, [&](const uint j) {
                const float h_j = (float(j) + 0.5F) / float(match_bins) * math_tau;
                const float diff = wrap_pi(h_j - h_i);
                const float k = metal::fast::exp(-0.5F * (diff / 0.38F) * (diff / 0.38F)) * ref_hw[j];
                sum_sin += k * metal::sin(diff);
                sum_cos += k * metal::cos(diff);
                sum_w += k;
                sum_rc += k * safe_div(ref_hc[j], ref_hw[j]);
            });
            const float support = smootherstep(0.002F, 0.025F, sum_w);
            const float raw_shift = sum_w > 1e-6F ? metal::precise::atan2(sum_sin, metal::max(sum_cos, 1e-6F)) : 0.0F;
            const float max_rot = 0.20F * color_damp * support;
            const float abs_shift = metal::abs(raw_shift);
            raw_dh[bin] = valid ? metal::copysign(max_rot > 0.0F ? max_rot * abs_shift / (max_rot + abs_shift) : 0.0F, raw_shift) : 0.0F;
            const float src_c = safe_div(src_hc[bin], src_hw[bin], 0.04F);
            const float ref_c = safe_div(sum_rc, sum_w, src_c);
            const float ratio = metal::clamp(safe_div(ref_c, metal::max(src_c, 0.025F), 1.0F), 0.72F, 1.32F);
            raw_sh[bin] = valid ? metal::mix(1.0F, ratio, 0.55F * color_damp * support) : 1.0F;
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        each(index, match_bins, 256U, [&](const uint bin) {
            const float l = float(bin) / float(match_bins - 1U);
            float2 d_ab(0.0F);
            float3 mat(0.0F);
            float w_tot = 0.0F;
            each(0U, match_zones, 1U, [&](const uint z) {
                const float w = zone_weight(l, z);
                d_ab += zone_delta[z] * w;
                mat += zone_mat[z] * w;
                w_tot += w;
            });
            const float end_taper = metal::fast::powr(metal::max(metal::sin(M_PI_F * l), 0.0F), 0.65F);
            d_ab = safe_div(d_ab, float2(w_tot)) * end_taper;
            mat = w_tot > 0.0F ? mat / w_tot : float3(1.0F, 0.0F, 1.0F);
            float dh_sm = 0.0F;
            float sh_sm = 0.0F;
            float k_tot = 0.0F;
            each(0U, 17U, 1U, [&](const uint tap) {
                const int d = int(tap) - 8;
                const uint j = uint((int(bin) + d + int(match_bins)) % int(match_bins));
                const float k = metal::fast::exp(-0.5F * float(d * d) / 14.0F);
                dh_sm += k * raw_dh[j];
                sh_sm += k * raw_sh[j];
                k_tot += k;
            });
            output.write(float4(final_tone[bin], d_ab.x, d_ab.y, tone_damp), uint2(bin, 0U));
            output.write(float4(mat.x, mat.y, mat.z, color_damp), uint2(bin, 1U));
            output.write(float4(dh_sm / k_tot, sh_sm / k_tot, 0.0F, 0.0F), uint2(bin, 2U));
        });
    });
}

[[kernel]] void match_apply(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float> model [[texture(2)]],
    constant Match_apply& settings [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 at = grid_position(within, origin);
    const float4 texel = source.read(at);
    const float4 straight = unpremultiply_translucent(texel);
    const float3 positive = metal::max(straight.rgb, 0.0F);
    const float peak = metal::max3(positive.r, positive.g, positive.b);
    const float hdr_gain = peak > 1.0F ? peak : 1.0F;
    const float3 sdr = positive / hdr_gain;
    const float3 lab = rgb_to_oklab(sdr);
    const float l = metal::saturate(lab.x);
    const float2 ab = lab.yz;
    const float chroma = metal::length(ab);
    const float lx = l * float(match_bins - 1U) + 0.5F;
    const float4 row0 = model.sample(linear, float2(lx, 0.5F));
    const float4 row1 = model.sample(linear, float2(lx, 1.5F));
    const float hue_angle = metal::precise::atan2(ab.y, ab.x);
    const float hue_pos = metal::fract(hue_angle / math_tau) * float(match_bins) - 0.5F;
    const int h0_raw = int(metal::floor(hue_pos));
    const float h_frac = hue_pos - float(h0_raw);
    const uint h0 = uint((h0_raw + int(match_bins)) % int(match_bins));
    const uint h1 = (h0 + 1U) % match_bins;
    const float2 h_params = metal::mix(model.read(uint2(h0, 2U)).xy, model.read(uint2(h1, 2U)).xy, h_frac);
    const float achromatic = metal::fast::exp(-(chroma / 0.032F) * (chroma / 0.032F));
    const float extreme_l = 1.0F - smootherstep(0.0F, 0.14F, l) * (1.0F - smootherstep(0.86F, 1.0F, l));
    const float neutral_w = metal::max(achromatic * 0.90F, extreme_l * 0.85F);
    const float neutral_guard = 1.0F - settings.neutral_protection * neutral_w;
    const float dh_skin = wrap_pi(hue_angle - 0.74F);
    const float skin_h = metal::fast::exp(-0.5F * (dh_skin / 0.38F) * (dh_skin / 0.38F));
    const float skin_c = smootherstep(0.016F, 0.042F, chroma) * (1.0F - smootherstep(0.115F, 0.175F, chroma));
    const float skin_l = smootherstep(0.16F, 0.30F, l) * (1.0F - smootherstep(0.84F, 0.94F, l));
    const float skin_w = skin_h * skin_c * skin_l;
    const float skin_guard = 1.0F - 0.82F * settings.skin_protection * skin_w;
    const float color_weight = settings.strength * settings.color * neutral_guard * skin_guard;
    const float2 ab_matrix = float2(row1.x * ab.x + row1.y * ab.y, row1.y * ab.x + row1.z * ab.y);
    const float chroma_gate = smootherstep(0.012F, 0.045F, chroma);
    const float2 ab_hued = rotation(h_params.x * chroma_gate) * (ab_matrix * metal::mix(1.0F, h_params.y, chroma_gate));
    const float2 ab_target = ab_hued + row0.yz;
    const float2 ab_mixed = metal::mix(ab, ab_target, color_weight);
    const float mixed_chroma = metal::length(ab_mixed);
    const float skin_floor = metal::mix(mixed_chroma, metal::max(mixed_chroma, 0.84F * chroma), settings.skin_protection * skin_w);
    const float2 ab_new = mixed_chroma > 1e-6F ? ab_mixed * (skin_floor / mixed_chroma) : ab_mixed;
    const float l_new = metal::mix(l, row0.x, settings.strength * settings.tone);
    const float3 mapped = oklab_gamut_clip(float3(l_new, ab_new)) * hdr_gain;
    const float3 negative_part = metal::min(straight.rgb, 0.0F);
    const float3 finished = metal::mix(straight.rgb, mapped + negative_part, float(texel.a > 0.0F && present(texel)));
    output.write(premultiply_translucent(float4(finished, texel.a)), at);
}
