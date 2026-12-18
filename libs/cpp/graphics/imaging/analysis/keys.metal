#include <metal_stdlib>

#include "graphics/imaging/analysis/keys.h"
#include "graphics/shading/color.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr constant float2 r2_step = float2(0.754877666F, 0.569840291F);

inline auto light_stops(const float3 color, const float3 luminance) -> float { return metal::log2(metal::max(metal::dot(color, luminance), 1e-6F)); }

inline auto soft_hdr(const float3 rgb) -> float3 {
    const float3 positive = metal::max(rgb, 0.0F);
    const float peak = metal::max3(positive.r, positive.g, positive.b);
    const float mapped = peak > 1.0F ? 1.0F + 0.5F * (peak - 1.0F) / (0.5F + (peak - 1.0F)) : peak;
    return positive * safe_div(mapped, peak, 1.0F);
}

inline auto sky_lab(const float3 rgb) -> float3 { return rgb_to_oklab(soft_hdr(rgb)); }

inline auto is_green_foliage(const float3 rgb, const float3 lab) -> bool { return rgb.g > 1.04F * metal::max(rgb.r, rgb.b) && lab.y < -0.022F; }

inline auto local_gradient(const metal::texture2d<float, metal::access::read> frame, const uint2 position, const uint2 extent, const uint step) -> float {
    const uint2 limit = extent - 1U;
    const uint2 left = uint2(position.x > step ? position.x - step : 0U, position.y);
    const uint2 right = uint2(metal::min(position.x + step, limit.x), position.y);
    const uint2 up = uint2(position.x, position.y > step ? position.y - step : 0U);
    const uint2 down = uint2(position.x, metal::min(position.y + step, limit.y));
    const float3 dx = sky_lab(frame.read(right).rgb) - sky_lab(frame.read(left).rgb);
    const float3 dy = sky_lab(frame.read(down).rgb) - sky_lab(frame.read(up).rgb);
    return metal::abs(dx.x) + metal::abs(dy.x) + 2.0F * (metal::length(dx.yz) + metal::length(dy.yz));
}

