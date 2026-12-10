#include "metal/shaders/compute/analysis/statistics.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/shader_types.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [SAMPLES]

auto inside(const Sample_region region, const uint2 position) -> bool {
    const int2 at = int2(position);
    return at.x >= region.left && at.x < region.right && at.y >= region.top && at.y < region.bottom;
}

auto sampled(const float4 texel, const uint32_t stored) -> float4 { return stored != 0 ? unassociated(texel) : texel; }

// --- [REDUCTIONS]

auto reduced(const Reduction reduction, const metal::texture2d<float, metal::access::read> values) -> float4 {
    switch (reduction) {
    case reduction_mean: {
        const float4 sums = values.read(uint2(0, 0));
        return sums.a > 0.0F ? float4(sums.rgb / sums.a, sums.a) : float4(0.0F);
    }
    case reduction_minimum:
        return float4(values.read(uint2(0, 0)).rgb, values.read(uint2(1, 0)).a);
    case reduction_maximum:
        return values.read(uint2(1, 0));
    }
}

// --- [SCOPES]

auto cell(const float2 place, const int2 plot) -> float {
    const float2 at = metal::floor(place * float2(plot));
    return metal::all(at >= 0.0F) && metal::all(at < float2(plot)) ? at.y * float(plot.x) + at.x : -1.0F;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void luminance_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                  metal::texture2d<float, metal::access::read> source [[texture(1)]],
                                  constant Luminance_samples& parameters [[buffer(0)]],
                                  const uint2 position [[thread_position_in_grid]]) {
    const float4 uncovered = float4(float3(parameters.uncovered), 0.0F);
    if (!inside(parameters.region, position)) {
        output.write(uncovered, position);
        return;
    }
    const float4 color = sampled(source.read(position), parameters.stored);
    const float level = parameters.greatest != 0 ? metal::max3(color.r, color.g, color.b) : metal::dot(color.rgb, float3(parameters.weights));
    if (!(color.a > 0.0F && metal::isfinite(level))) {
        output.write(uncovered, position);
        return;
    }
    const float measured = parameters.logarithmic != 0 ? metal::log2(metal::max(level, parameters.floor)) : level;
    output.write(float4(float3(measured), 1.0F), position);
}

[[kernel]] void color_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> source [[texture(1)]],
                              constant Color_samples& parameters [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const float4 color = inside(parameters.region, position) ? sampled(source.read(position), parameters.stored) : float4(0.0F);
    output.write(color.a > 0.0F && metal::all(metal::isfinite(color)) ? float4(color.rgb, 1.0F) : float4(0.0F), position);
}

[[kernel]] void statistic_texel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> values [[texture(1)]],
                                constant Statistic_texel& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    output.write(reduced(parameters.reduced, values), position);
}

[[kernel]] void texture_digest(const metal::texture2d<float, metal::access::read> source [[texture(0)]],
                               device metal::atomic_uint* digest [[buffer(0)]],
                               const uint2 position [[thread_position_in_grid]],
                               const uint index [[thread_index_in_threadgroup]]) {
    threadgroup metal::atomic_uint sums[4];
    if (index == 0U) {
        for (uint lane = 0; lane < 4U; ++lane) {
            metal::atomic_store_explicit(&sums[lane], 0U, metal::memory_order_relaxed);
        }
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const uint4 place = pcg4d(uint4(position, source.get_width(), source.get_height()));
    const uint4 sum = metal::simd_sum(pcg4d(as_type<uint4>(source.read(position)) ^ place));
    if (metal::simd_is_first()) {
        for (uint lane = 0; lane < 4U; ++lane) {
            metal::atomic_fetch_add_explicit(&sums[lane], sum[lane], metal::memory_order_relaxed);
        }
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    if (index == 0U) {
        for (uint lane = 0; lane < 4U; ++lane) {
            metal::atomic_fetch_add_explicit(&digest[lane], metal::atomic_load_explicit(&sums[lane], metal::memory_order_relaxed), metal::memory_order_relaxed);
        }
    }
}

[[kernel]] void metering_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                 metal::texture2d<float, metal::access::read> levels [[texture(1)]],
                                 metal::texture2d<float, metal::access::read> bounds [[texture(2)]],
                                 constant Metering_samples& parameters [[buffer(0)]],
                                 const uint2 position [[thread_position_in_grid]]) {
    const float4 level = levels.read(position);
    const bool kept = level.a > 0.0F && level.x >= bounds.read(uint2(0, 0)).x && level.x <= bounds.read(uint2(1, 0)).x;
    const float weight = kept ? (inside(parameters.center, position) ? 1.0F : parameters.border) : 0.0F;
    output.write(weight == 0.0F ? float4(0.0F) : float4(float3(metal::log2(metal::max(level.x, parameters.floor)) * weight), weight), position);
}

[[kernel]] void clipping_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                 metal::texture2d<float, metal::access::read> source [[texture(1)]],
                                 constant Clipping_samples& parameters [[buffer(0)]],
                                 const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const bool3 hit = parameters.above != 0 ? color.rgb >= parameters.level : color.rgb < parameters.level;
    output.write(color.a > 0.0F ? float4(metal::select(float3(0.0F), float3(1.0F), hit), 1.0F) : float4(0.0F), position);
}

