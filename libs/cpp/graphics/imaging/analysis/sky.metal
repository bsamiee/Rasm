#include <metal_stdlib>

#include "graphics/imaging/analysis/keys.h"
#include "graphics/imaging/analysis/statistics.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr constant uint profile_threads = 256U;
constexpr constant int coarse_step = 4;

template <typename Read, uint... Tap>
inline auto profile_sum(const Read read, metal::integer_sequence<uint, Tap...>) {
    const metal::array<float4, sizeof...(Tap)> samples{{read(Tap)...}};
    return [samples](const auto term) __attribute__((always_inline)) { return (... + term(samples[Tap])); };
}

inline auto neighborhood(const metal::texture2d<float, metal::access::read> mask, const int2 at, const float4 center) -> metal::array<float4, 9> {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const auto [nw, n] = mask.block_read<2, 1>(edge, at, int2(-1, -1));
    const auto [ne, e] = mask.block_read<1, 2>(edge, at, int2(1, -1));
    const auto [s, se] = mask.block_read<2, 1>(edge, at, int2(0, 1));
    const auto [w, sw] = mask.block_read<1, 2>(edge, at, int2(-1, 0));
    return {{nw, n, ne, w, center, e, sw, s, se}};
}

inline auto borders(const metal::array<float4, 9>& samples) -> bool {
    const float4 corners(samples[0].r, samples[2].r, samples[6].r, samples[8].r);
    const float4 sides(samples[1].r, samples[3].r, samples[5].r, samples[7].r);
    return metal::any(corners != samples[4].r) || metal::any(sides != samples[4].r);
}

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

