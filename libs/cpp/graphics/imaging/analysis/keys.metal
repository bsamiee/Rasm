#include <metal_stdlib>

#include "graphics/imaging/analysis/keys.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/color.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr constant float2 r2_step = float2(0.754877666F, 0.569840291F);
constexpr constant uint profile_threads = 256U;
constexpr constant int coarse_step = 4;

inline auto light_stops(const float light) -> float { return metal::log2(metal::max(light, 1e-6F)); }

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

inline auto is_green_foliage(const float3 rgb, const float3 lab) -> bool { return rgb.g > 1.04F * metal::max(rgb.r, rgb.b) && lab.y < -0.022F; }

inline auto local_gradient(const metal::texture2d<float, metal::access::read> frame, const int2 position, const int step) -> float {
    const auto sample = [&](const int2 offset) { return sky_lab(frame.read(uint2(metal::clamp(position + offset, int2(0), int2(texture_extent(frame)) - 1)))); };
    const auto gradient = [&](const int2 axis) {
        const float3 change = sample(axis) - sample(-axis);
        return metal::abs(change.x) + 2.0F * metal::length(change.yz);
    };
    return gradient(int2(step, 0)) + gradient(int2(0, step));
}

inline auto quantile_from_hist(const threadgroup uint* const cumulative, const uint bins, const float share) -> float {
    const uint total = cumulative[bins - 1U];
    const uint rank = metal::min(total, metal::max(1U, uint(metal::ceil(share * float(total)))));
    const uint bin = partition_point(0U, bins, [&](const uint at) { return cumulative[at] < rank; });
    return float(bin) / float(bins - 1U);
}

inline auto sky_distance_squared(const float3 lab, const float4 center_l, const float4 std_ab, const float vertical, const bool night) -> float {
    const float target_l = night ? center_l.x : center_l.x + 0.14F * metal::max(0.92F - center_l.x, 0.0F) * vertical;
    const float dl = lab.x - target_l;
    const float dim = lab.z <= metal::min(center_l.z + 0.002F, -0.001F) ? metal::max(center_l.w, 0.042F) : center_l.w;
    const float day = dl >= 0.0F ? 1.85F * center_l.w : dim;
    const float sl = night ? (dl >= 0.0F && lab.z <= 0.004F && lab.x <= 0.36F ? 2.6F * center_l.w : center_l.w) : day;
    const float da = lab.y - center_l.y;
    const float db = lab.z - center_l.z;
    const float sb = night ? (lab.z > 0.004F ? 0.62F * std_ab.y : (db < 0.0F ? 1.5F * std_ab.y : 1.35F * std_ab.y))
                           : (center_l.z <= 0.004F ? (db < 0.0F ? 1.55F * std_ab.y : (lab.z > 0.002F ? 0.65F * std_ab.y : 1.15F * std_ab.y)) : std_ab.y);
    const float nl = safe_div(dl, sl);
    const float na = safe_div(da, std_ab.x);
    const float nb = safe_div(db, sb);
    const float direct = nl * nl + na * na + nb * nb;
    const auto cloud_line = [&] {
        const float3 start = float3(target_l, center_l.y, center_l.z);
        const float3 end = float3(1.0F, 0.0F, -0.002F);
        const float3 span = end - start;
        const float t = metal::saturate(safe_div(metal::dot(lab - start, span), metal::length_squared(span)));
        const float3 closest = metal::mix(start, end, t);
        const float3 delta = lab - closest;
        const float cl = safe_div(delta.x, delta.x >= 0.0F ? metal::max(1.85F * center_l.w, 0.065F) : metal::max(center_l.w, 0.042F));
        const float ca = safe_div(delta.y, metal::max(std_ab.x, 0.018F));
        const float cb = safe_div(delta.z, lab.z > 0.004F ? 0.65F * std_ab.y : metal::max(std_ab.y, 0.022F));
        return cl * cl + ca * ca + cb * cb;
    };
    const bool allow_cloud = !night && center_l.z < -0.018F && (lab.z <= 0.004F || (lab.x >= 0.92F && lab.z <= 0.008F)) && lab.x >= target_l - 0.04F;
    return metal::min(direct, metal::select(INFINITY, cloud_line(), allow_cloud));
}