[[kernel]] void palette_labels(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                               metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                               metal::texture2d<float, metal::access::read> means [[texture(2)]],
                               constant rasm_metal_grid_origin& origin [[buffer(1)]],
                               const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float4 color = colors.read(position);
    const float4 unlabelled = float4(-1.0F, 0.0F, 0.0F, 0.0F);
    if (!(color.a > 0.0F)) {
        output.write(unlabelled, position);
        return;
    }
    float nearest = INFINITY;
    float label = -1.0F;
    for (uint entry = 0; entry < means.get_width(); ++entry) {
        const float4 mean = means.read(uint2(entry, 0));
        const float distance = metal::distance_squared(color.rgb, mean.rgb);
        const bool closer = mean.a > 0.0F && distance < nearest;
        label = closer ? float(entry) : label;
        nearest = closer ? distance : nearest;
    }
    output.write(label >= 0.0F ? float4(label, (float2(position) + 0.5F) / float2(output.get_width(), output.get_height()), 1.0F) : unlabelled, position);
}

[[kernel]] void lighting_levels(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> sample [[texture(1)]],
                                constant Lighting_levels& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const float4 color = sample.read(position);
    const float level = metal::max(metal::dot(color.rgb, float3(parameters.weights)), parameters.floor);
    const float covered = color.a > 0.0F ? 1.0F : 0.0F;
    output.write(float4(level * covered, level, 0.0F, covered), position);
}

[[kernel]] void lighting_gradients(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                   metal::texture2d<float, metal::access::read> levels [[texture(1)]],
                                   metal::texture2d<float, metal::access::read> across [[texture(2)]],
                                   metal::texture2d<float, metal::access::read> down [[texture(3)]],
                                   constant Lighting_gradients& parameters [[buffer(0)]],
                                   const uint2 position [[thread_position_in_grid]]) {
    const float covered = levels.read(position).a;
    if (!(covered > 0.0F)) {
        output.write(float4(0.0F), position);
        return;
    }
    const float2 gradient = float2(across.read(position).y, down.read(position).y);
    if (parameters.steepest != 0) {
        const float2 slope = metal::abs(gradient);
        output.write(float4(float3(covered * metal::max(slope.x, slope.y)), covered), position);
        return;
    }
    const float magnitude = metal::length(gradient);
    output.write(covered * float4(magnitude * gradient, magnitude * magnitude, 1.0F), position);
}