inline auto local_gradient(const metal::texture2d<float, metal::access::read> frame, const int2 position, const int step) -> float {
    const auto sample = [&](const int2 offset) { return sky_lab(clamped(frame, position + offset)); };
    const auto gradient = [&](const int2 axis) {
        const float3 change = sample(axis) - sample(-axis);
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

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(profile_threads)]] void sky_profile(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    constant Sky_profile& settings [[buffer(0)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint3 group_size [[threads_per_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    constexpr uint bins = 64U;
    threadgroup metal::atomic_uint histogram[bins];
    threadgroup ushort2 cumulative[bins];
    threadgroup metal::float2x4 scratch[profile_threads];
    threadgroup metal::float2x4 merged;
    const uint2 extent = texture_extent(frame);
    const uint2 limit = extent - 1U;
    const float2 size = float2(extent);
    const int grad_step = int(metal::max(extent.y / 400U, 1U));
    const uint threads = group_size.x * group_size.y * group_size.z;
    const uint lane = metal::simd_prefix_exclusive_sum(1U);
    const auto counted = [&](const float2 uv, const ushort2 vote) __attribute__((always_inline)) {
        const float luma = sky_lab(frame.read(metal::min(uint2(uv * size), limit))).x;
        const auto tally = [&] { return metal::atomic_fetch_add_explicit(&histogram[uint(metal::saturate(luma) * float(bins - 1U) + 0.5F)], as_type<uint>(vote), metal::memory_order_relaxed); };
        static_cast<void>(metal::isfinite(luma) ? tally() : 0U);
    };
    constexpr uint samples = 4U;
    const auto site = [&](const uint s) { return r2_sample(index * samples + s); };
    each(index, bins, threads, [&](const uint bin) { metal::atomic_store_explicit(&histogram[bin], 0U, metal::memory_order_relaxed); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(0U, samples, 1U, [&](const uint s) { counted(site(s), ushort2(1, 0)); });
    each(0U, 2U, 1U, [&](const uint s) {
        const float2 uv = r2_sample(index * 2U + s + threads * samples);
        counted(float2(uv.x, 0.55F + 0.45F * uv.y), ushort2(0, 1));
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto count = [&](const uint bin) { return metal::atomic_load_explicit(&histogram[bin], metal::memory_order_relaxed); };
    histogram_prefix(wave == 0U ? bins : 0U, lane, count, [&](const uint bin, const uint through) { cumulative[bin] = as_type<ushort2>(through); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const float frame_p95 = float(histogram_rank(bins, 0.95F, [&](const uint at) { return cumulative[at].x; })) / float(bins - 1U);
    const float bot_p90 = float(histogram_rank(bins, 0.90F, [&](const uint at) { return cumulative[at].y; })) / float(bins - 1U);
    const auto classified = [&](const uint tap) __attribute__((always_inline)) {
        const uint2 at = metal::min(uint2(site(tap) * float2(1.0F, settings.band) * size), limit);
        const float3 rgb = sky_color(frame.read(at));
        const float3 lab = present(rgb) ? rgb_to_oklab(rgb) : rgb;
        const bool foliage = rgb.g > 1.04F * metal::max(rgb.r, rgb.b) && lab.y < -0.022F;
        const float gradient = present(lab) && !foliage ? local_gradient(frame, int2(at), grad_step) : NAN;
        const bool cool_day = lab.x >= 0.28F && lab.z <= -0.014F;
        const bool bright_overcast = lab.x >= metal::max(0.84F, frame_p95 - 0.035F) && lab.z <= 0.006F && lab.y <= 0.012F && (lab.x - bot_p90) >= 0.035F;
        const bool warm_sunset = metal::length(lab.yz) >= 0.045F && lab.y >= -0.015F && lab.z >= -0.015F && lab.x >= 0.32F && gradient < 0.055F;
        const bool cool_night = lab.x <= 0.30F && lab.z <= -0.002F && lab.y <= 0.025F && gradient < 0.045F;
        const bool dark_night = lab.x <= 0.14F && lab.z <= 0.003F && metal::abs(lab.y) <= 0.015F && gradient < 0.035F;
        return gradient < 0.085F ? float4(lab, cool_day || bright_overcast || warm_sunset ? 1.0F : -float(cool_night || dark_night)) : float4(0.0F);
    };
    const auto sum = profile_sum(classified, metal::make_integer_sequence<uint, samples>{});
    const auto zero = metal::float2x4(0.0F);
    const uint active = metal::simd_sum(1U);
    const auto subtotal = [](const metal::float2x4 terms) { return metal::float2x4(metal::simd_sum(terms[0]), metal::simd_sum(terms[1])); };
    const auto summed = [&](const auto term) __attribute__((always_inline)) {
        const auto group = subtotal(sum(term));
        each(lane, 1U, 1U, [&](const uint) { scratch[wave] = group; });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        each(wave, 1U, 1U, [&](const uint) {
            const auto partial = fold(lane, waves, active, zero, [&](const uint at, const metal::float2x4 prior) { return prior + scratch[at]; });
            const auto total = subtotal(partial);
            each(lane, 1U, 1U, [&](const uint) { merged = total; });
        });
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
    const float3 std_all = spread(moments(mean_all, mean_all, true)[0], float3(0.14F, 0.055F, 0.065F));
    const auto center = [&](const float4 moment) __attribute__((always_inline)) { return moment.w > 0.0F ? moment.xyz / moment.w : mean_all; };
    const auto fitted = [&] {
        const float3 offset = std_all * float3(0.5F, 0.0F, 0.6F);
        return fold(1U, 3U, 1U, moments(mean_all - offset, mean_all + offset), [&](const uint, const metal::float2x4 prior) { return moments(center(prior[0]), center(prior[1])); });
    };
    const metal::float2x4 third = is_night || chosen_sum.w == 0.0F ? zero : fitted();
    const float3 c0 = center(third[0]);
    const float3 c1 = center(third[1]);
    const bool bimodal = metal::length((c1 - c0) * scale) > 0.095F && metal::min(third[0].w, third[1].w) / total >= 0.10F;
    const metal::float2x4 variance = bimodal ? moments(c0, c1, true) : zero;
    each(index, 2U, threads, [&](const uint mode) {
        const float3 mean = bimodal ? (mode == 0U ? c0 : c1) : mean_all;
        const float3 deviation = bimodal ? spread(variance[int(mode)], float3(0.11F, 0.045F, 0.055F)) : std_all;
        const float2 metadata = mode == 0U ? float2(presence, float(is_night)) : float2(float(bimodal), frame_p95);
        output.write(float4(mean, deviation.x), uint2(2U * mode, 0U));
        output.write(float4(deviation.yz, metadata), uint2(2U * mode + 1U, 0U));
    });
}

[[kernel]] void sky_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> profile [[texture(2)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const auto [first, meta] = profile.block_read<2, 1>(edge, int2(0));
    const float presence = meta.z;
    const bool night = meta.w > 0.5F;
    const float3 rgb = sky_color(frame.read(position));
    const auto keyed = [&](const float4 p0, const float4 p0_meta) {
        const auto [p1, p1_meta] = profile.block_read<2, 1>(edge, int2(2, 0));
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
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> key [[texture(1)]], constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    constexpr uint side = uint(coarse_step) + 2U;
    const int2 base = int2(position) * coarse_step - 1;
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const auto contribution = [](const float like) {
        const float value = metal::isfinite(like) ? like : 0.0F;
        const float high = float(value > 0.45F);
        return float3(value, high * value, high);
    };
    const auto [total, sky, count] = fold_grid(uint2(side / 2U, side), float3(0.0F), [&](const uint2 tap, const float3 held) {
        const auto [left, right] = key.block_read<2, 1>(edge, base + int2(tap) * int2(2, 1));
        return held + contribution(left.r) + contribution(right.r);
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
    const uint length = across ? extent.x : extent.y;
    const float adjacent = metal::powr(sweep.retention, 1.0F / float(metal::max(length - 1U, 1U)));
    const auto at = [&](const uint step) {
        const uint2 cell(reverse ? length - 1U - step : step, oriented.y);
        return across ? cell : cell.yx;
    };
    static_cast<void>(fold(0U, oriented.x == 0U ? length : 0U, 1U, 0.0F, [&](const uint step, const float carry) {
        const uint2 cell = at(step);
        const float2 sample(mask.read(cell).r, reached.read(cell).r);
        const auto [m, prior] = metal::select(float2(0.0F), sample, metal::isfinite(sample));
        const float seeded = cell.y == 0U ? metal::max(prior, m) : prior;
        const float next = metal::max(seeded, metal::min(carry * adjacent, m));
        output.write(float4(float3(next), 1.0F), cell);
        return next;
    }));
}

[[kernel]] void sky_matte(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> key [[texture(2)]],
    metal::texture2d<float> reached [[texture(3)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position(origin);
    const uint2 extent = texture_extent(key);
    const int2 limit = int2(extent) - 1;
    const int2 center = int2(position);
    const int2 coarse_limit = int2(texture_extent(reached)) - 1;
    const auto coarse = [&](const int2 pixel) { return metal::clamp(pixel / coarse_step, int2(0), coarse_limit); };
    const float2 coarse_site = (float2(position) + 0.5F) / float(coarse_step);
    const float3 color_p = sky_color(frame.read(position));
    const float4 key_val = key.read(position);
    const float like_p = key_val.r;
    const float connected_here = reached.sample(linear, coarse_site).r;
    const auto coverage = [&] {
        const float luma = rec709_luma(color_p);
        const auto visible = [&](const int2 target, const float3 color, const int radius) {
            const float other = rec709_luma(color);
            const float low = metal::min(luma, other) - 0.08F;
            const float high = metal::max(luma, other) + 0.08F;
            const uint spans = radius >= 4 ? uint((radius + 1) / 2) : 1U;
            const auto unobstructed = [&](const uint step, const bool) {
                const int2 at = center + ((target - center) * int(step)) / int(spans);
                const float y = rec709_luma(sky_color(frame.read(uint2(at))));
                return y >= low && y <= high;
            };
            return fold(1U, spans, 1U, metal::isfinite(other), unobstructed, [](const bool clear) { return clear; });
        };
        constexpr metal::array<float2, 8> pocket_offsets{
            {float2(0.0F, -0.04F), float2(0.0F, -0.09F), float2(0.0F, -0.16F), float2(0.0F, -0.25F), float2(0.0F, -0.38F), float2(0.0F, -0.55F), float2(-0.06F, -0.12F), float2(0.06F, -0.12F)}
        };
        const float above_reach = fold(0U, uint(pocket_offsets.size()), 1U, connected_here, [&](const uint tap, const float held) {
            return metal::max(held, reached.sample(linear, coarse_site + pocket_offsets[tap] * (float2(extent) / float(coarse_step))).r);
        });
        const float above_gate = smootherstep(0.45F, 0.80F, above_reach);
        const auto pocket = [&](const float4 sample) { return sample.b * smootherstep(0.72F, 0.90F, sample.r) * above_gate; };
        constexpr metal::array<int2, 8> directions{{int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1), int2(1, 1), int2(-1, 1), int2(1, -1), int2(-1, -1)}};
        const float local_reach = fold(0U, 4U, 1U, connected_here, [&](const uint tap, const float held) {
            const int2 nc = metal::clamp(coarse(center) - directions[tap], int2(0), coarse_limit);
            const int2 np = metal::clamp(nc * coarse_step + coarse_step / 2, int2(0), limit);
            return visible(np, sky_color(frame.read(uint2(np))), coarse_step) ? metal::max(held, reached.read(uint2(nc)).r) : held;
        });
        struct Ring {
            int radius;
            float weight;
        };
        constexpr metal::array<Ring, 5> rings{{{1, 1.4F}, {2, 1.0F}, {5, 0.50F}, {10, 0.20F}, {16, 0.07F}}};
        const auto blended = [&](const float4 sky, const float4 ground) -> float {
            const float gate = smootherstep(0.18F, 0.52F, metal::max3(local_reach, pocket(key_val), smootherstep(0.02F, 0.18F, sky.w)));
            const float3 sky_col = sky.w > 1e-4F ? sky.xyz / sky.w : color_p;
            const float3 fg_col = ground.w > 1e-4F ? ground.xyz / ground.w : float3(0.0F);
            const float3 span = sky_col - fg_col;
            const float3 offset = color_p - fg_col;
            const float span_sq = metal::length_squared(span);
            const float proj = metal::saturate(safe_div(metal::dot(offset, span), span_sq));
            const float perp = metal::length(offset - proj * span) / metal::sqrt(metal::max(span_sq, 1e-8F));
            const float on_line = 1.0F - smootherstep(0.28F, 0.68F, perp);
            const float has_both = smootherstep(0.01F, 0.12F, sky.w) * smootherstep(0.01F, 0.12F, ground.w) * smootherstep(0.0004F, 0.0025F, span_sq);
            return metal::saturate(metal::mix(like_p, proj, has_both * on_line) * gate);
        };
        const auto ring_samples = [&](const uint ring, const metal::float2x4 prior) {
            const auto band = rings[ring];
            return fold(0U, uint(directions.size()), 1U, prior, [&](const uint tap, const metal::float2x4 held) {
                const int2 step = directions[tap];
                const int diag_r = metal::all(step != 0) ? metal::max((band.radius * 7) / 10, 1) : band.radius;
                const int2 q = metal::clamp(center + step * diag_r, int2(0), limit);
                const float3 color_q = sky_color(frame.read(uint2(q)));
                const auto weighted = [&] {
                    const float4 sample = key.read(uint2(q));
                    const float reach = metal::max(reached.read(uint2(coarse(q))).r, pocket(sample));
                    const float sky = band.weight * smootherstep(0.75F, 0.94F, sample.r) * smootherstep(0.35F, 0.70F, reach);
                    const float similarity = metal::exp(-metal::length_squared(color_p - color_q) * 5.0F);
                    const float ground = band.weight * (1.0F - smootherstep(0.02F, 0.18F, sample.r)) * (0.20F + 0.80F * similarity);
                    return metal::float2x4(float4(color_q * sky, sky), float4(color_q * ground, ground));
                };
                return visible(q, color_q, band.radius) ? held + weighted() : held;
            });
        };
        const metal::float2x4 first = fold(0U, 2U, 1U, metal::float2x4(0.0F), ring_samples);
        const metal::float2x4 sums = fold(2U, uint(rings.size()), 1U, first, ring_samples, [](const metal::float2x4 held) { return !(held[0].w >= 0.18F && held[1].w >= 0.12F); });
        return blended(sums[0], sums[1]);
    };

    const bool solid = like_p == 0.0F || (like_p == 1.0F && connected_here >= 0.8F);
    const auto matte = [&] { return float4(solid && !borders(neighborhood(key, center, key_val)) ? like_p : coverage(), rgb_to_oklab(color_p)); };
    output.write(present(color_p) ? matte() : float4(0.0F), position);
}

[[kernel]] void sky_refine(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> matte [[texture(2)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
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
            const auto [sum, weights] = fold_grid(uint2(3U), float2(0.0F), [&](const uint2 tap, const float2 held) {
                const float2 point = float2(center + int2(tap) - 1) + 0.5F;
                const float4 value = samples[3U * tap.y + tap.x];
                const float3 delta = value.gba - lab;
                const float color_sq = metal::dot(delta * delta, float3(1.0F, 6.0F, 6.0F));
                const float weight = metal::exp(-color_sq / 0.00045F) / (1.0F + 0.5F * metal::distance_squared(site, point));
                return held + float2(value.r * weight, weight);
            });
            return weights > 0.0F ? metal::saturate(sum / weights) : alpha;
        };
        return borders(samples) ? bilateral() : alpha;
    };
    const float value = pixel.a > 0.0F && present(pixel) ? refined() : 0.0F;
    output.write(float4(float3(value), 1.0F), position);
}
