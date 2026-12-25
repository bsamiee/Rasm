#include <metal_stdlib>

#include "graphics/imaging/finish/matching.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/color.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr constant uint match_bins = 64U;
constexpr constant float tone_step = 1.0F / float(match_bins - 1U);
constexpr constant uint match_zones = 5U;
constexpr constant uint zone_stride = 3U;
constexpr constant uint match_zone_columns = zone_stride * match_zones;
constexpr constant float match_fixed_scale = 0x1p16F;
constexpr constant uint match_sample_budget = 1U << 14U;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STATISTICS]

inline auto zone_weight(const float lightness, const uint zone) -> float {
    constexpr float interval = 0.18F;
    const float center = 0.5F + interval * float(int(zone) - int(match_zones / 2U));
    const float distance = lightness - center;
    return gaussian_weight(distance * distance, 0.16F);
}

inline auto circular(const uint bin, const int offset) -> uint { return uint(int(bin) + offset + int(match_bins)) % match_bins; }

inline auto inv_cdf(const threadgroup float2* const cdf, const uint side, const float probability) -> float {
    const uint hi = partition_point(1U, match_bins - 1U, [&](const uint bin) { return cdf[bin][side] < probability; });
    const float low = cdf[hi - 1U][side];
    return (float(hi - 1U) + metal::saturate(safe_div(probability - low, cdf[hi][side] - low))) * tone_step;
}

inline auto monge_kantorovich_2d(const float3 source, const float3 reference) -> float3 {
    constexpr float3 ridge(0.0014F, 0.0F, 0.0014F);
    const auto covariance = [&](const float3 moments) {
        const float cross = metal::sqrt(moments.x * moments.z);
        return float3(moments.x, metal::clamp(moments.y, -cross, cross), moments.z) + ridge;
    };
    const float3 a = covariance(source);
    const float3 b = covariance(reference);
    const auto determinant = [](const float3 m) { return metal::fma(m.x, m.z, -m.y * m.y); };
    const float det = determinant(a);
    const float root = metal::sqrt(det * determinant(b));
    const float trace = metal::dot(a.xy, b.xy) + metal::dot(a.yz, b.yz);
    const float3 m = (b + (root / det) * float3(a.z, -a.y, a.x)) / metal::sqrt(trace + 2.0F * root);
    const float half_diff = 0.5F * (m.x - m.z);
    const float radius = metal::length(float2(half_diff, m.y));
    const auto [high, low] = metal::clamp(0.5F * (m.x + m.z) + float2(radius, -radius), 0.58F, 1.42F);
    return float3(0.5F, 0.0F, 0.5F) * (high + low) + float3(half_diff, m.y, -half_diff) * safe_div(0.5F * (high - low), radius);
}

template <typename Term>
[[gnu::always_inline]] inline auto summed(const uint count, const Term term) {
    return fold(1U, count, 1U, term(0U), [&](const uint index, const auto held) { return held + term(index); });
}

template <int Radius, typename Term>
[[gnu::always_inline]] inline auto smoothed(const float sigma, const Term term) {
    return summed(uint(2 * Radius + 1), [&](const uint tap) {
        const int d = int(tap) - Radius;
        return gaussian_weight(float(d * d), sigma) * term(d);
    });
}

// --- [COLOR]

inline auto exposure_separated(const float3 rgb) -> float4 {
    const float3 positive = metal::max(rgb, 0.0F);
    const float gain = metal::max(metal::max3(positive.r, positive.g, positive.b), 1.0F);
    return float4(positive / gain, gain);
}