[[kernel]] void lighting_band(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> sample [[texture(1)]],
                              metal::texture2d<float, metal::access::read> levels [[texture(2)]],
                              metal::texture2d<float, metal::access::read> ranks [[texture(3)]],
                              constant Lighting_band& parameters [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const float4 level = levels.read(position);
    const float bottom = metal::max(ranks.read(uint2(int2(parameters.low, 0))).x, parameters.floor);
    const float top = metal::max(ranks.read(uint2(int2(parameters.high, 0))).x, parameters.floor);
    const bool banded = level.a > 0.0F && level.y >= bottom && level.y <= top;
    const float weight = banded ? (parameters.lifted != 0 ? level.y - bottom : 1.0F) : 0.0F;
    if (weight == 0.0F) {
        output.write(float4(0.0F), position);
        return;
    }
    const float3 value = parameters.placed != 0 ? float3(device_point(position, float2(output.get_width(), output.get_height())), 0.0F) : sample.read(position).rgb;
    output.write(float4(value * weight, weight), position);
}

[[kernel]] void histogram_accumulate(metal::texture2d<float, metal::access::read> source [[texture(0)]],
                                     constant Histogram_parameters& parameters [[buffer(0)]],
                                     constant rasm_metal_grid_origin& origin [[buffer(1)]],
                                     device metal::atomic_uint* bins [[buffer(2)]],
                                     const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    if (position.x >= source.get_width() || position.y >= source.get_height()) {
        return;
    }
    const float4 color = source.read(position);
    if (!(color.a > 0.0F)) {
        return;
    }
    const float4 levels = float4(color.rgb, metal::dot(color.rgb, float3(parameters.luminance)));
    const float last = float(parameters.bins_per_stop * (parameters.top_stop + 1));
    const float4 mapped = metal::clamp((metal::min(levels, float4(1.0F)) + metal::log2(metal::max(levels, float4(1.0F)))) * float(parameters.bins_per_stop), float4(0.0F), float4(last));
    const uint stride = parameters.bins;
    for (uint plane = 0U; plane < 4U; ++plane) {
        if (!metal::isnan(levels[plane])) {
            const uint bin = metal::min(uint(metal::floor(mapped[plane])), stride - 1U);
            metal::atomic_fetch_add_explicit(&bins[plane * stride + bin], 1U, metal::memory_order_relaxed);
        }
    }
}

[[kernel]] void histogram_counts(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                 constant uint& stride [[buffer(0)]],
                                 constant rasm_metal_grid_origin& origin [[buffer(1)]],
                                 const device uint* bins [[buffer(2)]],
                                 const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const uint bin = position.x;
    output.write(float4(uint4(bins[bin], bins[bin + stride], bins[bin + 2U * stride], bins[bin + 3U * stride])), position);
}

[[kernel]] void waveform(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                         metal::texture2d<float, metal::access::read> source [[texture(1)]],
                         constant Waveform_parameters& parameters [[buffer(0)]],
                         const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const float4 levels = float4(color.rgb, metal::dot(color.rgb, float3(parameters.luminance)));
    const float column = float(position.x * uint(parameters.width) / source.get_width());
    const float4 rows = metal::clamp(metal::floor(levels * float(parameters.height)), float4(0.0F), float4(float(parameters.height - 1)));
    output.write(color.a > 0.0F ? metal::select(rows * float(parameters.width) + column, float4(-1.0F), metal::isnan(levels)) : float4(-1.0F), position);
}

[[kernel]] void vectorscope(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> source [[texture(1)]],
                            constant Vectorscope_parameters& parameters [[buffer(0)]],
                            const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const float3 ypbpr = (transform(parameters.to_ypbpr) * float4(color.rgb, 1.0F)).xyz;
    output.write(float4(color.a > 0.0F ? cell((ypbpr.yz + parameters.reach) / (2.0F * parameters.reach), int2(parameters.width, parameters.height)) : -1.0F, 0.0F, 0.0F, 0.0F), position);
}

[[kernel]] void chromaticity(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> source [[texture(1)]],
                             constant Chromaticity_parameters& parameters [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const float3 xyz = (transform(parameters.to_xyz) * float4(color.rgb, 1.0F)).xyz;
    const float total = xyz.x + xyz.y + xyz.z;
    output.write(float4(color.a > 0.0F && total > 0.0F ? cell(xyz.xy / total, int2(parameters.width, parameters.height)) : -1.0F, 0.0F, 0.0F, 0.0F), position);
}

[[kernel]] void chart_patches(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> source [[texture(1)]],
                              constant Chart_patches& parameters [[buffer(0)]],
                              constant rasm_metal_grid_origin& origin [[buffer(1)]],
                              const uint2 within [[thread_position_in_grid]]) {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const uint2 position = grid_position(within, origin);
    const uint2 grid = uint2(uint(parameters.columns), output.get_width() / uint(parameters.columns));
    const float2 center = (float2(position.x % grid.x, position.x / grid.x) + 0.5F) / float2(grid);
    const float2 extent = float2(source.get_width(), source.get_height());
    const float2 half_taps = float2(parameters.taps_across, parameters.taps_down) / 2.0F;
    const float2 sides = float2(parameters.sides);
    const metal::float4x4 homography = transform(parameters.homography);
    float3 sum = float3(0.0F);
    float3 correction = float3(0.0F);
    uint taps = 0U;
    for (int row = 0; row < parameters.taps_down; ++row) {
        for (int column = 0; column < parameters.taps_across; ++column) {
            const float2 tap = center + (float2(column, row) + 0.5F - half_taps) / sides;
            const float4 mapped = homography * float4(tap, 0.0F, 1.0F);
            const float2 point = mapped.xy / mapped.w;
            if (metal::all(point >= 0.0F) && metal::all(point < extent)) {
                const float3 value = source.read(uint2(point)).rgb - correction;
                const float3 next = sum + value;
                correction = (next - sum) - value;
                sum = next;
                ++taps;
            }
        }
    }
    output.write(taps > 0U ? float4(sum / float(taps), float(taps)) : float4(0.0F), position);
}
