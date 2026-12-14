#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/sampling.h"
#include "simulation/particle_flow.h"
#include "visualization/comparison.h"
#include "visualization/visualization.h"

#pragma METAL fp math_mode(relaxed)

using namespace metal;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto heat_value(const texture2d<float, access::read> field, const float2 at, const float fallback) -> float {
    const int2 corner = int2(floor(at));
    const int2 limit = int2(uint2(field.get_width(), field.get_height())) - 1;
    const float2 f = fract(at);
    const auto tap = [&](const int2 index, const float weight) {
        const float v = field.read(uint2(clamp(corner + index, 0, limit))).r;
        return abs(v) < INFINITY ? float2(v * weight, weight) : float2(0.0F);
    };
    const float2 sum = tap(int2(0, 0), (1.0F - f.x) * (1.0F - f.y)) + tap(int2(1, 0), f.x * (1.0F - f.y)) + tap(int2(0, 1), (1.0F - f.x) * f.y) + tap(int2(1, 1), f.x * f.y);
    return sum.y > 0.0F ? sum.x / sum.y : fallback;
}

static inline auto lic_heading(const texture2d<float> field, const float2 at, const float2 previous, const float sense, const bool axis) -> float2 {
    const float2 v = particle_flow_sample(field, at).xy;
    const float magnitude = length_squared(v);
    const float orientation = axis && any(previous != 0.0F) ? (dot(v, previous) < 0.0F ? -1.0F : 1.0F) : sense;
    return select(float2(0.0F), v * (fast::rsqrt(magnitude + FLT_MIN) * orientation), bool2(isfinite(magnitude) && magnitude > 1e-12F));
}