inline auto reduce_float4(threadgroup float4* const scratch, const uint index, const float4 value) -> float4 {
    const float4 group = metal::simd_sum(value);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(0U, uint(metal::simd_is_first()), 1U, [&](const uint) { scratch[index / 32U] = group; });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    return metal::simd_sum(index % 32U < 8U ? scratch[index % 32U] : float4(0.0F));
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
    const auto clear = [&](const auto& self, const uint step) -> bool {
        const float y = rec709_luma(soft_hdr(frame.read(uint2(center + ((target - center) * int(step)) / int(spans))).rgb));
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

inline auto smooth_bound_stops(const float level, const float bound, const float softness, const bool upper) -> float {
    const float half_stops = 0.75F * softness;
    const float floor_span = metal::max(0.05F * softness, 1e-5F);
    const auto in_stops = [&] {
        const float delta = metal::log2(metal::max(level, 1e-6F)) - metal::log2(bound);
        const float edge = half_stops > 0.0F ? smootherstep(-half_stops, half_stops, delta) : float(delta >= 0.0F);
        return upper ? 1.0F - edge : edge;
    };
    const auto in_linear = [&] {
        const float edge = softness > 0.0F ? smootherstep(bound - floor_span, bound + floor_span, level) : float(level >= bound);
        return upper ? 1.0F - edge : edge;
    };
    return bound > 0.0F ? in_stops() : in_linear();
}

inline auto smooth_bound_unit(const float value, const float bound, const float softness, const bool upper) -> float {
    const float span = 0.25F * softness;
    const float edge = span > 0.0F ? smootherstep(bound - span, bound + span, value) : float(value >= bound);
    return upper ? 1.0F - edge : edge;
}

inline auto smooth_hue_window(const float hue, const float low, const float high, const float softness) -> float {
    const float half_width = 0.5F * metal::select(metal::fract(high - low), 1.0F, high - low >= 1.0F);
    const float offset = hue - low - half_width;
    const float outside = metal::abs(offset - metal::rint(offset)) - half_width;
    const float span = 0.125F * softness;
    return span > 0.0F ? 1.0F - smootherstep(0.0F, span, outside) : float(outside <= 0.0F);
}

inline auto smooth_span(const float low, const float high, const float value) -> float {
    const bool rising = high > low;
    const bool falling = low > high;
    return rising ? smootherstep(low, high, value) : falling ? 1.0F - smootherstep(high, low, value) : float(value >= low);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(256)]] void sky_profile(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    constant Sky_profile& settings [[buffer(0)]],
    const uint index [[thread_index_in_threadgroup]]) {
    constexpr uint bins = 64U;
    threadgroup metal::atomic_uint frame_hist[bins];
    threadgroup metal::atomic_uint bot_hist[bins];
    threadgroup uint frame_cdf[bins];
    threadgroup uint bot_cdf[bins];
    threadgroup float4 scratch[8];
    const uint2 extent = texture_extent(frame);
    const uint2 limit = extent - 1U;
    const float2 size = float2(extent);
    const float band = metal::clamp(settings.band, 0.04F, 0.45F);
    const uint grad_step = metal::max(extent.y / 400U, 1U);
    const auto counted = [&](threadgroup metal::atomic_uint* const hist, const float2 uv) __attribute__((always_inline)) {
        const float4 texel = frame.read(metal::min(uint2(uv * size), limit));
        const uint bin = metal::min(uint(metal::saturate(sky_lab(texel.rgb).x) * float(bins - 1U) + 0.5F), bins - 1U);
        static_cast<void>(texel.a > 0.0F && present(texel) ? metal::atomic_fetch_add_explicit(&hist[bin], 1U, metal::memory_order_relaxed) : 0U);
    };
    const auto top = [&](const uint s) __attribute__((always_inline)) {
        const float2 uv = metal::fract(0.5F + float(index * 4U + s) * r2_step);
        const uint2 at = metal::min(uint2(float2(uv.x, uv.y * band) * size), limit);
        const float4 texel = frame.read(at);
        const float3 lab = sky_lab(texel.rgb);
        const float grad = local_gradient(frame, at, extent, grad_step);
        return float4(lab, texel.a > 0.0F && present(texel) && grad < 0.085F && !is_green_foliage(texel.rgb, lab) ? grad : NAN);
    };
    each(index, bins, 256U, [&](const uint bin) {
        metal::atomic_store_explicit(&frame_hist[bin], 0U, metal::memory_order_relaxed);
        metal::atomic_store_explicit(&bot_hist[bin], 0U, metal::memory_order_relaxed);
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(0U, 4U, 1U, [&](const uint s) { counted(frame_hist, metal::fract(0.5F + float(index * 4U + s) * r2_step)); });
    each(0U, 2U, 1U, [&](const uint s) {
        const float2 uv = metal::fract(0.5F + float(index * 2U + s + 1024U) * r2_step);
        counted(bot_hist, float2(uv.x, 0.55F + 0.45F * uv.y));
    });
    const float4 tops[4] = {top(0U), top(1U), top(2U), top(3U)};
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
    const auto daylit = [&](const float4 sample) __attribute__((always_inline)) {
        const float3 lab = sample.xyz;
        const bool cool_day = lab.x >= 0.28F && lab.z <= -0.014F;
        const bool bright_overcast = lab.x >= metal::max(0.84F, frame_p95 - 0.035F) && lab.z <= 0.006F && lab.y <= 0.012F && (lab.x - bot_p90) >= 0.035F;
        const bool warm_sunset = metal::length(lab.yz) >= 0.045F && lab.y >= -0.015F && lab.z >= -0.015F && lab.x >= 0.32F && sample.w < 0.055F;
        return metal::isfinite(sample.w) && (cool_day || bright_overcast || warm_sunset);
    };
    const auto nightlit = [&](const float4 sample) __attribute__((always_inline)) {
        const float3 lab = sample.xyz;
        const bool cool_night = lab.x <= 0.30F && lab.z <= -0.002F && lab.y <= 0.025F && sample.w < 0.045F;
        const bool dark_night = lab.x <= 0.14F && lab.z <= 0.003F && metal::abs(lab.y) <= 0.015F && sample.w < 0.035F;
        return !daylit(sample) && (cool_night || dark_night);
    };
    const auto summed = [&](const auto term) __attribute__((always_inline)) { return reduce_float4(scratch, index, term(tops[0]) + term(tops[1]) + term(tops[2]) + term(tops[3])); };
    const float4 day_sum = summed([&](const float4 sample) { return daylit(sample) ? float4(sample.xyz, 1.0F) : float4(0.0F); });
    const float4 night_sum = summed([&](const float4 sample) { return nightlit(sample) ? float4(sample.xyz, 1.0F) : float4(0.0F); });
    const bool is_night = night_sum.w > day_sum.w && night_sum.w >= 40.0F;
    const auto kept = [&](const float4 sample) __attribute__((always_inline)) { return is_night ? nightlit(sample) : daylit(sample); };
    const float4 chosen_sum = is_night ? night_sum : day_sum;
    const float total = metal::max(chosen_sum.w, 1.0F);
    const float3 mean_all = chosen_sum.xyz / total;
    const float presence = smootherstep(0.05F, 0.20F, chosen_sum.w / 1024.0F);
    const float4 var_sum = summed([&](const float4 sample) {
        const float3 d = sample.xyz - mean_all;
        return kept(sample) ? float4(d * d, 1.0F) : float4(0.0F);
    });
    const float3 std_all = metal::clamp(metal::sqrt(var_sum.xyz / total), float3(0.024F, 0.012F, 0.014F), float3(0.14F, 0.055F, 0.065F));
    const float3 scale = float3(1.0F, 2.0F, 2.0F);
    const auto nearer = [&](const float3 lab, const float3 c0, const float3 c1)
                            __attribute__((always_inline)) { return metal::length_squared((lab - c0) * scale) <= metal::length_squared((lab - c1) * scale); };
    const auto spread = [&](const float4 moment) { return metal::clamp(metal::sqrt(moment.xyz / metal::max(moment.w, 1.0F)), float3(0.024F, 0.012F, 0.014F), float3(0.11F, 0.045F, 0.055F)); };
    const auto moments = [&](const float3 c0, const float3 c1) __attribute__((always_inline)) {
        return metal::float2x4(summed([&](const float4 sample) { return kept(sample) && nearer(sample.xyz, c0, c1) ? float4(sample.xyz, 1.0F) : float4(0.0F); }),
            summed([&](const float4 sample) { return kept(sample) && !nearer(sample.xyz, c0, c1) ? float4(sample.xyz, 1.0F) : float4(0.0F); }));
    };
    const auto center = [&](const float4 moment) __attribute__((always_inline)) { return moment.w > 0.0F ? moment.xyz / moment.w : mean_all; };
    const metal::float2x4 first = moments(mean_all - float3(0.5F * std_all.x, 0.0F, 0.6F * std_all.z), mean_all + float3(0.5F * std_all.x, 0.0F, 0.6F * std_all.z));
    const metal::float2x4 second = moments(center(first[0]), center(first[1]));
    const metal::float2x4 third = moments(center(second[0]), center(second[1]));
    const float3 c0 = center(third[0]);
    const float3 c1 = center(third[1]);
    const float4 v0 = summed([&](const float4 sample) {
        const float3 r = sample.xyz - c0;
        return kept(sample) && nearer(sample.xyz, c0, c1) ? float4(r * r, 1.0F) : float4(0.0F);
    });
    const float4 v1 = summed([&](const float4 sample) {
        const float3 r = sample.xyz - c1;
        return kept(sample) && !nearer(sample.xyz, c0, c1) ? float4(r * r, 1.0F) : float4(0.0F);
    });
    const bool bimodal = !is_night && metal::length((c1 - c0) * scale) > 0.095F && metal::min(third[0].w, third[1].w) / total >= 0.10F;
    const float3 p0_std = bimodal ? spread(v0) : std_all;
    const float3 p1_std = bimodal ? spread(v1) : std_all;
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
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const uint2 extent = texture_extent(frame);
    const float4 p0 = profile.read(uint2(0U, 0U));
    const float4 p0_meta = profile.read(uint2(1U, 0U));
    const float4 p1 = profile.read(uint2(2U, 0U));
    const float4 p1_meta = profile.read(uint2(3U, 0U));
    const float presence = p0_meta.z;
    const bool night = p0_meta.w > 0.5F;
    const float3 rgb = frame.read(position).rgb;
    const float3 lab = sky_lab(rgb);
    const float vertical = (float(position.y) + 0.5F) / float(extent.y);
    const float d0 = sky_distance_squared(lab, p0, p0_meta, vertical, night);
    const float d1 = p1_meta.z > 0.5F ? sky_distance_squared(lab, p1, p1_meta, vertical, night) : d0;
    const float distance = metal::sqrt(metal::min(d0, d1));
    const float color_like = smootherstep(3.2F, 1.15F, distance);
    const float green_ratio = safe_div(rgb.g, metal::max(rgb.r, rgb.b));
    const float foliage = smootherstep(1.03F, 1.16F, green_ratio) * smootherstep(-0.010F, -0.032F, lab.y);
    const float like = presence * color_like * (1.0F - foliage);
    const float deep_blue = float(!night && lab.z <= -0.032F && lab.x >= 0.40F);
    output.write(float4(like, lab.x, deep_blue, 1.0F), position);
}

[[kernel]] void sky_coarse(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> key [[texture(1)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const int2 limit = int2(texture_extent(key)) - 1;
    const int2 base = int2(position * 4U) - 1;
    const auto gathered = [&](const auto& self, const uint tap, const float3 held) -> float3 {
        const float value = key.read(uint2(metal::clamp(base + int2(int(tap % 6U), int(tap / 6U)), int2(0), limit))).r;
        const float high = float(value > 0.45F);
        const float3 next = held + float3(value, high * value, high);
        return tap < 35U ? self(self, tap + 1U, next) : next;
    };
    const auto [total, sky, count] = gathered(gathered, 0U, float3(0.0F));
    output.write(float4(smootherstep(0.28F, 0.62F, count / 36.0F) * (count > 0.0F ? sky / count : 0.0F), total / 36.0F, 0.0F, 1.0F), position);
}

[[kernel]] void sky_sweep(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> mask [[texture(1)]],
    metal::texture2d<float, metal::access::read> reached [[texture(2)]],
    constant Sky_sweep& sweep [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const uint2 extent = texture_extent(output);
    const bool across = sweep.axis < 2U;
    const bool reverse = (sweep.axis & 1U) != 0U;
    const uint length = across ? extent.x : extent.y;
    const uint line = across ? position.y : position.x;
    const bool leader = (across ? position.x : position.y) == 0U;
    const auto at = [&](const uint step) {
        const uint index = reverse ? (length - 1U - step) : step;
        return across ? uint2(index, line) : uint2(line, index);
    };
    const auto walked = [&](const auto& self, const uint step, const float carry) -> float {
        const uint2 cell = at(step);
        const float m = mask.read(cell).r;
        const float prior = reached.read(cell).r;
        const float seeded = cell.y == 0U ? metal::max(prior, m) : prior;
        const float next = metal::max(seeded, metal::min(carry * 0.9992F, m));
        output.write(float4(float3(next), 1.0F), cell);
        return step + 1U < length ? self(self, step + 1U, next) : next;
    };
    static_cast<void>(leader ? walked(walked, 0U, 0.0F) : 0.0F);
}

[[kernel]] void sky_matte(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> key [[texture(2)]],
    metal::texture2d<float> reached [[texture(3)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position(within, origin);
    const uint2 extent = texture_extent(key);
    const int2 limit = int2(extent) - 1;
    const int2 center = int2(position);
    const uint2 coarse_extent = texture_extent(reached);
    const int2 coarse_limit = int2(coarse_extent) - 1;
    const int2 coarse_at = metal::clamp(int2(position / 4U), int2(0), coarse_limit);
    const float2 uv = (float2(position) + 0.5F) / float2(extent);
    const float3 color_p = soft_hdr(frame.read(position).rgb);
    const float luma_p = rec709_luma(color_p);
    const float4 key_val = key.read(position);
    const float like_p = key_val.r;
    const float connected_here = reached.sample(linear, uv).r;
    const auto boundary = [&] {
        const auto differs = [&](const auto& self, const uint tap) -> bool {
            const int2 offset = int2(int(tap % 3U) - 1, int(tap / 3U) - 1);
            const float neighbor = key.read(uint2(metal::clamp(center + offset, int2(0), limit))).r;
            return neighbor != like_p || (tap < 8U && self(self, tap + 1U));
        };
        return differs(differs, 0U);
    };
    const auto coverage = [&] {
        const float deep_blue_p = key_val.b;
        const float2 pocket_offsets[8] = {
            float2(0.0F, -0.04F), float2(0.0F, -0.09F), float2(0.0F, -0.16F), float2(0.0F, -0.25F), float2(0.0F, -0.38F), float2(0.0F, -0.55F), float2(-0.06F, -0.12F), float2(0.06F, -0.12F)
        };
        const auto above = [&](const auto& self, const uint tap, const float held) -> float {
            const float next = metal::max(held, reached.sample(linear, uv + pocket_offsets[tap]).r);
            return tap < 7U ? self(self, tap + 1U, next) : next;
        };
        const float above_reach = above(above, 0U, connected_here);
        const float above_gate = smootherstep(0.45F, 0.80F, above_reach);
        const float pocket = deep_blue_p * smootherstep(0.72F, 0.90F, like_p) * above_gate;
        const int2 coarse_steps[4] = {int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1)};
        const auto local = [&](const auto& self, const uint tap, const float held) -> float {
            const int2 nc = metal::clamp(coarse_at + coarse_steps[tap], int2(0), coarse_limit);
            const int2 np = metal::clamp(nc * 4 + 2, int2(0), limit);
            const bool clear = ray_clear(frame, center, np, luma_p, rec709_luma(soft_hdr(frame.read(uint2(np)).rgb)), 4);
            const float next = clear ? metal::max(held, reached.read(uint2(nc)).r) : held;
            return tap < 3U ? self(self, tap + 1U, next) : next;
        };
        const float local_reach = local(local, 0U, connected_here);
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
                const float3 color_q = soft_hdr(frame.read(uint2(q)).rgb);
                const float luma_q = rec709_luma(color_q);
                const bool visible = ray_clear(frame, center, q, luma_p, luma_q, r);
                const float4 key_q = key.read(uint2(q));
                const float k_q = key_q.r;
                const float pocket_q = key_q.b * smootherstep(0.72F, 0.90F, k_q) * above_gate;
                const float reach_q = metal::max(reached.read(uint2(metal::clamp(q / 4, int2(0), coarse_limit))).r, pocket_q);
                const float sw = visible ? rw * smootherstep(0.75F, 0.94F, k_q) * smootherstep(0.35F, 0.70F, reach_q) : 0.0F;
                const float fg_sim = metal::exp(-metal::length_squared(color_p - color_q) * 5.0F);
                const float fw = visible ? rw * (1.0F - smootherstep(0.02F, 0.18F, k_q)) * (0.20F + 0.80F * fg_sim) : 0.0F;
                return metal::float2x4(sky + float4(color_q * sw, sw), ground + float4(color_q * fw, fw));
            };
            const uint next = settled ? (ring + 1U) * 8U : tap + 1U;
            const metal::float2x4 sums = settled ? metal::float2x4(sky, ground) : sampled();
            return next < 40U ? self(self, next, sums[0], sums[1]) : blended(sums[0], sums[1]);
        };
        return gathered(gathered, 0U, float4(0.0F), float4(0.0F));
    };

    const bool solid = like_p == 0.0F || (like_p == 1.0F && connected_here >= 0.8F);
    const float alpha = solid && !boundary() ? like_p : coverage();
    output.write(float4(alpha, rgb_to_oklab(color_p)), position);
}

[[kernel]] void sky_refine(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> matte [[texture(2)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const int2 limit = int2(texture_extent(matte)) - 1;
    const float2 site = (float2(position) + 0.5F) * float2(texture_extent(matte)) / float2(texture_extent(frame)) - 0.5F;
    const int2 center = int2(site + 0.5F);
    const float4 sample = matte.read(uint2(center));
    const float alpha = sample.r;
    const auto neighbor = [&](const uint tap) __attribute__((always_inline)) {
        const int2 offset = int2(int(tap % 3U) - 1, int(tap / 3U) - 1);
        return uint2(metal::clamp(center + offset, int2(0), limit));
    };
    const auto boundary = [&](const auto& self, const uint tap) -> bool { return matte.read(neighbor(tap)).r != alpha || (tap < 8U && self(self, tap + 1U)); };
    const auto bilateral = [&] {
        const float3 lab_p = metal::all(texture_extent(frame) == texture_extent(matte)) ? sample.gba : sky_lab(frame.read(position).rgb);
        const auto weighed = [&](const auto& self, const uint tap, const float2 held) -> float2 {
            const int2 offset = int2(int(tap % 3U) - 1, int(tap / 3U) - 1);
            const float4 value = matte.read(neighbor(tap));
            const float3 delta = value.gba - lab_p;
            const float color_sq = delta.x * delta.x + 6.0F * (delta.y * delta.y + delta.z * delta.z);
            const float weight = metal::exp(-color_sq / 0.00045F) / (1.0F + 0.5F * metal::distance_squared(site, float2(center + offset)));
            const float2 next = held + float2(value.r * weight, weight);
            return tap < 8U ? self(self, tap + 1U, next) : next;
        };
        const float2 sums = weighed(weighed, 0U, float2(0.0F));
        return sums.y > 0.0F ? metal::saturate(sums.x / sums.y) : alpha;
    };
    output.write(float4(float3(boundary(boundary, 0U) ? bilateral() : alpha), 1.0F), position);
}

[[kernel]] void peak_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> finest [[texture(2)]],
    metal::texture2d<float, metal::access::read> fine [[texture(3)]],
    metal::texture2d<float, metal::access::read> coarse [[texture(4)]],
    metal::texture2d<float, metal::access::read> coarsest [[texture(5)]],
    metal::texture2d<float, metal::access::read> brightest [[texture(6)]],
    constant Peak_key& key [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float3 luminance = float3(key.luminance);
    const auto level = [&](const metal::texture2d<float, metal::access::read> blurred) { return light_stops(blurred.read(position).rgb, luminance); };
    const float center = level(frame);
    const float4 levels = float4(level(finest), level(fine), level(coarse), level(coarsest));
    const float4 raised = float4(center, levels.xyz) - levels;
    const float prominence = metal::max(metal::max(raised.x, raised.y), metal::max(raised.z, raised.w));
    const float below = metal::log2(metal::max(brightest.read(uint2(0U)).r, 1e-6F)) - center;
    const float blob = smootherstep(key.stops - 0.35F, key.stops + 0.35F, prominence);
    const float near = key.within > 0.0F ? 1.0F - smootherstep(0.35F * key.within, key.within, below) : float(below <= 0.0F);
    output.write(float4(float3(blob * near), 1.0F), position);
}

[[kernel]] void level_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    constant Level_key& key [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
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
    const float value = extracted();
    const bool has_low = metal::isfinite(key.low);
    const bool has_high = metal::isfinite(key.high);
    const auto response = [&]() -> float {
        const bool is_hue = key.channel == level_channel_code_hue;
        const bool unit_channel = key.channel == level_channel_code_saturation || key.channel == level_channel_code_alpha;
        const float lower = has_low ? (unit_channel || is_hue ? smooth_bound_unit(value, key.low, key.softness, false) : smooth_bound_stops(value, key.low, key.softness, false)) : 1.0F;
        const float upper = has_high ? (unit_channel || is_hue ? smooth_bound_unit(value, key.high, key.softness, true) : smooth_bound_stops(value, key.high, key.softness, true)) : 1.0F;
        return is_hue && has_low && has_high ? smooth_hue_window(value, key.low, key.high, key.softness) : lower * upper;
    };
    const float coverage = metal::isfinite(value) ? response() : 0.0F;
    output.write(float4(float3(coverage), 1.0F), position);
}

[[kernel]] void geometry_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> guide [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant Geometry_key& key [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float3 sample = guide.read(position).rgb;
    const auto evaluated = [&]() -> float {
        switch (key.kind) {
        case geometry_key_code_distance: {
            const float meters = (sample.x + sample.y + sample.z) / 3.0F;
            return metal::isnan(meters) ? 0.0F : smooth_span(key.low, key.high, meters);
        }
        case geometry_key_code_elevation: {
            const float3 meters = depth.read(position).rgb;
            const float height = metal::dot(sample, float3(key.axis));
            return surface_depth((meters.x + meters.y + meters.z) / 3.0F) && metal::isfinite(height) ? smooth_span(key.low, key.high, height) : 0.0F;
        }
        case geometry_key_code_facing: {
            const float squared_length = metal::length_squared(sample);
            return metal::all(metal::isfinite(sample)) && squared_length > 1e-6F ? smooth_span(key.low, key.high, metal::dot(sample * metal::rsqrt(squared_length), float3(key.axis))) : 0.0F;
        }
        }
    };
    output.write(float4(float3(evaluated()), 1.0F), position);
}