inline auto ray_clear(const metal::texture2d<float, metal::access::read> frame, const int2 center, const int2 target, const float luma_p, const float luma_q, const int radius) -> bool {
    const float low = metal::min(luma_p, luma_q) - 0.08F;
    const float high = metal::max(luma_p, luma_q) + 0.08F;
    const uint spans = radius >= 4 ? uint((radius + 1) / 2) : 1U;
    const auto luma = [&](const uint step) { return rec709_luma(sky_color(frame.read(uint2(center + ((target - center) * int(step)) / int(spans))))); };
    const auto clear = [&](const auto& self, const uint step) -> bool {
        const float y = step < spans ? luma(step) : luma_p;
        return step >= spans || (y >= low && y <= high && self(self, step + 1U));
    };
    return clear(clear, 1U);
}

inline auto hexcone_hue(const float3 rgb) -> float {
    const float high = metal::max3(rgb.r, rgb.g, rgb.b);
    const float low = metal::min3(rgb.r, rgb.g, rgb.b);
    const float delta = high - low;
    const uint peak = metal::select(metal::select(2U, 1U, rgb.g >= high), 0U, rgb.r >= high);
    const float sextant = 1.0F + 2.0F * float(peak) + (delta > 0.0F ? (rgb.gbr - rgb.brg)[peak] / delta : 0.0F);
    return metal::select(0.0F, metal::fract(sextant / 6.0F), delta > 0.0F);
}

inline auto lower_weight(const float level, const float bound, const float softness, const bool logarithmic) -> float {
    const bool in_stops = logarithmic && bound > 0.0F;
    const float delta = in_stops ? light_stops(level) - metal::log2(bound) : level - bound;
    const float span = in_stops ? 0.75F * softness : logarithmic ? metal::max(0.05F * softness, 1e-5F) : 0.25F * softness;
    return softness > 0.0F ? smootherstep(-span, span, delta) : float(delta >= 0.0F);
}