inline auto oklab_gamut_clip(const float3 lab) -> float3 {
    const auto inside = [](const float3 color) { return metal::all(color >= 0.0F && color <= 1.0F); };
    const float3 raw = oklab_to_rgb(lab);
    const auto clipped = [&] {
        const auto at = [&](const float amount) { return oklab_to_rgb(float3(metal::saturate(lab.x), lab.yz * amount)); };
        const float2 span = fold(0U, 6U, 1U, float2(0.0F, 1.0F), [&](const uint, const float2 range) {
            const float mid = 0.5F * (range.x + range.y);
            return inside(at(mid)) ? float2(mid, range.y) : float2(range.x, mid);
        });
        const float3 lower = at(span.x);
        const float3 slope = at(span.y) - lower;
        const float3 headroom = metal::select(lower, 1.0F - lower, slope > 0.0F);
        const float3 boundary = metal::saturate(safe_div(headroom, metal::abs(slope), float3(1.0F)));
        return metal::saturate(metal::fma(slope, float3(metal::min3(boundary.r, boundary.g, boundary.b)), lower));
    };
    return inside(raw) ? raw : clipped();
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(256)]] void match_statistics(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> reference [[texture(2)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint width [[threads_per_threadgroup]]) {
    constexpr uint moments_per_side = 2U + match_zone_columns;
    threadgroup metal::atomic_uint histograms[2U * match_bins * 3U];
    threadgroup metal::atomic_float moments[2U * moments_per_side * 4U];
    const auto moment = [&](const uint side, const uint slot) { return moments + (side * moments_per_side + slot) * 4U; };
    const auto histogram = [&](const uint side, const uint bin) { return histograms + (side * match_bins + bin) * 3U; };
    const auto clear = [&](threadgroup auto& values, const auto zero) {
        each(index, uint(sizeof(values) / sizeof(values[0])), width, [&](const uint slot) { metal::atomic_store_explicit(&values[slot], zero, metal::memory_order_relaxed); });
    };
    clear(histograms, 0U);
    clear(moments, 0.0F);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto measure = [&](const metal::texture2d<float, metal::access::read> image, const uint side) __attribute__((always_inline)) {
        const uint2 extent = texture_extent(image);
        const uint texels = extent.x * extent.y;
        const uint count = metal::min(texels, match_sample_budget);
        const auto fixed = [](const float weight) { return uint(weight * match_fixed_scale + 0.5F); };
        const auto tally = [&](const float at, const uint channel, const uint mass) {
            const int base = int(metal::floor(at));
            const uint right = uint(float(mass) * metal::fract(at) + 0.5F);
            const auto deposit_bin = [&](const int offset, const uint weight) {
                const int candidate = base + offset;
                const uint bin = channel == 0U ? uint(metal::clamp(candidate, 0, int(match_bins) - 1)) : circular(0U, candidate);
                return weight > 0U ? metal::atomic_fetch_add_explicit(histogram(side, bin) + channel, weight, metal::memory_order_relaxed) : 0U;
            };
            static_cast<void>(deposit_bin(0, mass - right));
            static_cast<void>(deposit_bin(1, right));
        };
        const auto deposit = [&](const uint slot, const float4 value) __attribute__((always_inline)) {
            const float4 lanes = metal::simd_sum(value);
            each(0U, 4U * uint(metal::simd_is_first()), 1U, [&](const uint channel) { metal::atomic_fetch_add_explicit(moment(side, slot) + channel, lanes[channel], metal::memory_order_relaxed); });
        };
        each(0U, (count + width - 1U) / width, 1U, [&](const uint row) {
            const uint sample = row * width + index;
            const auto pixel_at = [&] { return count == texels ? uint2(sample % extent.x, sample / extent.x) : metal::min(uint2(r2_sample(sample) * float2(extent)), extent - 1U); };
            const float4 texel = sample < count ? image.read(pixel_at()) : float4(0.0F);
            const float4 straight = unpremultiply_translucent(texel);
            const uint mass = present(straight) ? fixed(metal::saturate(straight.a)) : 0U;
            const float gate = float(mass) / match_fixed_scale;
            const float3 lab = mass > 0U ? rgb_to_oklab(exposure_separated(straight.rgb).rgb) : float3(0.0F);
            const float3 polar = polar_lab(lab, 0.0F);
            const float l = metal::saturate(polar.x);
            const float2 ab = lab.yz;
            const float hue = metal::fract(polar.z / math_tau) * float(match_bins) - 0.5F;
            const float cw = gate * smootherstep(0.015F, 0.055F, polar.y);
            tally(l / tone_step, 0U, mass);
            tally(hue, 1U, fixed(cw));
            tally(hue, 2U, fixed(cw * metal::min(polar.y, 0.5F)));
            const float low_gate = gaussian_weight(metal::length_squared(ab), 0.085F * M_SQRT1_2_F);
            deposit(0U, gate * float4(l, l * l, polar.y, 1.0F));
            deposit(1U, gate * float4(ab, 0.0F, 0.0F));
            each(0U, match_zones, 1U, [&](const uint z) {
                const float w = gate * zone_weight(l, z);
                const uint slot = 2U + zone_stride * z;
                deposit(slot, w * float4(ab, 1.0F, l));
                deposit(slot + 1U, w * float4(ab.xxy * ab.xyy, 0.0F));
                deposit(slot + 2U, w * low_gate * float4(ab, 1.0F, 0.0F));
            });
        });
    };
    measure(source, 0U);
    measure(reference, 1U);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto read = [](threadgroup auto* const values, const auto... channel) {
        return metal::vec<float, sizeof...(channel)>(float(metal::atomic_load_explicit(values + channel, metal::memory_order_relaxed))...);
    };
    const auto sum_of = [&](const uint side, const uint slot) { return read(moment(side, slot), 0U, 1U, 2U, 3U); };
    each(index, match_bins, width, [&](const uint bin) {
        const auto count = [&](const uint side) { return metal::atomic_load_explicit(moment(side, 0U) + 3U, metal::memory_order_relaxed); };
        const float2 mass(count(0U), count(1U));
        const float2 totals = metal::max(mass, 1.0F / match_fixed_scale);
        const auto global_row = [&]() -> float4 {
            const auto measured = [&] {
                const float4 sums = sum_of(bin, 0U);
                const float3 mean = sums.xyz / totals[bin];
                return float4(mean.x, metal::sqrt(metal::max(metal::fma(-mean.x, mean.x, mean.y), 0.0F)), mean.z, sums.w);
            };
            const auto mean_ab = [&](const uint side) __attribute__((always_inline)) { return read(moment(side, 1U), 0U, 1U) / totals[side]; };
            return bin < 2U ? measured() : float4(mean_ab(0U), mean_ab(1U));
        };
        const auto zone_row = [&]() -> float4 {
            const uint side = bin / match_zone_columns;
            const uint part = bin % zone_stride;
            const uint slot = 2U + bin % match_zone_columns - part;
            const float4 weighted = sum_of(side, slot);
            const float w = metal::max(weighted.z, 1e-6F);
            const float2 mean_ab = weighted.xy / w;
            const auto spread = [&] {
                const float4 squares = sum_of(side, slot + 1U) / w;
                const float3 centered = metal::fma(-mean_ab.xxy, mean_ab.xyy, squares.xyz);
                return float4(metal::max(centered.x, 0.0F), centered.y, metal::max(centered.z, 0.0F), 0.0F);
            };
            const auto neutral = [&] {
                const float4 gated = sum_of(side, slot + 2U);
                return float4(gated.xy / metal::max(gated.z, 1e-6F), gated.z / totals[side], 0.0F);
            };
            return part == 0U ? float4(mean_ab, weighted.z / totals[side], weighted.w / w) : part == 1U ? spread() : neutral();
        };
        const auto distribution = [&](const uint side) { return read(histogram(side, bin), 0U, 1U, 2U) / (totals[side] * match_fixed_scale); };
        const float3 from = distribution(0U);
        const float3 to = distribution(1U);
        output.write(float4(from.x, to.x, mass), uint2(bin, 0U));
        output.write(float4(from.yz, to.yz), uint2(bin, 1U));
        output.write(bin < 2U * match_zone_columns ? zone_row() : float4(0.0F), uint2(bin, 2U));
        output.write(bin < 3U ? global_row() : float4(0.0F), uint2(bin, 3U));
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
    threadgroup metal::float2x4 hue_response[match_bins];
    threadgroup metal::float2x3 zones[match_zones];
    threadgroup float2 damping;
    const bool valid = metal::all(stats.read(uint2(0U, 0U)).zw >= 1.0F / match_fixed_scale);
    each(index, match_bins, width, [&](const uint bin) {
        hue_histogram[bin] = stats.read(uint2(bin, 1U));
        const float step = math_tau / float(match_bins);
        const float angle = float(int(circular(bin, int(match_bins / 2U))) - int(match_bins / 2U)) * step;
        const float bandwidth = metal::length(float2(0.38F, metal::sqrt(14.0F) * step));
        hue_kernel[bin] = gaussian_weight(angle * angle, bandwidth) * float3(bearing(angle), 1.0F);
    });
    each(index, 1U, width, [&](const uint) {
        constexpr float floor_mass = 0.08F / float(match_bins);
        const float2 totals = fold(0U, match_bins, 1U, float2(0.0F), [&](const uint bin, const float2 acc) {
            const float2 mass = stats.read(uint2(bin, 0U)).xy + floor_mass;
            cdf[bin] = acc + 0.5F * mass;
            return acc + mass;
        });
        each(0U, match_bins, 1U, [&](const uint bin) { cdf[bin] /= totals; });
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(index, match_bins, width, [&](const uint bin) {
        hue_response[bin] = summed(match_bins, [&](const uint j) {
            const float4 basis = hue_kernel[circular(j, -int(bin))].xyzz;
            const float4 hues = hue_histogram[j];
            return metal::float2x4(hues.xxxy * basis, hues.zzzw * basis);
        });
        bounded_tone[bin] = inv_cdf(cdf, 1U, cdf[bin].x);
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(index, 1U, width, [&](const uint) {
        const auto divergence = [&](const float probability) { return metal::abs(inv_cdf(cdf, 0U, probability) - inv_cdf(cdf, 1U, probability)); };
        const float l_div = divergence(0.50F) + 0.5F * (divergence(0.05F) + divergence(0.95F));
        const float4 hues = summed(match_bins, [&](const uint bin) {
            const auto response = hue_response[bin];
            return float4(hue_histogram[bin].xz, metal::sqrt(metal::max(response[0].z * response[1].z, 0.0F)), hue_kernel[bin].z);
        });
        const float overlap = metal::all(hues.xy > 0.015F) ? hues.z / (hues.w * metal::sqrt(hues.x * hues.y)) : 0.25F;
        damping = float(valid) * float2(1.0F / (1.0F + 2.0F * l_div * l_div), metal::mix(0.50F, 1.0F, smootherstep(0.18F, 0.72F, overlap)));
        const auto target_tone = [&](const uint bin) {
            const float l = float(bin) * tone_step;
            const float middle = smootherstep(0.0F, 0.18F, l) * (1.0F - smootherstep(0.84F, 1.0F, l));
            const float cap = metal::mix(0.055F * smootherstep(0.0F, 0.24F, l), 1.0F, smootherstep(0.24F, 0.32F, l));
            return metal::saturate(l + metal::min(bounded_tone[bin] - l, cap) * damping.x * metal::mix(0.28F, 1.0F, middle));
        };
        bounded_tone[0] = 0.0F;
        const float span = fold(1U, match_bins, 1U, float2(0.0F), [&](const uint bin, const float2 held) {
            const float target = bin + 1U == match_bins ? 1.0F : target_tone(bin);
            const float bounded = held.y + metal::clamp(target - held.x, 0.62F * tone_step, 1.60F * tone_step);
            bounded_tone[bin] = bounded;
            return float2(target, bounded);
        }).y;
        each(0U, match_bins, 1U, [&](const uint bin) { bounded_tone[bin] = bounded_tone[bin] / span - float(bin) * tone_step; });
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(index, match_zones, width, [&](const uint z) {
        const auto zone = [&](const uint side, const uint part) { return stats.read(uint2(match_zone_columns * side + zone_stride * z + part, 2U)).xyz; };
        const float3 source = zone(0U, 0U);
        const float3 reference = zone(1U, 0U);
        const float support = smootherstep(0.015F, 0.075F, source.z) * smootherstep(0.015F, 0.075F, reference.z);
        const float3 source_neutral = zone(0U, 2U);
        const float3 reference_neutral = zone(1U, 2U);
        const float2 neutral = safe_div(float2(source_neutral.z, reference_neutral.z), float2(source.z, reference.z));
        const float neutral_support = metal::saturate(metal::min(neutral.x, neutral.y));
        const float2 shift = metal::mix(reference.xy - source.xy, reference_neutral.xy - source_neutral.xy, 0.70F * neutral_support);
        const float cap = 0.065F * damping.y;
        const float2 delta = shift * safe_div(cap, cap + metal::length(shift)) * support;
        constexpr float3 identity(1.0F, 0.0F, 1.0F);
        const float3 matrix = metal::mix(identity, monge_kantorovich_2d(zone(0U, 1U), zone(1U, 1U)), 0.80F * damping.y * support);
        zones[z] = metal::float2x3(float3(delta, 1.0F), matrix);
    });
    each(index, match_bins, width, [&](const uint bin) {
        const auto response = hue_response[bin];
        const float4 from = response[0];
        const float4 to = response[1];
        const float2 amplitude(metal::length(from.xy), metal::length(to.xy));
        const float2 concentration = metal::saturate(safe_div(amplitude, float2(from.z, to.z)));
        const float weight = damping.y * metal::min(concentration.x, concentration.y) * smootherstep(0.002F, 0.025F, metal::min(from.z, to.z));
        const float2 turn(metal::dot(from.xy, to.xy), metal::determinant(metal::float2x2(from.xy, to.xy)));
        const float alignment = safe_div(turn.x, amplitude.x * amplitude.y, 1.0F);
        const float angle = metal::saturate(metal::fma(0.5F, alignment, 0.5F)) * metal::precise::atan2(turn.y, metal::select(turn.x, 1.0F, metal::all(turn == 0.0F)));
        const float cap = 0.20F * weight;
        const float2 chroma = metal::max(safe_div(float2(from.w, to.w), float2(from.z, to.z), float2(0.04F)), 0.025F);
        const float ratio = metal::clamp(chroma.y / chroma.x, 0.72F, 1.32F);
        output.write(float4(cap * safe_div(angle, cap + metal::abs(angle)), metal::mix(1.0F, ratio, 0.55F * weight), 0.0F, 0.0F), uint2(bin, 2U));
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(index, match_bins, width, [&](const uint bin) {
        const float l = float(bin) * tone_step;
        const auto filtered = summed(match_zones, [&](const uint z) { return zone_weight(l, z) * zones[z]; });
        const float3 shift = filtered[0];
        const float3 mat = filtered[1] / shift.z;
        const float2 d_ab = safe_div(shift.xy, shift.zz) * metal::fast::powr(metal::max(metal::sinpi(l), 0.0F), 0.65F);
        const float2 tone = smoothed<4>(1.8F, [&](const int d) {
            const int neighbor = metal::clamp(int(bin) + d, 0, int(match_bins) - 1);
            return float2(bounded_tone[neighbor], 1.0F);
        });
        const float mapped = metal::select(metal::saturate(l + tone.x / tone.y), l, bin == 0U || bin + 1U == match_bins);
        output.write(float4(mapped, d_ab, damping.x), uint2(bin, 0U));
        output.write(float4(mat, damping.y), uint2(bin, 1U));
    });
}

inline auto match_applied(const float4 texel, const metal::texture2d<float> model, const Match_apply settings, const float2 mix) -> float4 {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float4 straight = unpremultiply_translucent(texel);
    const auto matched = [&] {
        const float4 separated = exposure_separated(straight.rgb);
        const float3 lab = rgb_to_oklab(separated.rgb);
        const float l = metal::saturate(lab.x);
        const float2 ab = lab.yz;
        const float lx = l * float(match_bins - 1U) + 0.5F;
        const float4 tone = model.sample(linear, float2(lx, 0.5F));
        const float4 color = mix.y > 0.0F ? model.sample(linear, float2(lx, 1.5F)) : float4(0.0F);
        const auto adjusted = [&] {
            const float3 polar = polar_lab(lab, match_skin_hue);
            const float chroma = polar.y;
            const float at_hue = metal::fract((polar.z + match_skin_hue) / math_tau) * float(match_bins) - 0.5F;
            const uint h0 = circular(0U, int(metal::floor(at_hue)));
            const float2 h = metal::mix(model.read(uint2(h0, 2U)).xy, model.read(uint2(circular(h0, 1), 2U)).xy, metal::fract(at_hue));
            const auto [kept, skin] = match_freedom(settings, l, polar);
            const float weight = mix.y * kept;
            const metal::float2x2 matrix(color.xy, color.yz);
            const float gate = smootherstep(0.012F, 0.045F, chroma);
            const float2 target = rotation(h.x * gate) * (matrix * ab * metal::mix(1.0F, h.y, gate)) + tone.yz;
            const float2 mixed = metal::mix(ab, target, weight);
            const float amplitude = metal::length(mixed);
            const float protected_chroma = metal::mix(amplitude, metal::max(amplitude, 0.84F * chroma), skin);
            return mixed * safe_div(protected_chroma, amplitude, 1.0F);
        };
        const float lightness = tone.w > 0.0F ? metal::mix(l, tone.x, mix.x) : l;
        const float3 result(lightness, color.w > 0.0F ? adjusted() : ab);
        const auto mapped = [&] { return oklab_gamut_clip(result) * separated.a + metal::min(straight.rgb, 0.0F); };
        return metal::any(result != float3(l, ab)) ? premultiply_translucent(float4(mapped(), texel.a)) : texel;
    };
    return metal::any(mix > 0.0F) && straight.a > 0.0F && present(straight) ? matched() : texel;
}

[[kernel]] void match_apply(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float> model [[texture(2)]],
    constant Match_apply& settings [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 at = grid_position(origin);
    output.write(match_applied(source.read(at), model, settings, match_strength(settings)), at);
}

[[kernel]] void match_apply_protected(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float> model [[texture(2)]],
    metal::texture2d<float, metal::access::read> protection [[texture(3)]],
    constant Match_apply& settings [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 at = grid_position(origin);
    output.write(match_applied(source.read(at), model, settings, match_strength(settings) * (1.0F - metal::saturate(protection.read(at).r))), at);
}