static inline auto viz_noise(const float2 sample, const uint seed) -> float {
    const float2 shifted = sample + float2(0.5F);
    const int2 base = int2(floor(shifted));
    const float2 f = fract(shifted);
    const auto at = [&](const int2 offset) { return unit_draws(pcg(uint3(as_type<uint2>(base + offset), seed))).x; };
    return mix(mix(at(int2(0, 0)), at(int2(1, 0)), f.x), mix(at(int2(0, 1)), at(int2(1, 1)), f.x), f.y);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] auto image_compare(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float> first [[texture(1)]],
    const texture2d<float> second [[texture(2)]],
    const constant float4* const configuration [[buffer(0)]],
    const constant float4* const ramp [[buffer(1)]],
    const constant uint4& options [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) -> void {
    constexpr sampler lookup(coord::normalized, address::clamp_to_zero, filter::linear);
    const float2 uv = (float2(gid) + 0.5F) / float2(texture_extent(output));
    const float4 transform = configuration[0];
    const float4 style = configuration[1];
    const float2 other = float2(dot(transform.xy, uv), dot(transform.zw, uv)) + configuration[2].xy;
    const float4 a = first.sample(lookup, uv);
    const float4 b = second.sample(lookup, other);
    const auto difference = [&]() {
        const float2 texel_a = 1.0F / float2(first.get_width(), first.get_height());
        const float2 texel_b = 1.0F / float2(second.get_width(), second.get_height());
        const auto first_sample = [&](const float2 shift) { return first.sample(lookup, uv + shift * texel_a); };
        const auto second_sample = [&](const float2 shift) { return second.sample(lookup, other + shift * texel_b); };
        const float2 distance = compare_magnitude(first_sample, second_sample, int(options.z), false);
        const float energy = saturate((distance.x - style.z) * style.w);
        const float value = options.x == 3U ? 0.5F + copysign(0.5F * energy, distance.y) : energy;
        return premultiply(visualization_ramp(ramp, options.y, value));
    };
    const float coordinate = options.w == 0U ? uv.x : uv.y;
    const float pixel = 1.0F / float(options.w == 0U ? output.get_width() : output.get_height());
    const float4 result = options.x == 0U ? mix(a, b, smoothstep(style.x - 0.5F * pixel, style.x + 0.5F * pixel, coordinate)) : options.x == 1U ? (style.y < 0.5F ? a : b) : difference();
    output.write(result, gid);
}

[[kernel]] auto heat_cells(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> field [[texture(1)]],
    const constant float4* const configuration [[buffer(0)]],
    const constant float4* const ramp [[buffer(1)]],
    const constant uint& count [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) -> void {
    const float4 geometry = configuration[0];
    const float4 treatment = configuration[1];
    const float2 extent = float2(field.get_width(), field.get_height());
    const float2 pitch = float2(texture_extent(output)) / extent;
    const float2 p = (float2(gid) + 0.5F) / pitch;
    const float2 local = (fract(p) - 0.5F) * pitch;
    const float2 half_cell = max(0.0F, (pitch - geometry.z) * 0.5F);
    const float coverage = all(half_cell > 0.0F) ? sdf_aa_fill(sdf_rounded_box(local, half_cell, min(geometry.w, min(half_cell.x, half_cell.y))), 1.0F) : 0.0F;
    const float raw = field.read(min(uint2(p), uint2(extent) - 1U)).r;
    const auto missing = [&]() {
        const float dash = fract((float(gid.x) + float(gid.y)) / treatment.y);
        const float hatch = 1.0F - smoothstep(0.0F, min(0.5F, 1.0F / treatment.y), abs(dash - 0.5F));
        return mix(configuration[2], configuration[3], hatch);
    };
    const auto color = [&]() {
        const float value = treatment.x > 0.0F ? mix(raw, heat_value(field, p - 0.5F, raw), treatment.x) : raw;
        const float progress = saturate((value - geometry.x) / geometry.y);
        const float stepped = treatment.z > 1.0F ? floor(progress * (treatment.z - 1.0F) + 1e-5F) / (treatment.z - 1.0F) : progress;
        return visualization_ramp(ramp, count, stepped);
    };
    output.write(premultiply(isfinite(raw) ? color() : missing(), coverage), gid);
}

[[kernel]] auto hillshade(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> heights [[texture(1)]],
    const constant float4& options [[buffer(0)]],
    const constant float4* const ramp [[buffer(1)]],
    const constant float4* const lights [[buffer(2)]],
    const constant uint2& counts [[buffer(3)]],
    const uint2 gid [[thread_position_in_grid]]) -> void {
    const int2 limit = int2(uint2(heights.get_width(), heights.get_height())) - 1;
    const int2 at = clamp(int2((float2(gid) + 0.5F) / float2(texture_extent(output)) * float2(limit + 1)), 0, limit);
    const float center = heights.read(uint2(at)).x;
    const auto gradient = [&](const int2 axis, const float units) {
        const int2 before = clamp(at - axis, 0, limit);
        const int2 after = clamp(at + axis, 0, limit);
        const float low = heights.read(uint2(before)).x;
        const float high = heights.read(uint2(after)).x;
        const bool has_low = abs(low) < INFINITY && any(before != at);
        const bool has_high = abs(high) < INFINITY && any(after != at);
        return (select(center, high, has_high) - select(center, low, has_low)) / (units * max(1.0F, float(int(has_low) + int(has_high))));
    };
    const float2 slope = float2(gradient(int2(1, 0), options.x), gradient(int2(0, 1), options.y)) * options.z;
    const float rise = fast::length(slope);
    const float2 downhill = rise > 1e-19F ? slope / rise : float2(0.0F);
    const float3 normal = fast::normalize(float3(-slope, 1.0F));
    const auto illuminate = [&](const auto& self, const uint index, const float2 sum) -> float2 {
        const auto lit = [&]() {
            const float4 ray = lights[index];
            const float plane = fast::length(ray.xy);
            const float aspect = rise > 1e-19F && plane > 0.0F ? 0.25F + 0.75F * abs(dot(downhill, ray.xy / plane)) : 1.0F;
            const float weight = ray.w * aspect;
            return sum + float2(saturate(dot(normal, ray.xyz)) * weight, weight);
        };
        return index < counts.y ? self(self, index + 1U, lit()) : sum;
    };
    const float2 lit = illuminate(illuminate, 0U, float2(0.0F));
    const float intensity = mix(options.w, 1.0F, lit.y > 0.0F ? lit.x / lit.y : 0.0F);
    const float steepness = fast::atan(rise) * (2.0F * M_1_PI_F);
    const float4 tone = visualization_ramp(ramp, counts.x, steepness);
    output.write(isfinite(center) ? premultiply(float4(tone.rgb * intensity, tone.a)) : float4(0.0F), gid);
}

[[kernel]] auto line_convolution(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float> vectors [[texture(1)]],
    const constant float4* const options [[buffer(0)]],
    const constant float4* const ramp [[buffer(1)]],
    const constant uint4& counts [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) -> void {
    const float4 config = options[0];
    const float4 range = options[1];
    const float2 extent = float2(texture_extent(output));
    const float2 at = (float2(gid) + 0.5F) / extent;
    const bool axis = counts.z != 0U;
    const float2 noise_extent = extent / config.x;
    const auto integrate = [&](const float sense) {
        const float2 stride = config.y / (extent * float(counts.y));
        const auto samples = [&](const auto& self, const uint index, const float4 state, const float2 sum) -> float2 {
            const auto step = [&]() __attribute__((always_inline)) {
                const float2 initial = lic_heading(vectors, state.xy, state.zw, sense, axis);
                const float2 midpoint = state.xy + initial * stride * 0.5F;
                const float2 heading = lic_heading(vectors, midpoint, initial, sense, axis);
                const float2 next = state.xy + heading * stride;
                const float phase = float(index) / (float(counts.y) + 1.0F);
                const float weight = (0.5F + 0.5F * fast::cospi(phase)) * (0.7F + 0.3F * fast::cospi(2.0F * (phase - config.z) * sense));
                const float draw = viz_noise(next * noise_extent + float2(config.z, -config.z), counts.w);
                const bool valid = all(next > 0.0F) && all(next < 1.0F) && any(heading != 0.0F);
                return valid ? self(self, index + 1U, float4(next, heading), sum + float2(draw * weight, weight)) : sum;
            };
            return index <= counts.y ? step() : sum;
        };
        return samples(samples, 1U, float4(at, float2(0.0F)), float2(0.0F));
    };
    const float2 integrated = integrate(-1.0F) + integrate(1.0F) + float2(viz_noise(at * noise_extent, counts.w), 1.0F);
    const float streak = saturate(0.5F + (integrated.x / integrated.y - 0.5F) * config.w * fast::sqrt(integrated.y));
    const float magnitude = fast::length(particle_flow_sample(vectors, at).xy);
    const float4 color = visualization_ramp(ramp, counts.x, saturate((magnitude - range.x) / range.y));
    output.write(isfinite(magnitude) ? premultiply(float4(color.rgb * mix(1.0F - range.z, 1.0F + range.z, streak), color.a)) : float4(0.0F), gid);
}

[[kernel]] auto spectrogram_append(
    const device float* const levels [[buffer(0)]], const constant uint2& column [[buffer(1)]], const texture2d<float, access::write> ring [[texture(0)]], const uint bin [[thread_position_in_grid]])
    -> void {
    const float magnitude = levels[bin];
    const float db = column.y == 0U ? (magnitude > 0.0F ? 20.0F * log10(magnitude) : -INFINITY) : magnitude;
    ring.write(float4(db, 0.0F, 0.0F, 1.0F), uint2(column.x, bin));
}

[[kernel]] auto spectrogram_resolve(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> ring [[texture(1)]],
    const constant float4& mapping [[buffer(0)]],
    const constant float4* const ramp [[buffer(1)]],
    const constant uint4& history [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) -> void {
    const uint width = ring.get_width();
    const uint bins = ring.get_height();
    const float2 uv = (float2(gid) + 0.5F) / float2(texture_extent(output));
    const uint age = min(uint((1.0F - uv.x) * float(width)), width - 1U);
    const uint unwrapped = history.x + width - 1U - age;
    const uint column = unwrapped >= width ? unwrapped - width : unwrapped;
    const float across = 1.0F - uv.y;
    const float bin = min(history.w != 0U ? fast::exp2(mix(mapping.z, mapping.w, across)) : mix(mapping.z, mapping.w, across), float(bins - 1U));
    const uint nearest = uint(bin);
    const auto resolved = [&]() {
        const float a = ring.read(uint2(column, nearest)).r;
        const float b = ring.read(uint2(column, min(nearest + 1U, bins - 1U))).r;
        const float level = mix(isfinite(a) ? a : mapping.x, isfinite(b) ? b : mapping.x, fract(bin));
        return premultiply(visualization_ramp(ramp, history.z, (level - mapping.x) / mapping.y));
    };
    output.write(age < history.y ? resolved() : float4(0.0F), gid);
}
