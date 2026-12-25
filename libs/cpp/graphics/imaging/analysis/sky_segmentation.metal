#include <metal_stdlib>

#include "graphics/imaging/analysis/sky_segmentation.h"
#include "graphics/shading/color.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/sampling.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant int coarse_stride = sky_coarse_stride;
constexpr constant uint profile_samples = 4U;
constexpr constant uint profile_bins = 64U;
constexpr constant uint profile_fits = 2U;
constexpr constant uint sky_modes = 2U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Ring {
    int radius;
    float weight;
};

struct Pixel_region {
    int2 first;
    int2 end;
};

constexpr constant uint ring_count = 5U;
constexpr constant uint certain_rings = 2U;
constexpr constant uint furthest_ring = 16U;
constexpr constant Ring sky_rings[ring_count] = {{1, 1.4F}, {2, 1.0F}, {5, 0.50F}, {10, 0.20F}, {int(furthest_ring), 0.07F}};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REGIONS]

inline auto coarse_bounds(const int2 cell, const int2 extent, const int halo = 0) -> Pixel_region {
    const int2 start = cell * coarse_stride;
    return {metal::max(start - halo, int2(0)), metal::min(start + coarse_stride + halo, extent)};
}

inline auto neighborhood(const metal::texture2d<float, metal::access::read> mask, const int2 at, const float4 center) -> metal::array<float4, 9> {
    const auto [nw, n] = clamped_pair<2, 1>(mask, at, int2(-1, -1));
    const auto [ne, e] = clamped_pair<1, 2>(mask, at, int2(1, -1));
    const auto [s, se] = clamped_pair<2, 1>(mask, at, int2(0, 1));
    const auto [w, sw] = clamped_pair<1, 2>(mask, at, int2(-1, 0));
    return {{nw, n, ne, w, center, e, sw, s, se}};
}

inline auto borders(const metal::array<float4, 9>& samples) -> bool {
    const float4 corners(samples[0].r, samples[2].r, samples[6].r, samples[8].r);
    const float4 sides(samples[1].r, samples[3].r, samples[5].r, samples[7].r);
    return metal::any(corners != samples[4].r) || metal::any(sides != samples[4].r);
}

// --- [ACCUMULATION]

template <typename Read, uint... Tap>
inline auto profile_sum(const Read read, metal::integer_sequence<uint, Tap...>) {
    const metal::array<float4, sizeof...(Tap)> samples{{read(Tap)...}};
    return [samples](const auto term) __attribute__((always_inline)) { return (... + term(samples[Tap])); };
}

inline auto add_sample(const float4 mean, const float3 light, const float weight) -> float4 {
    const float total = mean.w + weight;
    const float share = safe_div(weight, total);
    return float4(metal::fma(float3(share), light, (1.0F - share) * mean.rgb), total);
}

// --- [COLOR]

inline auto sky_color(const float4 texel) -> float3 {
    const float3 positive = metal::max(texel.rgb, 0.0F);
    const float peak = metal::max3(positive.r, positive.g, positive.b);
    const float alpha = metal::min(texel.a, 1.0F);
    return texel.a > 0.0F && present(texel) ? (peak > alpha ? (positive / peak) * (1.5F - 0.25F * alpha / (peak - 0.5F * alpha)) : positive / alpha) : float3(NAN);
}

inline auto sky_lab(const float4 texel) -> float3 {
    const float3 rgb = sky_color(texel);
    return present(rgb) ? rgb_to_oklab(rgb) : rgb;
}

inline auto local_gradient(const metal::texture2d<float, metal::access::read> frame, const int2 position, const float3 center, const int step) -> float {
    const int2 end = int2(texture_extent(frame)) - 1;
    const auto gradient = [&](const int2 axis) {
        const int2 low = metal::max(position - axis, int2(0));
        const int2 high = metal::min(position + axis, end);
        const float3 left = metal::any(low != position) ? sky_lab(frame.read(uint2(low))) : center;
        const float3 right = metal::any(high != position) ? sky_lab(frame.read(uint2(high))) : center;
        const bool2 available(present(left), present(right));
        const int2 span = (available.x ? position - low : int2(0)) + (available.y ? high - position : int2(0));
        const float3 distance = (available.y ? right : center) - (available.x ? left : center);
        const float3 change = distance * safe_div(float(2 * step), float(span.x + span.y));
        return metal::abs(change.x) + 2.0F * metal::length(change.yz);
    };
    return gradient(int2(step, 0)) + gradient(int2(0, step));
}

