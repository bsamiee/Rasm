#include "graphics/imaging/analysis/statistics.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [SAMPLES]

auto inside(const Sample_region region, const uint2 position) -> bool {
    const int2 at = int2(position);
    return metal::all(at >= int2(region.left, region.top) && at < int2(region.right, region.bottom));
}

template <typename Samples>
auto sampled(const metal::texture2d<float, metal::access::read> source, const Samples samples, const uint2 position) -> float4 {
    const float4 texel = source.read(position);
    const float4 color = metal::select(texel, unpremultiply(texel, Alpha_association::stored), bool4(samples.stored));
    return metal::select(float4(0.0F), color, bool4(inside(samples.region, position)));
}

// --- [SCOPES]

auto cell(const float2 place, const int2 plot, const bool present) -> float4 {
    const float2 at = metal::floor(place * float2(plot));
    return float4(metal::select(-1.0F, at.y * float(plot.x) + at.x, metal::all(bool2(present) && at >= 0.0F && at < float2(plot))), float3(0.0F));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void luminance_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                  metal::texture2d<float, metal::access::read> source [[texture(1)]],
                                  constant Luminance_samples& parameters [[buffer(0)]],
                                  const uint2 position [[thread_position_in_grid]]) {
    const float4 color = sampled(source, parameters, position);
    const float level = metal::select(metal::dot(color.rgb, float3(parameters.weights)), metal::max3(color.r, color.g, color.b), parameters.greatest != 0);
    const float measured = parameters.logarithmic != 0 ? metal::log2(metal::max(level, parameters.floor)) : level;
    const bool4 covered = bool4(color.a > 0.0F && metal::isfinite(level));
    output.write(metal::select(float4(float3(parameters.uncovered), 0.0F), float4(float3(measured), 1.0F), covered), position);
}

[[kernel]] void color_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> source [[texture(1)]],
                              constant Color_samples& parameters [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const float4 color = sampled(source, parameters, position);
    output.write(metal::select(float4(0.0F), float4(color.rgb, 1.0F), bool4(metal::all(bool4(color.a > 0.0F) && metal::isfinite(color)))), position);
}

[[kernel]] void statistic_texel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> values [[texture(1)]],
                                constant Statistic_texel& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const float4 low = values.read(uint2(0, 0));
    const float4 high = values.read(uint2(1, 0));
    const float4 mean = metal::select(float4(0.0F), float4(low.rgb / low.a, low.a), bool4(low.a > 0.0F));
    const float4 extreme = float4(metal::select(low.rgb, high.rgb, bool3(parameters.reduced == reduction_maximum)), high.a);
    output.write(metal::select(extreme, mean, bool4(parameters.reduced == reduction_mean)), position);
}

[[kernel]] void texture_digest(const metal::texture2d<float, metal::access::read> source [[texture(0)]],
                               device metal::atomic_uint* digest [[buffer(0)]],
                               const uint2 position [[thread_position_in_grid]],
                               const uint lane [[thread_index_in_simdgroup]],
                               const uint group [[simdgroup_index_in_threadgroup]],
                               const uint groups [[simdgroups_per_threadgroup]]) {
    threadgroup uint4 partials[32];
    const uint4 place = pcg(uint4(position, source.get_width(), source.get_height()));
    const uint4 partial = metal::simd_sum(pcg(as_type<uint4>(source.read(position)) ^ place));
    if (lane == 0U) {
        partials[group] = partial;
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    if (group == 0U) {
        const uint4 sum = metal::simd_sum(lane < groups ? partials[lane] : uint4(0U));
        if (lane == 0U) {
            [&](const auto... word) { (metal::atomic_fetch_add_explicit(&digest[word], sum[word], metal::memory_order_relaxed), ...); }(0U, 1U, 2U, 3U);
        }
    }
}

[[kernel]] void metering_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                 metal::texture2d<float, metal::access::read> levels [[texture(1)]],
                                 metal::texture2d<float, metal::access::read> bounds [[texture(2)]],
                                 constant Metering_samples& parameters [[buffer(0)]],
                                 const uint2 position [[thread_position_in_grid]]) {
    const float4 level = levels.read(position);
    const bool kept = metal::all(bool3(level.a > 0.0F, level.x >= bounds.read(uint2(0, 0)).x, level.x <= bounds.read(uint2(1, 0)).x));
    const float weight = float(kept) * metal::select(parameters.border, 1.0F, inside(parameters.center, position));
    output.write(float4(float3(metal::log2(metal::max(level.x, parameters.floor))), 1.0F) * weight, position);
}

[[kernel]] void clipping_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                 metal::texture2d<float, metal::access::read> source [[texture(1)]],
                                 constant Clipping_samples& parameters [[buffer(0)]],
                                 const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const bool3 hit = metal::select(color.rgb < parameters.level, color.rgb >= parameters.level, bool3(parameters.above));
    output.write(float4(float3(hit), 1.0F) * float(color.a > 0.0F), position);
}