inline auto smooth_hue_window(const float hue, const float low, const float high, const float softness) -> float {
    const float half_width = 0.5F * metal::select(metal::fract(high - low), 1.0F, high - low >= 1.0F);
    const float offset = hue - low - half_width;
    const float outside = metal::abs(offset - metal::rint(offset)) - half_width;
    const float span = 0.125F * softness;
    return span > 0.0F ? 1.0F - smootherstep(0.0F, span, outside) : float(outside <= 0.0F);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(profile_threads)]] void sky_profile(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    constant Sky_profile& settings [[buffer(0)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint3 group_size [[threads_per_threadgroup]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    constexpr uint bins = 64U;
    threadgroup metal::atomic_uint frame_hist[bins];
    threadgroup metal::atomic_uint bot_hist[bins];
    threadgroup uint frame_cdf[bins];
    threadgroup uint bot_cdf[bins];
    threadgroup metal::float2x4 scratch[profile_threads];
    threadgroup metal::float2x4 merged;
    const uint2 extent = texture_extent(frame);
    const uint2 limit = extent - 1U;
    const float2 size = float2(extent);
    const float band = metal::clamp(settings.band, 0.04F, 0.45F);
    const int grad_step = int(metal::max(extent.y / 400U, 1U));
    const uint threads = group_size.x * group_size.y * group_size.z;
    const uint active = metal::simd_sum(1U);
    const auto counted = [&](threadgroup metal::atomic_uint* const hist, const float2 uv) __attribute__((always_inline)) {
        const float luma = sky_lab(frame.read(metal::min(uint2(uv * size), limit))).x;
        const auto tally = [&] { return metal::atomic_fetch_add_explicit(&hist[uint(metal::saturate(luma) * float(bins - 1U) + 0.5F)], 1U, metal::memory_order_relaxed); };
        static_cast<void>(metal::isfinite(luma) ? tally() : 0U);
    };
    const auto top = [&](const uint s) __attribute__((always_inline)) {
        const float2 uv = metal::fract(0.5F + float(index * 4U + s) * r2_step);
        const uint2 at = metal::min(uint2(float2(uv.x, uv.y * band) * size), limit);
        const float3 rgb = sky_color(frame.read(at));
        const float3 lab = present(rgb) ? rgb_to_oklab(rgb) : rgb;
        const float grad = present(lab) && !is_green_foliage(rgb, lab) ? local_gradient(frame, int2(at), grad_step) : NAN;
        return float4(lab, grad < 0.085F ? grad : NAN);
    };
    each(index, bins, threads, [&](const uint bin) {
        metal::atomic_store_explicit(&frame_hist[bin], 0U, metal::memory_order_relaxed);
        metal::atomic_store_explicit(&bot_hist[bin], 0U, metal::memory_order_relaxed);
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(0U, 4U, 1U, [&](const uint s) { counted(frame_hist, metal::fract(0.5F + float(index * 4U + s) * r2_step)); });
    each(0U, 2U, 1U, [&](const uint s) {
        const float2 uv = metal::fract(0.5F + float(index * 2U + s + threads * 4U) * r2_step);
        counted(bot_hist, float2(uv.x, 0.55F + 0.45F * uv.y));
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(0U, uint(index == 0U), 1U, [&](const uint) {
        const auto accumulate = [&](const auto& self, const uint bin, const uint2 prior) -> uint2 {
            const uint2 next = prior + uint2(metal::atomic_load_explicit(&frame_hist[bin], metal::memory_order_relaxed), metal::atomic_load_explicit(&bot_hist[bin], metal::memory_order_relaxed));
            frame_cdf[bin] = next.x;
            bot_cdf[bin] = next.y;
            return bin + 1U < bins ? self(self, bin + 1U, next) : next;
        };
        static_cast<void>(accumulate(accumulate, 0U, uint2(0U)));
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const float frame_p95 = quantile_from_hist(frame_cdf, bins, 0.95F);
    const float bot_p90 = quantile_from_hist(bot_cdf, bins, 0.90F);
    const auto classified = [&](const float4 sample) __attribute__((always_inline)) {
        const float3 lab = sample.xyz;
        const bool cool_day = lab.x >= 0.28F && lab.z <= -0.014F;
        const bool bright_overcast = lab.x >= metal::max(0.84F, frame_p95 - 0.035F) && lab.z <= 0.006F && lab.y <= 0.012F && (lab.x - bot_p90) >= 0.035F;
        const bool warm_sunset = metal::length(lab.yz) >= 0.045F && lab.y >= -0.015F && lab.z >= -0.015F && lab.x >= 0.32F && sample.w < 0.055F;
        const bool cool_night = lab.x <= 0.30F && lab.z <= -0.002F && lab.y <= 0.025F && sample.w < 0.045F;
        const bool dark_night = lab.x <= 0.14F && lab.z <= 0.003F && metal::abs(lab.y) <= 0.015F && sample.w < 0.035F;
        return !present(sample) ? float4(0.0F) : float4(lab, cool_day || bright_overcast || warm_sunset ? 1.0F : -float(cool_night || dark_night));
    };
    const float4 tops[] = {classified(top(0U)), classified(top(1U)), classified(top(2U)), classified(top(3U))};
    const auto zero = metal::float2x4(float4(0.0F), float4(0.0F));
    const auto summed = [&](const auto term) __attribute__((always_inline)) {
        const metal::float2x4 terms = term(tops[0]) + term(tops[1]) + term(tops[2]) + term(tops[3]);
        const metal::float2x4 group = metal::float2x4(metal::simd_sum(terms[0]), metal::simd_sum(terms[1]));
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        each(0U, uint(metal::simd_is_first()), 1U, [&](const uint) { scratch[wave] = group; });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const auto combined = [&]() {
            const auto column = [&](const int slot) {
                const float4 partial = fold(lane, waves, active, float4(0.0F), [&](const uint at, const float4 prior) { return prior + scratch[at][slot]; });
                return metal::simd_sum(partial);
            };
            return metal::float2x4(column(0), column(1));
        };
        const metal::float2x4 total = wave == 0U ? combined() : zero;
        each(0U, uint(wave == 0U && metal::simd_is_first()), 1U, [&](const uint) { merged = total; });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return merged;
    };
    const auto split = [](const float4 value, const bool first, const bool second) { return metal::float2x4(first ? value : float4(0.0F), second ? value : float4(0.0F)); };
    const metal::float2x4 by_sky = summed([&](const float4 sample) { return split(float4(sample.xyz, 1.0F), sample.w > 0.0F, sample.w < 0.0F); });
    const bool is_night = by_sky[1].w > by_sky[0].w && by_sky[1].w >= 40.0F * float(threads) / float(profile_threads);
    const auto kept = [&](const float4 sample) { return sample.w == (is_night ? -1.0F : 1.0F); };
    const float4 chosen_sum = is_night ? by_sky[1] : by_sky[0];
    const float total = metal::max(chosen_sum.w, 1.0F);
    const float3 mean_all = chosen_sum.xyz / total;
    const float presence = smootherstep(0.05F, 0.20F, chosen_sum.w / (4.0F * float(threads)));
    const float4 var_sum = summed([&](const float4 sample) {
        const float3 d = sample.xyz - mean_all;
        return split(float4(d * d, 1.0F), kept(sample), false);
    })[0];
    const float3 std_all = metal::clamp(metal::sqrt(var_sum.xyz / total), float3(0.024F, 0.012F, 0.014F), float3(0.14F, 0.055F, 0.065F));
    const float3 scale = float3(1.0F, 2.0F, 2.0F);
    const auto nearer = [&](const float3 lab, const float3 c0, const float3 c1)
                            __attribute__((always_inline)) { return metal::length_squared((lab - c0) * scale) <= metal::length_squared((lab - c1) * scale); };
    const auto spread = [&](const float4 moment) { return metal::clamp(metal::sqrt(moment.xyz / metal::max(moment.w, 1.0F)), float3(0.024F, 0.012F, 0.014F), float3(0.11F, 0.045F, 0.055F)); };
    const auto moments = [&](const float3 c0, const float3 c1, const bool variance = false) __attribute__((always_inline)) {
        return summed([&](const float4 sample) {
            const bool first = nearer(sample.xyz, c0, c1);
            const float3 delta = sample.xyz - (first ? c0 : c1);
            return split(float4(variance ? delta * delta : sample.xyz, 1.0F), kept(sample) && first, kept(sample) && !first);
        });
    };
    const auto center = [&](const float4 moment) __attribute__((always_inline)) { return moment.w > 0.0F ? moment.xyz / moment.w : mean_all; };
    const auto fitted = [&] {
        const float3 offset = std_all * float3(0.5F, 0.0F, 0.6F);
        const metal::float2x4 first = moments(mean_all - offset, mean_all + offset);
        const metal::float2x4 second = moments(center(first[0]), center(first[1]));
        return moments(center(second[0]), center(second[1]));
    };
    const metal::float2x4 third = is_night || chosen_sum.w == 0.0F ? zero : fitted();
    const float3 c0 = center(third[0]);
    const float3 c1 = center(third[1]);
    const bool bimodal = !is_night && metal::length((c1 - c0) * scale) > 0.095F && metal::min(third[0].w, third[1].w) / total >= 0.10F;
    const metal::float2x4 variance = bimodal ? moments(c0, c1, true) : zero;
    const float3 p0_std = bimodal ? spread(variance[0]) : std_all;
    const float3 p1_std = bimodal ? spread(variance[1]) : std_all;
    each(0U, uint(index == 0U), 1U, [&](const uint) {
        output.write(float4(bimodal ? c0 : mean_all, p0_std.x), uint2(0U, 0U));
        output.write(float4(p0_std.y, p0_std.z, presence, float(is_night)), uint2(1U, 0U));
        output.write(float4(bimodal ? c1 : mean_all, p1_std.x), uint2(2U, 0U));
        output.write(float4(p1_std.y, p1_std.z, float(bimodal), frame_p95), uint2(3U, 0U));
    });
}

[[kernel]] void sky_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> profile [[texture(2)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float4 p0 = profile.read(uint2(0U, 0U));
    const float4 p0_meta = profile.read(uint2(1U, 0U));
    const float4 p1 = profile.read(uint2(2U, 0U));
    const float4 p1_meta = profile.read(uint2(3U, 0U));
    const float presence = p0_meta.z;
    const bool night = p0_meta.w > 0.5F;
    const float3 rgb = sky_color(frame.read(position));
    const auto keyed = [&] {
        const float3 lab = rgb_to_oklab(rgb);
        const float vertical = (float(position.y) + 0.5F) / float(frame.get_height());
        const float d0 = sky_distance_squared(lab, p0, p0_meta, vertical, night);
        const float distance = metal::sqrt(p1_meta.z > 0.5F && present(p1) && present(p1_meta) ? metal::min(d0, sky_distance_squared(lab, p1, p1_meta, vertical, night)) : d0);
        const float foliage = smootherstep(1.03F, 1.16F, safe_div(rgb.g, metal::max(rgb.r, rgb.b))) * smootherstep(-0.010F, -0.032F, lab.y);
        return float4(presence * smootherstep(3.2F, 1.15F, distance) * (1.0F - foliage), lab.x, float(!night && lab.z <= -0.032F && lab.x >= 0.40F), 1.0F);
    };
    output.write(present(rgb) && present(p0) && present(p0_meta) ? keyed() : float4(0.0F, 0.0F, 0.0F, 1.0F), position);
}

[[kernel]] void sky_coarse(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> key [[texture(1)]], constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const int2 limit = int2(texture_extent(key)) - 1;
    constexpr uint side = uint(coarse_step) + 2U;
    const int2 base = int2(position) * coarse_step - 1;
    const auto [total, sky, count] = fold(0U, side * side, 1U, float3(0.0F), [&](const uint tap, const float3 held) {
        const float like = key.read(uint2(metal::clamp(base + int2(int(tap % side), int(tap / side)), int2(0), limit))).r;
        const float value = metal::isfinite(like) ? like : 0.0F;
        const float high = float(value > 0.45F);
        return held + float3(value, high * value, high);
    });
    output.write(float4(smootherstep(0.28F, 0.62F, count / float(side * side)) * safe_div(sky, count), total / float(side * side), 0.0F, 1.0F), position);
}

[[kernel]] void sky_sweep(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> mask [[texture(1)]],
    metal::texture2d<float, metal::access::read> reached [[texture(2)]],
    constant Sky_sweep& sweep [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const uint2 extent = texture_extent(output);
    const bool across = sweep.axis < 2U;
    const bool reverse = (sweep.axis & 1U) != 0U;
    const uint2 oriented = across ? position : position.yx;
    const uint length = (across ? extent : extent.yx).x;
    const auto at = [&](const uint step) {
        const uint2 cell(reverse ? length - 1U - step : step, oriented.y);
        return across ? cell : cell.yx;
    };
    const auto walked = [&](const auto& self, const uint step, const float carry) -> float {
        const uint2 cell = at(step);
        const float2 sample(mask.read(cell).r, reached.read(cell).r);
        const auto [m, prior] = metal::select(float2(0.0F), sample, metal::isfinite(sample));
        const float seeded = cell.y == 0U ? metal::max(prior, m) : prior;
        const float next = metal::max(seeded, metal::min(carry * 0.9992F, m));
        output.write(float4(float3(next), 1.0F), cell);
        return step + 1U < length ? self(self, step + 1U, next) : next;
    };
    static_cast<void>(oriented.x == 0U ? walked(walked, 0U, 0.0F) : 0.0F);
}

[[kernel]] void sky_matte(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> key [[texture(2)]],
    metal::texture2d<float> reached [[texture(3)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position(origin);
    const uint2 extent = texture_extent(key);
    const int2 limit = int2(extent) - 1;
    const int2 center = int2(position);
    const uint2 coarse_extent = texture_extent(reached);
    const int2 coarse_limit = int2(coarse_extent) - 1;
    const int2 coarse_at = metal::clamp(center / coarse_step, int2(0), coarse_limit);
    const float2 uv = (float2(position) + 0.5F) / float2(extent);
    const float3 color_p = sky_color(frame.read(position));
    const float luma_p = rec709_luma(color_p);
    const float4 key_val = key.read(position);
    const float like_p = key_val.r;
    const float connected_here = reached.sample(linear, uv).r;
    const auto boundary = [&](const auto& self, const uint tap) -> bool {
        const int2 offset = int2(int(tap % 3U) - 1, int(tap / 3U) - 1);
        return key.read(uint2(metal::clamp(center + offset, int2(0), limit))).r != like_p || (tap < 8U && self(self, tap + 1U));
    };
    const auto coverage = [&] {
        const float deep_blue_p = key_val.b;
        const float2 pocket_offsets[8] = {
            float2(0.0F, -0.04F), float2(0.0F, -0.09F), float2(0.0F, -0.16F), float2(0.0F, -0.25F), float2(0.0F, -0.38F), float2(0.0F, -0.55F), float2(-0.06F, -0.12F), float2(0.06F, -0.12F)
        };
        const float above_reach = fold(0U, 8U, 1U, connected_here, [&](const uint tap, const float held) { return metal::max(held, reached.sample(linear, uv + pocket_offsets[tap]).r); });
        const float above_gate = smootherstep(0.45F, 0.80F, above_reach);
        const float pocket = deep_blue_p * smootherstep(0.72F, 0.90F, like_p) * above_gate;
        const int2 coarse_steps[4] = {int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1)};
        const float local_reach = fold(0U, 4U, 1U, connected_here, [&](const uint tap, const float held) {
            const int2 nc = metal::clamp(coarse_at + coarse_steps[tap], int2(0), coarse_limit);
            const int2 np = metal::clamp(nc * coarse_step + coarse_step / 2, int2(0), limit);
            const float luma = rec709_luma(sky_color(frame.read(uint2(np))));
            return metal::isfinite(luma) && ray_clear(frame, center, np, luma_p, luma, coarse_step) ? metal::max(held, reached.read(uint2(nc)).r) : held;
        });
        const int2 ring_dirs[8] = {int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1), int2(1, 1), int2(-1, 1), int2(1, -1), int2(-1, -1)};
        const int ring_radii[5] = {1, 2, 5, 10, 16};
        const float ring_weights[5] = {1.4F, 1.0F, 0.50F, 0.20F, 0.07F};
        const auto blended = [&](const float4 sky, const float4 ground) -> float {
            const float gate = smootherstep(0.18F, 0.52F, metal::max(metal::max(local_reach, pocket), smootherstep(0.02F, 0.18F, sky.w)));
            const float3 sky_col = sky.w > 1e-4F ? sky.xyz / sky.w : color_p;
            const float3 fg_col = ground.w > 1e-4F ? ground.xyz / ground.w : float3(0.0F);
            const float3 span = sky_col - fg_col;
            const float span_sq = metal::dot(span, span);
            const float proj = metal::saturate(safe_div(metal::dot(color_p - fg_col, span), span_sq));
            const float perp = safe_div(metal::length((color_p - fg_col) - proj * span), metal::sqrt(metal::max(span_sq, 1e-8F)));
            const float on_line = 1.0F - smootherstep(0.28F, 0.68F, perp);
            const float has_both = smootherstep(0.01F, 0.12F, sky.w) * smootherstep(0.01F, 0.12F, ground.w) * smootherstep(0.0004F, 0.0025F, span_sq);
            return metal::saturate(metal::mix(like_p, proj, has_both * on_line) * gate);
        };
        const auto gathered = [&](const auto& self, const uint tap, const float4 sky, const float4 ground) -> float {
            const uint ring = tap / 8U;
            const bool settled = tap % 8U == 0U && ring > 1U && sky.w >= 0.18F && ground.w >= 0.12F;
            const auto sampled = [&]() -> metal::float2x4 {
                const int r = ring_radii[ring];
                const float rw = ring_weights[ring];
                const int2 step = ring_dirs[tap % 8U];
                const int diag_r = (step.x != 0 && step.y != 0) ? metal::max((r * 7) / 10, 1) : r;
                const int2 q = metal::clamp(center + step * diag_r, int2(0), limit);
                const float3 color_q = sky_color(frame.read(uint2(q)));
                const float luma_q = rec709_luma(color_q);
                const bool visible = metal::isfinite(luma_q) && ray_clear(frame, center, q, luma_p, luma_q, r);
                const float4 key_q = key.read(uint2(q));
                const float k_q = key_q.r;
                const float pocket_q = key_q.b * smootherstep(0.72F, 0.90F, k_q) * above_gate;
                const float reach_q = metal::max(reached.read(uint2(metal::clamp(q / coarse_step, int2(0), coarse_limit))).r, pocket_q);
                const float sw = rw * smootherstep(0.75F, 0.94F, k_q) * smootherstep(0.35F, 0.70F, reach_q);
                const float fg_sim = metal::exp(-metal::length_squared(color_p - color_q) * 5.0F);
                const float fw = rw * (1.0F - smootherstep(0.02F, 0.18F, k_q)) * (0.20F + 0.80F * fg_sim);
                return visible ? metal::float2x4(sky + float4(color_q * sw, sw), ground + float4(color_q * fw, fw)) : metal::float2x4(sky, ground);
            };
            const uint next = settled ? (ring + 1U) * 8U : tap + 1U;
            const metal::float2x4 sums = settled ? metal::float2x4(sky, ground) : sampled();
            return next < 40U ? self(self, next, sums[0], sums[1]) : blended(sums[0], sums[1]);
        };
        return gathered(gathered, 0U, float4(0.0F), float4(0.0F));
    };

    const bool solid = like_p == 0.0F || (like_p == 1.0F && connected_here >= 0.8F);
    const auto matte = [&] { return float4(solid && !boundary(boundary, 0U) ? like_p : coverage(), rgb_to_oklab(color_p)); };
    output.write(present(color_p) ? matte() : float4(0.0F), position);
}

[[kernel]] void sky_refine(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> matte [[texture(2)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const uint2 extent = texture_extent(matte);
    const int2 limit = int2(extent) - 1;
    const float2 site = (float2(position) + 0.5F) * float2(extent) / float2(texture_extent(frame)) - 0.5F;
    const int2 center = int2(site + 0.5F);
    const float4 sample = matte.read(uint2(center));
    const float alpha = sample.r;
    const auto neighbor = [&](const uint tap) { return center + int2(int(tap % 3U) - 1, int(tap / 3U) - 1); };
    const auto at = [&](const int2 point) { return matte.read(uint2(metal::clamp(point, int2(0), limit))); };
    const auto boundary = [&](const auto& self, const uint tap) -> bool { return at(neighbor(tap)).r != alpha || (tap < 8U && self(self, tap + 1U)); };
    const float3 rgb = sky_color(frame.read(position));
    const auto bilateral = [&] {
        const float3 lab = metal::all(texture_extent(frame) == extent) ? sample.gba : rgb_to_oklab(rgb);
        const auto [sum, weights] = fold(0U, 9U, 1U, float2(0.0F), [&](const uint tap, const float2 held) {
            const int2 point = neighbor(tap);
            const float4 value = at(point);
            const float3 delta = value.gba - lab;
            const float color_sq = metal::dot(delta * delta, float3(1.0F, 6.0F, 6.0F));
            const float weight = metal::exp(-color_sq / 0.00045F) / (1.0F + 0.5F * metal::distance_squared(site, float2(point)));
            return held + float2(value.r * weight, weight);
        });
        return weights > 0.0F ? metal::saturate(sum / weights) : alpha;
    };
    const float value = present(rgb) ? (boundary(boundary, 0U) ? bilateral() : alpha) : 0.0F;
    output.write(float4(float3(value), 1.0F), position);
}

[[kernel]] void peak_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> finest [[texture(2)]],
    metal::texture2d<float, metal::access::read> fine [[texture(3)]],
    metal::texture2d<float, metal::access::read> coarse [[texture(4)]],
    metal::texture2d<float, metal::access::read> coarsest [[texture(5)]],
    metal::texture2d<float, metal::access::read> brightest [[texture(6)]],
    constant Peak_key& key [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float3 luminance = float3(key.luminance);
    const auto level = [&](const metal::texture2d<float, metal::access::read> blurred) {
        const float light = metal::dot(blurred.read(position).rgb, luminance);
        return metal::isfinite(light) ? light_stops(light) : NAN;
    };
    const float center = level(frame);
    const float4 levels = float4(level(finest), level(fine), level(coarse), level(coarsest));
    const float4 raised = float4(center, levels.xyz) - levels;
    const float prominence = metal::max(metal::max(raised.x, raised.y), metal::max(raised.z, raised.w));
    const float peak = brightest.read(uint2(0U)).r;
    const float below = light_stops(peak) - center;
    const float blob = smootherstep(key.stops - 0.35F, key.stops + 0.35F, prominence);
    const float near = key.within > 0.0F ? 1.0F - smootherstep(0.35F * key.within, key.within, below) : float(below <= 0.0F);
    output.write(float4(float3(present(levels) && metal::isfinite(center) && metal::isfinite(peak) ? blob * near : 0.0F), 1.0F), position);
}

[[kernel]] void level_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    constant Level_key& key [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float4 texel = frame.read(position);
    const float3 rgb = unpremultiply_translucent(texel).rgb;
    const auto extracted = [&]() -> float {
        switch (key.channel) {
        case level_channel_code_luma:
            return metal::dot(rgb, float3(key.luminance));
        case level_channel_code_color:
            return metal::length(metal::max(rgb, 0.0F)) * 0.57735027F;
        case level_channel_code_hue:
            return hexcone_hue(rgb);
        case level_channel_code_saturation: {
            const float high = metal::max3(rgb.r, rgb.g, rgb.b);
            const float low = metal::min3(rgb.r, rgb.g, rgb.b);
            return high > 1e-6F ? metal::saturate((high - low) / high) : 0.0F;
        }
        case level_channel_code_value:
            return metal::max3(rgb.r, rgb.g, rgb.b);
        case level_channel_code_alpha:
            return texel.a;
        }
    };
    const auto response = [&]() -> float {
        const float value = extracted();
        const bool has_low = metal::isfinite(key.low);
        const bool has_high = metal::isfinite(key.high);
        const bool is_hue = key.channel == level_channel_code_hue;
        const bool logarithmic = !is_hue && key.channel != level_channel_code_saturation && key.channel != level_channel_code_alpha;
        const auto bounded = [&] {
            const float lower = has_low ? lower_weight(value, key.low, key.softness, logarithmic) : 1.0F;
            const float upper = has_high ? 1.0F - lower_weight(value, key.high, key.softness, logarithmic) : 1.0F;
            return lower * upper;
        };
        return !metal::isfinite(value) ? 0.0F : is_hue && has_low && has_high ? smooth_hue_window(value, key.low, key.high, key.softness) : bounded();
    };
    const float coverage = (key.channel == level_channel_code_alpha || present(rgb)) ? response() : 0.0F;
    output.write(float4(float3(coverage), 1.0F), position);
}

[[kernel]] void geometry_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> guide [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant Geometry_key& key [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float3 sample = guide.read(position).rgb;
    const auto mean = [](const float3 value) { return metal::dot(value, float3(1.0F / 3.0F)); };
    const auto coverage = [&](const float value) { return metal::isnan(value) ? 0.0F : smootherstep(key.low, key.high, value); };
    const auto evaluated = [&]() -> float {
        switch (key.kind) {
        case geometry_key_code_distance:
            return coverage(mean(sample));
        case geometry_key_code_elevation: {
            const float height = metal::dot(sample, float3(key.axis));
            return surface_depth(mean(depth.read(position).rgb)) && metal::isfinite(height) ? coverage(height) : 0.0F;
        }
        case geometry_key_code_facing: {
            const float3 component = metal::abs(sample);
            const float3 scaled = sample / metal::max(1.0F, metal::max3(component.x, component.y, component.z));
            const float squared_length = metal::length_squared(scaled);
            return present(sample) && squared_length > 1e-6F ? coverage(metal::dot(scaled * metal::rsqrt(squared_length), float3(key.axis))) : 0.0F;
        }
        }
    };
    output.write(float4(float3(evaluated()), 1.0F), position);
}