inline auto sky_distance_squared(const float3 lab, const float4 center_l, const float2 std_ab, const float vertical, const bool night) -> float {
    const float target_l = night ? center_l.x : center_l.x + 0.14F * metal::max(0.92F - center_l.x, 0.0F) * vertical;
    const float3 start(target_l, center_l.yz);
    const float3 offset = lab - start;
    const float dim = lab.z <= metal::min(center_l.z + 0.002F, -0.001F) ? metal::max(center_l.w, 0.042F) : center_l.w;
    const float day = offset.x >= 0.0F ? 1.85F * center_l.w : dim;
    const float sl = night ? (offset.x >= 0.0F && lab.z <= 0.004F && lab.x <= 0.36F ? 2.6F * center_l.w : center_l.w) : day;
    const float blue = night ? (lab.z > 0.004F ? 0.62F : offset.z < 0.0F ? 1.5F : 1.35F) : (center_l.z > 0.004F ? 1.0F : offset.z < 0.0F ? 1.55F : lab.z > 0.002F ? 0.65F : 1.15F);
    const float direct = metal::length_squared(safe_div(offset, float3(sl, std_ab.x, blue * std_ab.y)));
    const auto cloud_line = [&] {
        const float3 end = float3(1.0F, 0.0F, -0.002F);
        const float3 span = end - start;
        const float t = metal::saturate(safe_div(metal::dot(offset, span), metal::length_squared(span)));
        const float3 delta = lab - metal::mix(start, end, t);
        const float light = delta.x >= 0.0F ? metal::max(1.85F * center_l.w, 0.065F) : metal::max(center_l.w, 0.042F);
        const float yellow = lab.z > 0.004F ? 0.65F * std_ab.y : metal::max(std_ab.y, 0.022F);
        return metal::length_squared(safe_div(delta, float3(light, metal::max(std_ab.x, 0.018F), yellow)));
    };
    const bool allow_cloud = !night && center_l.z < -0.018F && (lab.z <= 0.004F || (lab.x >= 0.92F && lab.z <= 0.008F)) && lab.x >= target_l - 0.04F;
    return allow_cloud ? metal::min(direct, cloud_line()) : direct;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(sky_profile_threads, 1, 1)]] void sky_profile(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    constant Sky_profile& settings [[buffer(0)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    constexpr uint bins = profile_bins;
    threadgroup metal::atomic_uint histogram[bins];
    threadgroup ushort2 cumulative[bins];
    threadgroup metal::float2x4 scratch[sky_profile_threads];
    threadgroup metal::float2x4 merged;
    const uint2 extent = texture_extent(frame);
    const uint2 limit = extent - 1U;
    const float2 size = float2(extent);
    const int grad_step = int(metal::max(extent.y / 400U, 1U));
    constexpr uint threads = sky_profile_threads;
    constexpr uint samples = profile_samples;
    const auto sites = sample_sequence(uint2(0U), 0U, 0U, threads * samples);
    const auto site = [&](const uint s) { return sites(index * samples + s).square; };
    cumulative_histogram(histogram, cumulative, index, threads, wave, [&](const auto vote) {
        const auto counted = [&](const float2 uv, const ushort2 votes) {
            const float level = sky_lab(frame.read(metal::min(uint2(uv * size), limit))).x;
            return metal::isfinite(level) ? vote(uint(metal::saturate(level) * float(bins - 1U) + 0.5F), as_type<uint>(votes)) : 0U;
        };
        each(Steps<samples>(), [&](const uint s) { return counted(site(s), ushort2(1, 0)); });
        return each(Steps<samples / 2U>(), [&](const uint s) {
            const float2 uv = sites(index * (samples / 2U) + s, 1U).square;
            return counted(float2(uv.x, 0.55F + 0.45F * uv.y), ushort2(0, 1));
        });
    });
    const auto percentile = [&](const uint plane, const float share) {
        const auto read = [&](const uint at) { return uint(cumulative[at][plane]); };
        return read(bins - 1U) > 0U ? float(histogram_rank(bins, share, read)) / float(bins - 1U) : 0.0F;
    };
    const float frame_p95 = percentile(0U, 0.95F);
    const float bot_p90 = percentile(1U, 0.90F);
    const auto classified = [&](const uint tap) __attribute__((always_inline)) {
        const uint2 at = metal::min(uint2(site(tap) * float2(1.0F, settings.band) * size), limit);
        const float3 rgb = sky_color(frame.read(at));
        const float3 lab = present(rgb) ? rgb_to_oklab(rgb) : rgb;
        const bool foliage = rgb.g > 1.04F * metal::max(rgb.r, rgb.b) && lab.y < -0.022F;
        const float gradient = present(lab) && !foliage ? local_gradient(frame, int2(at), lab, grad_step) : NAN;
        const bool cool_day = lab.x >= 0.28F && lab.z <= -0.014F;
        const bool bright_overcast = lab.x >= metal::max(0.84F, frame_p95 - 0.035F) && lab.z <= 0.006F && lab.y <= 0.012F && (lab.x - bot_p90) >= 0.035F;
        const bool warm_sunset = metal::length(lab.yz) >= 0.045F && lab.y >= -0.015F && lab.z >= -0.015F && lab.x >= 0.32F && gradient < 0.055F;
        const bool cool_night = lab.x <= 0.30F && lab.z <= -0.002F && lab.y <= 0.025F && gradient < 0.045F;
        const bool dark_night = lab.x <= 0.14F && lab.z <= 0.003F && metal::abs(lab.y) <= 0.015F && gradient < 0.035F;
        return gradient < 0.085F ? float4(lab, cool_day || bright_overcast || warm_sunset ? 1.0F : -float(cool_night || dark_night)) : float4(0.0F);
    };
    const auto sum = profile_sum(classified, metal::make_integer_sequence<uint, samples>{});
    const auto zero = metal::float2x4(0.0F);
    const auto subtotal = [](const metal::float2x4 terms) { return metal::float2x4(metal::simd_sum(terms[0]), metal::simd_sum(terms[1])); };
    const auto combine = [](const metal::float2x4 left, const metal::float2x4 right) { return left + right; };
    const auto summed = [&](const auto term) __attribute__((always_inline)) { return group_reduced(sum(term), zero, scratch, merged, wave, waves, subtotal, combine); };
    const auto split = [](const float4 value, const bool first, const bool second) { return metal::float2x4(first ? value : float4(0.0F), second ? value : float4(0.0F)); };
    const metal::float2x4 by_sky = summed([&](const float4 sample) { return split(float4(sample.xyz, 1.0F), sample.w > 0.0F, sample.w < 0.0F); });
    const bool is_night = by_sky[1].w > by_sky[0].w && by_sky[1].w >= 40.0F;
    const auto kept = [&](const float4 sample) { return sample.w == (is_night ? -1.0F : 1.0F); };
    const float4 chosen_sum = is_night ? by_sky[1] : by_sky[0];
    const float total = metal::max(chosen_sum.w, 1.0F);
    const float3 mean_all = chosen_sum.xyz / total;
    const float presence = smootherstep(0.05F, 0.20F, chosen_sum.w / float(samples * threads));
    const auto spread = [](const float4 moment, const float3 maximum) { return metal::clamp(metal::sqrt(moment.xyz / metal::max(moment.w, 1.0F)), float3(0.024F, 0.012F, 0.014F), maximum); };
    const float3 scale = float3(1.0F, 2.0F, 2.0F);
    const auto moments = [&](const float3 c0, const float3 c1, const bool variance = false) __attribute__((always_inline)) {
        return summed([&](const float4 sample) {
            const float3 a = sample.xyz - c0;
            const float3 b = sample.xyz - c1;
            const bool first = metal::length_squared(a * scale) <= metal::length_squared(b * scale);
            const float3 delta = first ? a : b;
            return split(float4(variance ? delta * delta : sample.xyz, 1.0F), kept(sample) && first, kept(sample) && !first);
        });
    };
    const float3 std_all = spread(summed([&](const float4 sample) {
        const float3 delta = sample.xyz - mean_all;
        return split(float4(delta * delta, 1.0F), kept(sample), false);
    })[0],
        float3(0.14F, 0.055F, 0.065F));
    const auto center = [&](const float4 moment) __attribute__((always_inline)) { return moment.w > 0.0F ? moment.xyz / moment.w : mean_all; };
    const auto fitted = [&] {
        const float3 offset = std_all * float3(0.5F, 0.0F, 0.6F);
        return fold(Steps<profile_fits>(), moments(mean_all - offset, mean_all + offset), [&](const uint, const metal::float2x4 prior) { return moments(center(prior[0]), center(prior[1])); });
    };
    const metal::float2x4 third = is_night || chosen_sum.w == 0.0F ? zero : fitted();
    const float3 c0 = center(third[0]);
    const float3 c1 = center(third[1]);
    const bool bimodal = metal::length((c1 - c0) * scale) > 0.095F && metal::min(third[0].w, third[1].w) / total >= 0.10F;
    const metal::float2x4 variance = bimodal ? moments(c0, c1, true) : zero;
    each_share<sky_modes>(sky_modes, index, threads, [&](const uint mode) {
        const float3 mean = bimodal ? (mode == 0U ? c0 : c1) : mean_all;
        const float3 deviation = bimodal ? spread(variance[int(mode)], float3(0.11F, 0.045F, 0.055F)) : std_all;
        const float2 metadata = mode == 0U ? float2(presence, float(is_night)) : float2(float(bimodal), frame_p95);
        output.write(float4(mean, deviation.x), uint2(2U * mode, 0U));
        output.write(float4(deviation.yz, metadata), uint2(2U * mode + 1U, 0U));
    });
}

[[kernel]] void sky_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> profile [[texture(2)]]) {
    const uint2 position = grid_position();
    const auto [first, meta] = clamped_pair<2, 1>(profile, int2(0));
    const float presence = meta.z;
    const bool night = meta.w > 0.5F;
    const float3 rgb = sky_color(frame.read(position));
    const auto keyed = [&](const float4 p0, const float4 p0_meta) {
        const auto [p1, p1_meta] = clamped_pair<2, 1>(profile, int2(2, 0));
        const float3 lab = rgb_to_oklab(rgb);
        const float vertical = (float(position.y) + 0.5F) / float(frame.get_height());
        const auto distance_to = [&](const float4 mean, const float4 data) { return sky_distance_squared(lab, mean, data.xy, vertical, night); };
        const float d0 = distance_to(p0, p0_meta);
        const float distance = metal::sqrt(p1_meta.z > 0.5F && present(p1) && present(p1_meta) ? metal::min(d0, distance_to(p1, p1_meta)) : d0);
        const float foliage = smootherstep(1.03F, 1.16F, safe_div(rgb.g, metal::max(rgb.r, rgb.b))) * smootherstep(-0.010F, -0.032F, lab.y);
        return float4(presence * smootherstep(3.2F, 1.15F, distance) * (1.0F - foliage), lab.x, float(!night && lab.z <= -0.032F && lab.x >= 0.40F), 1.0F);
    };
    output.write(present(rgb) && present(first) && present(meta) ? keyed(first, meta) : float4(0.0F, 0.0F, 0.0F, 1.0F), position);
}

[[kernel]] void sky_coarse(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> key [[texture(1)]]) {
    const uint2 position = grid_position();
    const Pixel_region region = coarse_bounds(int2(position), int2(texture_extent(key)), 1);
    const uint2 span = uint2(metal::max(region.end - region.first, int2(0)));
    const auto contribution = [](const float like) {
        const float value = metal::isfinite(like) ? like : 0.0F;
        const float high = float(value > 0.45F);
        return float3(value, high * value, high);
    };
    const uint pairs = (span.x + 1U) / 2U;
    const auto [total, sky, count] = fold(Steps<uint((coarse_stride + 2) * (coarse_stride + 2))>(pairs * span.y), float3(0.0F), [&](const uint tap, const float3 held) {
        const int2 at = region.first + int2(2U * (tap % pairs), tap / pairs);
        const auto paired = [&] {
            const auto [left, right] = clamped_pair<2, 1>(key, at);
            return contribution(left.r) + contribution(right.r);
        };
        return held + (at.x + 1 < region.end.x ? paired() : contribution(key.read(uint2(at)).r));
    });
    const float area = float(span.x * span.y);
    output.write(float4(smootherstep(0.28F, 0.62F, safe_div(count, area)) * safe_div(sky, count), safe_div(total, area), 0.0F, 1.0F), position);
}

[[kernel]] void sky_sweep(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> mask [[texture(1)]],
    metal::texture2d<float, metal::access::read> reached [[texture(2)]],
    constant Sky_sweep& sweep [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(output);
    const bool across = sweep.axis < 2U;
    const bool reverse = (sweep.axis & 1U) != 0U;
    const uint2 oriented = across ? position : position.yx;
    const uint length = across ? extent.x : extent.y;
    const float adjacent = metal::powr(sweep.retention, 1.0F / float(metal::max(length - 1U, 1U)));
    const auto at = [&](const uint step) {
        const uint2 cell(reverse ? length - 1U - step : step, oriented.y);
        return across ? cell : cell.yx;
    };
    static_cast<void>(fold(Steps<sky_sweep_texels>(oriented.x == 0U ? length : 0U), 0.0F, [&](const uint step, const float carry) {
        const uint2 cell = at(step);
        const float2 sample(mask.read(cell).r, reached.read(cell).r);
        const auto [m, prior] = metal::select(float2(0.0F), sample, metal::isfinite(sample));
        const float seeded = cell.y == 0U ? m : metal::min(prior, m);
        const float next = metal::max(seeded, metal::min(carry * adjacent, m));
        output.write(float4(float3(next), 1.0F), cell);
        return next;
    }));
}

[[kernel]] void sky_matte(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> key [[texture(2)]],
    metal::texture2d<float> reached [[texture(3)]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(key);
    const int2 limit = int2(extent) - 1;
    const int2 center = int2(position);
    const int2 coarse_limit = int2(texture_extent(reached)) - 1;
    const auto coarse = [&](const int2 pixel) { return metal::clamp(pixel / coarse_stride, int2(0), coarse_limit); };
    const auto [edge_first, edge_end] = coarse_bounds(coarse_limit, int2(extent));
    const float2 edge_center = 0.5F * float2(edge_first + edge_end);
    const float2 prior_center = (float2(coarse_limit) - 0.5F) * float(coarse_stride);
    const auto coarse_point = [&](const float2 pixel) {
        const float2 edge = float2(coarse_limit) - 0.5F + (pixel - prior_center) / metal::max(edge_center - prior_center, 1.0F);
        return metal::select(pixel / float(coarse_stride), edge, pixel > prior_center && coarse_limit > 0);
    };
    const float2 point = float2(position) + 0.5F;
    const float2 coarse_site = coarse_point(point);
    const float4 texel = frame.read(position);
    const float3 color_p = sky_color(texel);
    const float3 light_p = unpremultiply_translucent(texel).rgb;
    const float4 key_val = key.read(position);
    const float like_p = key_val.r;
    const float connected_here = reached.sample(linear, coarse_site).r;
    const auto coverage = [&] {
        const float luma = rec709_luma(color_p);
        const auto visible = [&](const int2 target, const float3 color) {
            const float other = rec709_luma(color);
            const float low = metal::min(luma, other) - 0.08F;
            const float high = metal::max(luma, other) + 0.08F;
            const int2 offset = target - center;
            const int2 reach = metal::abs(offset);
            const uint spans = (uint(metal::max(reach.x, reach.y)) + 1U) / 2U;
            const auto unobstructed = [&](const uint step, const bool) {
                const int2 at = center + int2(metal::rint(float2(offset) * (float(step + 1U) / float(spans))));
                const float y = rec709_luma(sky_color(frame.read(uint2(at))));
                return y >= low && y <= high;
            };
            return fold(Steps<furthest_ring>(metal::subsat(spans, 1U)), metal::isfinite(other), unobstructed, [](const bool clear) { return clear; });
        };
        constexpr metal::array<float2, 8> pocket_offsets{
            {float2(0.0F, -0.04F), float2(0.0F, -0.09F), float2(0.0F, -0.16F), float2(0.0F, -0.25F), float2(0.0F, -0.38F), float2(0.0F, -0.55F), float2(-0.06F, -0.12F), float2(0.06F, -0.12F)}
        };
        const float above_reach = fold(Steps<uint(pocket_offsets.size())>(), connected_here, [&](const uint tap, const float held) {
            return metal::max(held, reached.sample(linear, coarse_point(point + pocket_offsets[tap] * float2(extent))).r);
        });
        const float above_gate = smootherstep(0.45F, 0.80F, above_reach);
        const auto pocket = [&](const float4 sample) { return sample.b * smootherstep(0.72F, 0.90F, sample.r) * above_gate; };
        constexpr metal::array<int2, 8> directions{{int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1), int2(1, 1), int2(-1, 1), int2(1, -1), int2(-1, -1)}};
        const int2 center_cell = coarse(center);
        const float local_reach = fold(Steps<4U>(), connected_here, [&](const uint tap, const float held) {
            const int2 cell = metal::clamp(center_cell - directions[tap], int2(0), coarse_limit);
            const float reach = reached.read(uint2(cell)).r;
            const auto linked = [&] {
                const auto [first, end] = coarse_bounds(cell, int2(extent));
                const int2 sample = (first + end) / 2;
                return visible(sample, sky_color(frame.read(uint2(sample)))) ? reach : held;
            };
            return reach > held ? linked() : held;
        });
        const auto blended = [&](const float4 sky, const float4 ground) -> float {
            const float gate = smootherstep(0.18F, 0.52F, metal::max3(local_reach, pocket(key_val), smootherstep(0.02F, 0.18F, sky.w)));
            const float3 sky_col = sky.w > 0.0F ? sky.rgb : light_p;
            const float3 fg_col = ground.w > 0.0F ? ground.rgb : light_p;
            const float3 magnitude = metal::max(metal::abs(light_p), metal::max(metal::abs(sky_col), metal::abs(fg_col)));
            const float scale = metal::max(1.0F, metal::max3(magnitude.r, magnitude.g, magnitude.b));
            const float3 start = fg_col / scale;
            const float3 span = sky_col / scale - start;
            const float3 offset = light_p / scale - start;
            const float span_sq = metal::length_squared(span);
            const float proj = metal::saturate(safe_div(metal::dot(offset, span), span_sq));
            const float perp = metal::length(offset - proj * span) / metal::sqrt(metal::max(span_sq, 1e-8F));
            const float on_line = 1.0F - smootherstep(0.28F, 0.68F, perp);
            const float has_both = smootherstep(0.01F, 0.12F, sky.w) * smootherstep(0.01F, 0.12F, ground.w) * smootherstep(0.0004F, 0.0025F, span_sq);
            return (present(span) && present(offset) ? metal::mix(like_p, proj, has_both * on_line) : like_p) * gate;
        };
        const auto estimated = [&](const int2 at, const float2 weights, const metal::float2x4 held) {
            const float4 neighbor = frame.read(uint2(at));
            const float3 guide = sky_color(neighbor);
            const float3 light = unpremultiply_translucent(neighbor).rgb;
            const auto accumulated = [&] {
                const float similarity = weights.y > 0.0F ? metal::exp(-metal::length_squared(color_p - guide) * 5.0F) : 0.0F;
                const float2 covered = metal::saturate(neighbor.a) * weights * float2(1.0F, 0.20F + 0.80F * similarity);
                return metal::float2x4(add_sample(held[0], light, covered.x), add_sample(held[1], light, covered.y));
            };
            return present(light) && visible(at, guide) ? accumulated() : held;
        };
        const auto included = [&](const int2 at, const float weight, const metal::float2x4 held) {
            const float4 sample = key.read(uint2(at));
            const float candidate = smootherstep(0.75F, 0.94F, sample.r);
            const float ground = 1.0F - smootherstep(0.02F, 0.18F, sample.r);
            const float reach = candidate > 0.0F ? metal::max(reached.read(uint2(coarse(at))).r, pocket(sample)) : 0.0F;
            const float sky = candidate * smootherstep(0.35F, 0.70F, reach);
            return sky > 0.0F || ground > 0.0F ? estimated(at, weight * float2(sky, ground), held) : held;
        };
        const auto ring_samples = [&](const uint ring, const metal::float2x4 prior) {
            const Ring band = sky_rings[ring];
            return fold(Steps<uint(directions.size())>(), prior, [&](const uint tap, const metal::float2x4 held) {
                const int2 step = directions[tap];
                const int radius = metal::all(step != 0) ? metal::max((band.radius * 7) / 10, 1) : band.radius;
                const int2 at = center + step * radius;
                return metal::all(at >= 0 && at <= limit) ? included(at, band.weight, held) : held;
            });
        };
        const metal::float2x4 nearest = fold(Steps<certain_rings>(), metal::float2x4(0.0F), ring_samples);
        const metal::float2x4 sums = fold(
            Steps<ring_count - certain_rings>(),
            nearest,
            [&](const uint step, const metal::float2x4 held) { return ring_samples(certain_rings + step, held); },
            [](const metal::float2x4 held) { return held[0].w < 0.18F || held[1].w < 0.12F; });
        return blended(sums[0], sums[1]);
    };

    const bool solid = like_p == 0.0F || (like_p == 1.0F && connected_here >= 0.8F);
    const auto matte = [&] { return float4(solid && !borders(neighborhood(key, center, key_val)) ? like_p : coverage(), rgb_to_oklab(color_p)); };
    output.write(present(color_p) ? matte() : float4(0.0F, float3(NAN)), position);
}

[[kernel]] void sky_refine(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> matte [[texture(2)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(matte);
    const uint2 size = texture_extent(frame);
    const float4 pixel = frame.read(position);
    const bool aligned = metal::all(size == extent);
    const auto refined = [&] {
        const float2 site = aligned ? float2(position) + 0.5F : (float2(position) + 0.5F) * float2(extent) / float2(size);
        const int2 center = int2(metal::min(uint2(site), extent - 1U));
        const auto samples = neighborhood(matte, center, matte.read(uint2(center)));
        const float alpha = samples[4].r;
        const auto bilateral = [&] {
            const float3 lab = aligned ? samples[4].gba : rgb_to_oklab(sky_color(pixel));
            const auto [sum, weights] = fold(Steps<9U>(), float2(0.0F), [&](const uint tap, const float2 held) {
                const int2 at = center + int2(tap % 3U, tap / 3U) - 1;
                const float2 point = float2(at) + 0.5F;
                const float4 value = samples[tap];
                const auto weighted = [&] {
                    const float3 delta = value.gba - lab;
                    const float color_sq = metal::dot(delta * delta, float3(1.0F, 6.0F, 6.0F));
                    const float weight = metal::exp(-color_sq / 0.00045F) / (1.0F + 0.5F * metal::distance_squared(site, point));
                    return held + float2(value.r * weight, weight);
                };
                return metal::all(at >= 0 && at < int2(extent)) && present(value) ? weighted() : held;
            });
            return weights > 0.0F ? metal::saturate(sum / weights) : alpha;
        };
        return borders(samples) ? bilateral() : alpha;
    };
    const float value = pixel.a > 0.0F && present(pixel) ? refined() : 0.0F;
    output.write(float4(float3(value), 1.0F), position);
}