[[kernel]] void palette_labels(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                               metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                               metal::texture2d<float, metal::access::read> means [[texture(2)]],
                               constant rasm_metal_grid_origin& origin [[buffer(1)]],
                               const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float4 color = colors.read(position);
    const auto closer = [&](const float2 nearest, const uint entry) {
        const float4 mean = means.read(uint2(entry, 0));
        const float2 candidate = float2(float(entry), metal::distance_squared(color.rgb, mean.rgb));
        return metal::select(nearest, candidate, bool2(mean.a > 0.0F && candidate.y < nearest.y));
    };
    const auto closest = [&](const auto& self, const float2 nearest, const uint entry) -> float2 { return entry < means.get_width() ? self(self, closer(nearest, entry), entry + 1U) : nearest; };
    const float label = closest(closest, float2(-1.0F, INFINITY), metal::select(means.get_width(), 0U, color.a > 0.0F)).x;
    const float2 place = (float2(position) + 0.5F) / float2(output.get_width(), output.get_height());
    output.write(float4(label, float3(place, 1.0F) * float(label >= 0.0F)), position);
}

[[kernel]] void lighting_levels(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> sample [[texture(1)]],
                                constant Lighting_levels& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const float4 color = sample.read(position);
    const float level = metal::max(metal::dot(color.rgb, float3(parameters.weights)), parameters.floor);
    const float covered = float(color.a > 0.0F);
    output.write(float4(level * covered, level, 0.0F, covered), position);
}

[[kernel]] void lighting_gradients(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                   metal::texture2d<float, metal::access::read> levels [[texture(1)]],
                                   metal::texture2d<float, metal::access::read> across [[texture(2)]],
                                   metal::texture2d<float, metal::access::read> down [[texture(3)]],
                                   constant Lighting_gradients& parameters [[buffer(0)]],
                                   const uint2 position [[thread_position_in_grid]]) {
    const float covered = levels.read(position).a;
    const float2 gradient = float2(across.read(position).y, down.read(position).y);
    const float2 slope = metal::abs(gradient);
    const float3 moment = parameters.steepest != 0 ? float3(metal::max(slope.x, slope.y)) : [&](const float magnitude) { return magnitude * float3(gradient, magnitude); }(metal::length(gradient));
    output.write(metal::select(float4(0.0F), covered * float4(moment, 1.0F), bool4(covered > 0.0F)), position);
}

