#include <metal_stdlib>

#include "graphics/imaging/finish/matching.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/color.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr constant float2 match_r2_step = float2(0.754877666F, 0.569840291F);
constexpr constant uint match_bins = 64U;
constexpr constant float match_zone_centers[] = {0.14F, 0.32F, 0.50F, 0.68F, 0.86F};
constexpr constant uint match_zones = uint(sizeof(match_zone_centers) / sizeof(match_zone_centers[0]));
constexpr constant uint match_zone_columns = 3U * match_zones;
constexpr constant float match_zone_sigma = 0.16F;
constexpr constant float match_fixed_scale = 65536.0F;
constexpr constant uint match_moments = 2U + match_zone_columns;

inline auto wrap_pi(const float angle) -> float { return angle - math_tau * metal::round(angle / math_tau); }

inline auto soft_sdr(const float3 rgb) -> float3 {
    const float3 positive = metal::max(rgb, 0.0F);
    const float peak = metal::max3(positive.r, positive.g, positive.b);
    return peak > 1.0F ? positive / peak : positive;
}

inline auto zone_weight(const float lightness, const uint zone) -> float {
    const float d = (lightness - match_zone_centers[zone]) / match_zone_sigma;
    return metal::fast::exp(-0.5F * d * d);
}

template <uint Side>
inline auto inv_cdf(const threadgroup float2* const cdf, const float probability) -> float {
    const float p = metal::saturate(probability);
    const uint upper = partition_point(0U, match_bins, [&](const uint bin) { return cdf[bin][Side] < p; });
    const uint hi = metal::min(upper, match_bins - 1U);
    const uint lo = hi > 0U ? hi - 1U : 0U;
    const float c_lo = lo < hi ? cdf[lo][Side] : 0.0F;
    const float c_hi = cdf[hi][Side];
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

template <typename Term>
[[gnu::always_inline]] inline auto summed(const uint count, const Term term) -> decltype(term(0U)) {
    return fold(0U, count, 1U, decltype(term(0U))(0.0F), [&](const uint index, const auto held) { return held + term(index); });
}

template <int Radius, typename Term>
[[gnu::always_inline]] inline auto smoothed(const float variance, const Term term) -> decltype(term(0)) {
    return summed(uint(2 * Radius + 1), [&](const uint tap) {
        const int d = int(tap) - Radius;
        return metal::fast::exp(-0.5F * float(d * d) / variance) * term(d);
    });
}

inline auto circular(const uint bin, const int offset) -> uint { return uint((int(bin) + offset + int(match_bins)) % int(match_bins)); }

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(256)]] void match_statistics(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> reference [[texture(2)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint width [[threads_per_threadgroup]]) {
    constexpr uint samples_per_thread = 64U;
    threadgroup metal::atomic_uint l_hist[2U * match_bins];
    threadgroup metal::atomic_uint h_weight[2U * match_bins];
    threadgroup metal::atomic_uint h_chroma[2U * match_bins];
    threadgroup metal::atomic_float moments[2U * match_moments * 4U];
    each(index, 2U * match_bins, width, [&](const uint slot) {
        metal::atomic_store_explicit(&l_hist[slot], 0U, metal::memory_order_relaxed);
        metal::atomic_store_explicit(&h_weight[slot], 0U, metal::memory_order_relaxed);
        metal::atomic_store_explicit(&h_chroma[slot], 0U, metal::memory_order_relaxed);
    });
    each(index, 2U * match_moments * 4U, width, [&](const uint slot) { metal::atomic_store_explicit(&moments[slot], 0.0F, metal::memory_order_relaxed); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto measure = [&](const metal::texture2d<float, metal::access::read> image, const uint side) __attribute__((always_inline)) {
        const uint2 extent = texture_extent(image);
        const uint base = side * match_bins;
        const auto deposit = [&](const uint slot, const float4 value) __attribute__((always_inline)) {
            const float4 lanes = metal::simd_sum(value);
            each(0U, 4U * uint(metal::simd_is_first()), 1U, [&](const uint channel) {
                metal::atomic_fetch_add_explicit(&moments[(side * match_moments + slot) * 4U + channel], lanes[channel], metal::memory_order_relaxed);
            });
        };
        each(0U, samples_per_thread, 1U, [&](const uint s) {
            const float2 uv = metal::fract(0.5F + float(index * samples_per_thread + s) * match_r2_step);
            const float4 texel = image.read(metal::min(uint2(uv * float2(extent)), extent - 1U));
            const float4 straight = unpremultiply_translucent(texel);
            const bool valid = straight.a > 0.0F && present(straight);
            const float3 lab = valid ? rgb_to_oklab(soft_sdr(straight.rgb)) : float3(0.0F);
            const float l = metal::saturate(lab.x);
            const float2 ab = lab.yz;
            const float chroma = metal::length(ab);
            const uint l_bin = metal::min(uint(l * float(match_bins - 1U) + 0.5F), match_bins - 1U);
            static_cast<void>(valid ? metal::atomic_fetch_add_explicit(&l_hist[base + l_bin], 1U, metal::memory_order_relaxed) : 0U);
            const float hue_norm = chroma > 0.0F ? metal::fract(metal::precise::atan2(ab.y, ab.x) / math_tau) : 0.0F;
            const uint h_bin = metal::min(uint(hue_norm * float(match_bins)), match_bins - 1U);
            const float cw = valid ? smootherstep(0.015F, 0.055F, chroma) : 0.0F;
            const uint cw_u = uint(cw * match_fixed_scale + 0.5F);
            const uint cc_u = uint(cw * metal::min(chroma, 0.5F) * match_fixed_scale + 0.5F);
            static_cast<void>(cw_u > 0U ? metal::atomic_fetch_add_explicit(&h_weight[base + h_bin], cw_u, metal::memory_order_relaxed) : 0U);
            static_cast<void>(cc_u > 0U ? metal::atomic_fetch_add_explicit(&h_chroma[base + h_bin], cc_u, metal::memory_order_relaxed) : 0U);
            const float gate = float(valid);
            const float low_gate = metal::fast::exp(-(chroma / 0.085F) * (chroma / 0.085F));
            deposit(0U, gate * float4(l, l * l, chroma, 1.0F));
            deposit(1U, gate * float4(ab, 0.0F, 0.0F));
            each(0U, match_zones, 1U, [&](const uint z) {
                const float w = gate * zone_weight(l, z);
                deposit(2U + 3U * z, w * float4(ab, 1.0F, l));
                deposit(3U + 3U * z, w * float4(ab.x * ab.x, ab.x * ab.y, ab.y * ab.y, 0.0F));
                deposit(4U + 3U * z, w * low_gate * float4(ab, 1.0F, 0.0F));
            });
        });
    };
    measure(source, 0U);
    measure(reference, 1U);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto sum_of = [&](const uint side, const uint slot) __attribute__((always_inline)) {
        const auto channel = [&](const uint at) __attribute__((always_inline)) { return metal::atomic_load_explicit(&moments[(side * match_moments + slot) * 4U + at], metal::memory_order_relaxed); };
        return float4(channel(0U), channel(1U), channel(2U), channel(3U));
    };
    const auto count_of = [&](const uint side) __attribute__((always_inline)) { return metal::max(sum_of(side, 0U).w, 1.0F); };
    const auto global_row = [&](const uint row) -> float4 {
        const auto measured = [&] {
            const float4 sums = sum_of(row, 0U);
            const float mean = sums.x / count_of(row);
            return float4(mean, metal::sqrt(metal::max(sums.y / count_of(row) - mean * mean, 0.0F)), sums.z / count_of(row), sums.w);
        };
        const auto mean_ab = [&](const uint side) __attribute__((always_inline)) { return sum_of(side, 1U).xy / count_of(side); };
        return row < 2U ? measured() : float4(mean_ab(0U), mean_ab(1U));
    };
    const auto zone_row = [&](const uint row) -> float4 {
        const uint side = row / match_zone_columns;
        const uint zone = row % match_zone_columns / 3U;
        const float4 weighted = sum_of(side, 2U + 3U * zone);
        const float w = metal::max(weighted.z, 1e-6F);
        const float2 mean_ab = weighted.xy / w;
        const auto spread = [&] {
            const float4 squares = sum_of(side, 3U + 3U * zone) / w;
            return float4(metal::max(squares.x - mean_ab.x * mean_ab.x, 0.0F), squares.y - mean_ab.x * mean_ab.y, metal::max(squares.z - mean_ab.y * mean_ab.y, 0.0F), 0.0F);
        };
        const auto neutral = [&] {
            const float4 gated = sum_of(side, 4U + 3U * zone);
            return float4(gated.xy / metal::max(gated.z, 1e-6F), gated.z / count_of(side), 0.0F);
        };
        return row % 3U == 0U ? float4(mean_ab, weighted.z / count_of(side), weighted.w / w) : row % 3U == 1U ? spread() : neutral();
    };
    each(index, match_bins, width, [&](const uint bin) {
        const float2 totals(count_of(0U), count_of(1U));
        const auto histogram = [&](threadgroup metal::atomic_uint* const bins, const uint side)
                                   __attribute__((always_inline)) { return float(metal::atomic_load_explicit(&bins[side * match_bins + bin], metal::memory_order_relaxed)); };
        output.write(float4(histogram(l_hist, 0U) / totals.x, histogram(l_hist, 1U) / totals.y, sum_of(0U, 0U).w, sum_of(1U, 0U).w), uint2(bin, 0U));
        output.write(
            float4(histogram(h_weight, 0U) / totals.x, histogram(h_chroma, 0U) / totals.x, histogram(h_weight, 1U) / totals.y, histogram(h_chroma, 1U) / totals.y) / match_fixed_scale, uint2(bin, 1U));
        output.write(bin < 2U * match_zone_columns ? zone_row(bin) : float4(0.0F), uint2(bin, 2U));
        output.write(bin < 3U ? global_row(bin) : float4(0.0F), uint2(bin, 3U));
    });
}

[[kernel, max_total_threads_per_threadgroup(256)]] void match_solve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> stats [[texture(1)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint width [[threads_per_threadgroup]]) {
    threadgroup float2 cdf[match_bins];
    threadgroup float bounded_tone[match_bins];
    threadgroup float4 hue_histogram[match_bins];
    threadgroup float3 hue_kernel[match_bins];
    threadgroup float overlap_bins[match_bins];
    threadgroup float2 hue_parameters[match_bins];
    threadgroup float2 zone_delta[match_zones];
    threadgroup float3 zone_mat[match_zones];
    threadgroup float2 damping;
    const bool valid = stats.read(uint2(0U, 3U)).w >= 1.0F && stats.read(uint2(1U, 3U)).w >= 1.0F;
    each(index, match_bins, width, [&](const uint bin) {
        const float4 h = stats.read(uint2(bin, 1U));
        hue_histogram[bin] = float4(h.xyz, safe_div(h.w, h.z));
        const float angle = wrap_pi(float(bin) * (math_tau / float(match_bins)));
        const float radius = angle / 0.38F;
        hue_kernel[bin] = metal::fast::exp(-0.5F * radius * radius) * float3(metal::sin(angle), metal::cos(angle), 1.0F);
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(index, match_bins, width, [&](const uint bin) {
        const float3 blend = smoothed<6>(9.0F, [&](const int d) { return float3(hue_histogram[circular(bin, d)].xz, 1.0F); });
        overlap_bins[bin] = metal::sqrt(metal::max(blend.x * blend.y, 0.0F)) / blend.z;
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(0U, uint(index == 0U), 1U, [&](const uint) {
        constexpr float floor_mass = 0.08F / float(match_bins);
        const float2 totals = fold(0U, match_bins, 1U, float2(0.0F), [&](const uint bin, const float2 acc) { return cdf[bin] = acc + stats.read(uint2(bin, 0U)).xy + floor_mass; });
        each(0U, match_bins, 1U, [&](const uint bin) { cdf[bin] = safe_div(cdf[bin], totals, float2(float(bin + 1U) / float(match_bins))); });
        const auto divergence = [&](const float probability) __attribute__((always_inline)) { return metal::abs(inv_cdf<0U>(cdf, probability) - inv_cdf<1U>(cdf, probability)); };
        const float l_div = divergence(0.50F) + 0.5F * (divergence(0.05F) + divergence(0.95F));
        const float tone_damp = valid ? 1.0F / (1.0F + 2.0F * l_div * l_div) : 0.0F;
        const float2 hue_totals = summed(match_bins, [&](const uint bin) { return hue_histogram[bin].xz; });
        const bool chromatic = metal::all(hue_totals > 0.015F);
        const float overlap = chromatic ? summed(match_bins, [&](const uint bin) { return overlap_bins[bin]; }) / metal::sqrt(hue_totals.x * hue_totals.y) : 0.25F;
        damping = float2(tone_damp, valid ? metal::mix(0.50F, 1.0F, smootherstep(0.18F, 0.72F, overlap)) : 0.0F);
        const auto target_tone = [&](const uint bin) {
            const float l = float(bin) / float(match_bins - 1U);
            const float mapped = valid ? inv_cdf<1U>(cdf, cdf[bin].x) : l;
            const float black_fade = smootherstep(0.0F, 0.18F, l);
            const float white_fade = 1.0F - smootherstep(0.84F, 1.0F, l);
            const float raw_delta = mapped - l;
            const float black_cap = 0.055F * smootherstep(0.0F, 0.24F, l);
            const float limited = l < 0.24F && raw_delta > black_cap ? black_cap : raw_delta;
            const float anchor = metal::mix(0.28F, 1.0F, black_fade * white_fade);
            return metal::saturate(l + limited * tone_damp * anchor);
        };
        constexpr float step_unit = 1.0F / float(match_bins - 1U);
        bounded_tone[0] = 0.0F;
        const float span = fold(1U, match_bins, 1U, float2(0.0F), [&](const uint bin, const float2 held) {
            const float target = bin + 1U == match_bins ? 1.0F : target_tone(bin);
            const float bounded = held.y + metal::clamp(target - held.x, 0.62F * step_unit, 1.60F * step_unit);
            bounded_tone[bin] = bounded;
            return float2(target, bounded);
        }).y;
        each(0U, match_bins, 1U, [&](const uint bin) { bounded_tone[bin] = safe_div(bounded_tone[bin], span, float(bin) * step_unit); });
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const float tone_damp = damping.x;
    const float color_damp = damping.y;
    each(index, match_zones, width, [&](const uint z) {
        const auto zone = [&](const uint side, const uint part) __attribute__((always_inline)) { return stats.read(uint2(match_zone_columns * side + 3U * z + part, 2U)); };
        const float support = smootherstep(0.015F, 0.075F, zone(0U, 0U).z) * smootherstep(0.015F, 0.075F, zone(1U, 0U).z);
        const float2 raw_shift = 0.70F * (zone(1U, 2U).xy - zone(0U, 2U).xy) + 0.30F * (zone(1U, 0U).xy - zone(0U, 0U).xy);
        zone_delta[z] = soft_cap_2d(raw_shift, 0.065F * color_damp) * support;
        const float3 mk = valid ? monge_kantorovich_2d(zone(0U, 1U).xyz, zone(1U, 1U).xyz) : float3(1.0F, 0.0F, 1.0F);
        zone_mat[z] = metal::mix(float3(1.0F, 0.0F, 1.0F), mk, 0.80F * color_damp * support);
    });
    each(index, match_bins, width, [&](const uint bin) {
        const float4 rotation = summed(match_bins, [&](const uint j) {
            const float3 basis = hue_kernel[circular(j, -int(bin))];
            const float2 reference = hue_histogram[j].zw;
            return reference.x * float4(basis, basis.z * reference.y);
        });
        const float support = smootherstep(0.002F, 0.025F, rotation.z);
        const float raw_shift = rotation.z > 1e-6F ? metal::precise::atan2(rotation.x, metal::max(rotation.y, 1e-6F)) : 0.0F;
        const float max_rot = 0.20F * color_damp * support;
        const float abs_shift = metal::abs(raw_shift);
        const float hue_shift = valid ? metal::copysign(max_rot > 0.0F ? max_rot * abs_shift / (max_rot + abs_shift) : 0.0F, raw_shift) : 0.0F;
        const float2 source = hue_histogram[bin].xy;
        const float src_c = safe_div(source.y, source.x, 0.04F);
        const float ref_c = safe_div(rotation.w, rotation.z, src_c);
        const float ratio = metal::clamp(safe_div(ref_c, metal::max(src_c, 0.025F), 1.0F), 0.72F, 1.32F);
        hue_parameters[bin] = float2(hue_shift, valid ? metal::mix(1.0F, ratio, 0.55F * color_damp * support) : 1.0F);
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(index, match_bins, width, [&](const uint bin) {
        const float l = float(bin) / float(match_bins - 1U);
        const float3 shift = summed(match_zones, [&](const uint z) { return zone_weight(l, z) * float3(zone_delta[z], 1.0F); });
        const float3 mat = summed(match_zones, [&](const uint z) { return zone_weight(l, z) * zone_mat[z]; }) / shift.z;
        const float2 d_ab = safe_div(shift.xy, shift.zz) * metal::fast::powr(metal::max(metal::sinpi(l), 0.0F), 0.65F);
        const float3 hue = smoothed<8>(14.0F, [&](const int d) { return float3(hue_parameters[circular(bin, d)], 1.0F); });
        const auto tone = [&] {
            const float2 blend = smoothed<4>(3.24F, [&](const int d) { return float2(bounded_tone[metal::clamp(int(bin) + d, 0, int(match_bins) - 1)], 1.0F); });
            return blend.x / blend.y;
        };
        output.write(float4(bin == 0U ? 0.0F : bin == match_bins - 1U ? 1.0F : tone(), d_ab, tone_damp), uint2(bin, 0U));
        output.write(float4(mat, color_damp), uint2(bin, 1U));
        output.write(float4(hue.xy / hue.z, 0.0F, 0.0F), uint2(bin, 2U));
    });
}

[[kernel]] void match_apply(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float> model [[texture(2)]],
    constant Match_apply& settings [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 at = grid_position(origin);
    const float4 texel = source.read(at);
    const float4 straight = unpremultiply_translucent(texel);
    const auto matched = [&] {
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
        const float hue_angle = chroma > 0.0F ? metal::precise::atan2(ab.y, ab.x) : 0.0F;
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
        return premultiply_translucent(float4(mapped + negative_part, texel.a));
    };
    const bool active = settings.strength > 0.0F && (settings.tone > 0.0F || settings.color > 0.0F) && straight.a > 0.0F && present(straight);
    output.write(active ? matched() : texel, at);
}