[[kernel]] void lighting_band(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> sample [[texture(1)]],
                              metal::texture2d<float, metal::access::read> levels [[texture(2)]],
                              metal::texture2d<float, metal::access::read> ranks [[texture(3)]],
                              constant Lighting_band& parameters [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const float4 level = levels.read(position);
    const float2 band = metal::max(float2(ranks.read(uint2(uint(parameters.low), 0)).x, ranks.read(uint2(uint(parameters.high), 0)).x), parameters.floor);
    const bool banded = metal::all(bool3(level.a > 0.0F, level.y >= band.x, level.y <= band.y));
    const float weight = metal::select(0.0F, metal::select(1.0F, level.y - band.x, parameters.lifted != 0), banded);
    const float3 shown = parameters.placed != 0 ? float3(device_point(position, float2(output.get_width(), output.get_height())), 0.0F) : sample.read(position).rgb;
    output.write(float4(shown, 1.0F) * weight, position);
}

[[kernel]] void histogram_accumulate(metal::texture2d<float, metal::access::read> source [[texture(0)]],
                                     constant Histogram_parameters& parameters [[buffer(0)]],
                                     constant rasm_metal_grid_origin& origin [[buffer(1)]],
                                     device metal::atomic_uint* bins [[buffer(2)]],
                                     const uint2 within [[thread_position_in_grid]],
                                     const uint index [[thread_index_in_threadgroup]],
                                     const uint2 size [[threads_per_threadgroup]]) {
    const float4 color = source.read(grid_position(within, origin));
    const float4 levels = float4(color.rgb, metal::dot(color.rgb, float3(parameters.luminance)));
    const float4 stops = metal::min(levels, 1.0F) + metal::log2(metal::max(levels, 1.0F));
    const bool4 counted = bool4(color.a > 0.0F) && !metal::isnan(levels);
    const uint4 slots = uint4(metal::select(float4(0.0F), metal::clamp(stops * float(parameters.bins_per_stop), 0.0F, float(parameters.bins - 1U)), counted));
    const uint stride = parameters.bins;
    const uint4 indices = uint4(0U, 1U, 2U, 3U) * stride + slots;
    const auto accumulate = [&](const auto histogram) {
        const auto tally = [&](const uint plane) {
            if (counted[plane]) {
                metal::atomic_fetch_add_explicit(&histogram[indices[plane]], 1U, metal::memory_order_relaxed);
            }
        };
        tally(0U);
        tally(1U);
        tally(2U);
        tally(3U);
    };
    if (stride > 0U && stride <= 256U) {
        threadgroup metal::atomic_uint local_bins[4U * 256U];
        const uint count = 4U * stride;
        const uint lanes = size.x * size.y;
        for (uint bin = index; bin < count; bin += lanes) {
            metal::atomic_store_explicit(&local_bins[bin], 0U, metal::memory_order_relaxed);
        }
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        accumulate(local_bins);
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        for (uint bin = index; bin < count; bin += lanes) {
            const uint tally = metal::atomic_load_explicit(&local_bins[bin], metal::memory_order_relaxed);
            if (tally != 0U) {
                metal::atomic_fetch_add_explicit(&bins[bin], tally, metal::memory_order_relaxed);
            }
        }
    } else if (stride > 256U) {
        accumulate(bins);
    }
}

[[kernel]] void histogram_counts(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                 constant rasm_metal_grid_origin& origin [[buffer(1)]],
                                 const device uint* bins [[buffer(2)]],
                                 const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const uint4 slots = uint4(0U, 1U, 2U, 3U) * output.get_width() + position.x;
    output.write(float4(uint4(bins[slots.x], bins[slots.y], bins[slots.z], bins[slots.w])), position);
}

[[kernel]] void waveform(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                         metal::texture2d<float, metal::access::read> source [[texture(1)]],
                         constant Waveform_parameters& parameters [[buffer(0)]],
                         const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const float4 levels = metal::select(float4(NAN), float4(color.rgb, metal::dot(color.rgb, float3(parameters.luminance))), bool4(color.a > 0.0F));
    const float column = float(position.x * uint(parameters.width) / source.get_width());
    const float4 rows = metal::clamp(metal::floor(levels * float(parameters.height)), 0.0F, float(parameters.height - 1));
    output.write(metal::select(rows * float(parameters.width) + column, float4(-1.0F), metal::isnan(levels)), position);
}

[[kernel]] void vectorscope(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> source [[texture(1)]],
                            constant Vectorscope_parameters& parameters [[buffer(0)]],
                            const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const float2 chroma = (transform(parameters.to_ypbpr) * float4(color.rgb, 1.0F)).yz;
    output.write(cell((chroma + parameters.reach) / (2.0F * parameters.reach), int2(parameters.width, parameters.height), color.a > 0.0F), position);
}

[[kernel]] void chromaticity(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> source [[texture(1)]],
                             constant Chromaticity_parameters& parameters [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const float3 xyz = (transform(parameters.to_xyz) * float4(color.rgb, 1.0F)).xyz;
    const float total = xyz.x + xyz.y + xyz.z;
    output.write(cell(xyz.xy / total, int2(parameters.width, parameters.height), color.a > 0.0F && total > 0.0F), position);
}

[[kernel]] void chart_patches(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> source [[texture(1)]],
                              constant Chart_patches& parameters [[buffer(0)]],
                              constant rasm_metal_grid_origin& origin [[buffer(1)]],
                              const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const uint2 grid = uint2(uint(parameters.columns), output.get_width() / uint(parameters.columns));
    const uint2 taps = uint2(uint(parameters.taps_across), uint(parameters.taps_down));
    const float2 sides = float2(parameters.sides);
    const float2 center = (float2(position.x % grid.x, position.x / grid.x) + 0.5F) / float2(grid);
    const float2 extent = float2(source.get_width(), source.get_height());
    const metal::float4x4 homography = transform(parameters.homography);
    const float4 first = homography * float4(center + (0.5F - float2(taps) / 2.0F) / sides, 0.0F, 1.0F);
    const metal::float2x4 stride = metal::float2x4(homography[0] / sides.x, homography[1] / sides.y);
    const auto tapped = [&](const uint2 tap) {
        const float4 mapped = metal::fma(float4(float(tap.y)), stride[1], metal::fma(float4(float(tap.x)), stride[0], first));
        const float2 point = metal::fast::divide(mapped.xy, mapped.ww);
        const bool present = metal::all(point >= 0.0F && point < extent);
        return float4(source.read(uint2(metal::select(float2(0.0F), point, bool2(present)))).rgb, float(present));
    };
    const auto compensated = [](const metal::float2x4 total, const float4 tap) {
        const float4 value = tap - total[1];
        const float4 next = total[0] + value;
        const bool4 present = bool4(tap.a > 0.0F);
        return metal::float2x4(metal::select(total[0], next, present), metal::select(total[1], (next - total[0]) - value, present));
    };
    const auto summed = [&](const auto& self, const metal::float2x4 total, const uint2 tap) -> metal::float2x4 {
        const uint2 next = metal::select(tap + uint2(1U, 0U), uint2(0U, tap.y + 1U), bool2(tap.x + 1U >= taps.x));
        return tap.y < taps.y ? self(self, compensated(total, tapped(tap)), next) : total;
    };
    const float4 sum = summed(summed, metal::float2x4(0.0F), uint2(0U))[0];
    output.write(float4(sum.rgb / metal::max(sum.a, 1.0F), sum.a), position);
}
