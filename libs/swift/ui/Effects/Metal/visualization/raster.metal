#include <metal_stdlib>

#include "graphics/effects/visualization.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#include "simulation/particle_flow.h"
#include "visualization/comparison.h"
#include "visualization/visualization.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto heat_value(const metal::texture2d<float, metal::access::read> field, const float2 at, const float raw, const float smoothing) -> float {
#pragma METAL fp math_mode(safe)
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const int2 corner = int2(metal::floor(at));
    const auto [upper_left, upper_right] = field.block_read<2, 1>(edge, corner);
    const auto [lower_left, lower_right] = field.block_read<2, 1>(edge, corner, int2(0, 1));
    const float4 values(upper_left.r, upper_right.r, lower_left.r, lower_right.r);
    const bool4 present = metal::isfinite(values);
    const float2 share = metal::fract(at);
    const float4 weights = metal::select(float4(0.0F), float4(1.0F - share.x, share.x, 1.0F - share.x, share.x) * float4(1.0F - share.y, 1.0F - share.y, share.y, share.y), present);
    return (1.0F - smoothing) * raw + metal::dot(metal::select(float4(0.0F), values, present), weights * (smoothing / metal::dot(weights, float4(1.0F))));
}

static inline auto lic_sample(const metal::texture2d<float> field, const float2 at, const bool axis) -> float3 {
#pragma METAL fp math_mode(safe)
    const auto directionless = [&] {
        constexpr auto edge = metal_wrap_mode_code_clamp;
        const auto moment = [](const float4 tap) {
            const float length = metal::length(tap.xy);
            const float2 unit = length > 0.0F && metal::isfinite(length) ? tap.xy / length : float2(0.0F);
            return metal::isfinite(length) ? float4(tap.x * unit.x - tap.y * unit.y, tap.x * unit.y + tap.y * unit.x, length, 1.0F) : float4(0.0F);
        };
        const float4 field_moment = bilinear(field, at * float2(texture_extent(field)), edge, edge, float2(0.0F), moment);
        const float2 orientation = field_moment.xy;
        const float weight = metal::length(orientation);
        const float turn = weight > 0.0F ? metal::clamp(orientation.x / weight, -1.0F, 1.0F) : 0.0F;
        const float2 root = metal::sqrt(0.5F + 0.5F * float2(turn, -turn));
        return float3(weight > 0.0F ? float2(root.x, metal::copysign(root.y, orientation.y)) : float2(0.0F), field_moment.w > 0.0F ? field_moment.z / field_moment.w : NAN);
    };
    const auto vector = [&] {
        const float2 value = particle_flow_sample(field, at).xy;
        const float length = metal::length(value);
        return float3(metal::isfinite(length) && length > 0.0F ? value / length : float2(0.0F), length);
    };
    return axis ? directionless() : vector();
}

static inline auto viz_noise(const float2 sample, const uint seed) -> float {
    const float2 shifted = sample + float2(0.5F);
    const int2 base = int2(metal::floor(shifted));
    const float2 f = metal::fract(shifted);
    const auto at = [&](const int2 offset) { return unit_draws(pcg(uint3(as_type<uint2>(base + offset), seed))).x; };
    return metal::mix(metal::mix(at(int2(0, 0)), at(int2(1, 0)), f.x), metal::mix(at(int2(0, 1)), at(int2(1, 1)), f.x), f.y);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] auto image_compare(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> first [[texture(1)]],
    const metal::texture2d<float> second [[texture(2)]],
    const constant shader_image_comparison& configuration [[buffer(0)]],
    const constant float4* const ramp [[buffer(1)]],
    const constant uint4& options [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) -> void {
    constexpr metal::sampler lookup(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
    const float2 uv = (float2(gid) + 0.5F) / float2(texture_extent(output));
    const float4 transform = configuration.transform;
    const float4 style = configuration.style;
    const float2 other = float2(metal::dot(transform.xy, uv), metal::dot(transform.zw, uv)) + configuration.shift.xy;
    const auto mode = static_cast<shader_comparison_mode>(options.x);
    const auto difference = [&]() {
        const float2 texel_a = 1.0F / float2(texture_extent(first));
        const float2 texel_b = 1.0F / float2(texture_extent(second));
        const auto first_sample = [&](const float2 shift) { return first.sample(lookup, uv + shift * texel_a); };
        const auto second_sample = [&](const float2 shift) { return second.sample(lookup, other + shift * texel_b); };
        const float2 distance = compare_magnitude(first_sample, second_sample, int(options.z), metal_display_encoding_linear_srgb);
        const float energy = metal::saturate((distance.x - style.z) * style.w);
        const float value = mode == shader_comparison_mode_signed_lightness ? 0.5F + metal::copysign(0.5F * energy, distance.y) : energy;
        return premultiply(visualization_ramp(ramp, options.y, value));
    };
    const auto result = [&]() -> float4 {
        switch (mode) {
        case shader_comparison_mode_split: {
            const float coordinate = uv[options.w];
            const float half_pixel = 0.5F / float(texture_extent(output)[options.w]);
            return metal::mix(first.sample(lookup, uv), second.sample(lookup, other), metal::smoothstep(style.x - half_pixel, style.x + half_pixel, coordinate));
        }
        case shader_comparison_mode_blink:
            return style.y < 0.5F ? first.sample(lookup, uv) : second.sample(lookup, other);
        case shader_comparison_mode_perceptual:
        case shader_comparison_mode_signed_lightness:
            return difference();
        }
    };
    output.write(result(), gid);
}

[[kernel]] auto heat_cells(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> field [[texture(1)]],
    const constant shader_heat_cells& configuration [[buffer(0)]],
    const constant float4* const ramp [[buffer(1)]],
    const constant uint& count [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) -> void {
#pragma METAL fp math_mode(safe)
    const uint2 extent = texture_extent(field);
    const float2 pitch = float2(texture_extent(output)) / float2(extent);
    const float2 p = (float2(gid) + 0.5F) / pitch;
    const float2 local = (metal::fract(p) - 0.5F) * pitch;
    const float2 half_cell = (pitch - configuration.gap) * 0.5F;
    const float radius = metal::min(configuration.corner_radius, metal::min(half_cell.x, half_cell.y));
    const float coverage = metal::all(half_cell > 0.0F) ? sdf_aa_fill(sdf_rounded_box(local, half_cell, radius), 1.0F) : 0.0F;
    const auto tile = [&] {
        const float raw = field.read(metal::min(uint2(p), extent - 1U)).r;
        const auto missing = [&] {
            const float2 normal = rotation(configuration.hatch_angle) * float2(1.0F);
            const float dash = metal::fract(metal::dot(float2(gid), normal) / configuration.hatch_pitch - configuration.hatch_phase);
            const float width = metal::min(0.5F, 0.5F * configuration.hatch_width / configuration.hatch_pitch);
            const float stripe = width > 0.0F ? 1.0F - metal::smoothstep(0.0F, width, metal::abs(dash - 0.5F)) : 0.0F;
            return metal::mix(configuration.missing, configuration.hatch, stripe);
        };
        const auto colored = [&] {
            const float value = configuration.smoothing > 0.0F ? heat_value(field, p - 0.5F, raw, configuration.smoothing) : raw;
            const float progress = metal::saturate((value - configuration.domain.x) / configuration.domain.y);
            const float steps = float(configuration.levels) - 1.0F;
            return visualization_ramp(ramp, count, steps > 0.0F ? metal::floor(progress * steps) / steps : progress);
        };
        return premultiply(metal::isfinite(raw) ? colored() : missing(), coverage);
    };
    output.write(coverage > 0.0F ? tile() : float4(0.0F), gid);
}

[[kernel]] auto hillshade(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> heights [[texture(1)]],
    const constant float4& options [[buffer(0)]],
    const constant float4* const ramp [[buffer(1)]],
    const constant float4* const lights [[buffer(2)]],
    const constant uint2& counts [[buffer(3)]],
    const uint2 gid [[thread_position_in_grid]]) -> void {
#pragma METAL fp math_mode(safe)
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const int2 limit = int2(uint2(heights.get_width(), heights.get_height())) - 1;
    const int2 at = metal::clamp(int2((float2(gid) + 0.5F) / float2(texture_extent(output)) * float2(limit + 1)), 0, limit);
    const float center = heights.read(uint2(at)).x;
    const auto gradient = [&](const int2 axis, const float scale) {
        const float low = heights.read(edge, at, -axis).x;
        const float high = heights.read(edge, at, axis).x;
        const bool has_low = metal::isfinite(low) && metal::all(at >= axis);
        const bool has_high = metal::isfinite(high) && metal::all(at + axis <= limit);
        const float2 samples = metal::select(float2(center), float2(low, high), bool2(has_low, has_high));
        const float span = metal::max(1.0F, float(int(has_low) + int(has_high)));
        const float half_slope = (0.5F * samples.y - 0.5F * samples.x) * (scale / span);
        return metal::clamp(half_slope + half_slope, -FLT_MAX, FLT_MAX);
    };
    const float2 slope(gradient(int2(1, 0), options.x), gradient(int2(0, 1), options.y));
    const float scale = metal::max(1.0F, metal::max(metal::abs(slope.x), metal::abs(slope.y)));
    const float2 scaled = slope / scale;
    const float rise = metal::fast::length(scaled);
    const float height = 1.0F / scale;
    const float2 downhill = rise > 1e-19F ? scaled / rise : float2(0.0F);
    const float3 normal = metal::fast::normalize(float3(-scaled, height));
    const float2 lit = fold(0U, options.z > 0.0F ? counts.y : 0U, 1U, float2(0.0F), [&](const uint index, const float2 sum) {
        const float4 ray = lights[index];
        const float plane = metal::fast::length(ray.xy);
        const float aspect = rise > 1e-19F && plane > 0.0F ? 0.25F + 0.75F * metal::abs(metal::dot(downhill, ray.xy / plane)) : 1.0F;
        const float weight = ray.w * aspect;
        return sum + float2(metal::saturate(metal::dot(normal, ray.xyz)) * weight, weight);
    });
    const float intensity = 1.0F - options.z * (1.0F - options.w) * (1.0F - (lit.y > 0.0F ? lit.x / lit.y : 0.0F));
    const float steepness = metal::precise::atan2(rise, height) * (2.0F * M_1_PI_F);
    const float4 tone = visualization_ramp(ramp, counts.x, steepness);
    output.write(metal::isfinite(center) ? premultiply(float4(tone.rgb * intensity, tone.a)) : float4(0.0F), gid);
}

[[kernel]] auto line_convolution(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> vectors [[texture(1)]],
    const constant shader_line_convolution& options [[buffer(0)]],
    const constant float4* const ramp [[buffer(1)]],
    const constant uint4& counts [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) -> void {
#pragma METAL fp math_mode(safe)
    const float4 config = options.config;
    const float4 range = options.range;
    const float2 extent = float2(texture_extent(output));
    const float2 at = (float2(gid) + 0.5F) / extent;
    const bool axis = counts.z != 0U;
    const float3 center = lic_sample(vectors, at, axis);
    const auto colored = [&] {
        const float2 noise_extent = extent / config.x;
        const float steps = float(counts.y);
        const float2 stride = config.y / (extent * steps);
        const auto integrate = [&](const float sense) {
            const auto heading = [&](const float2 position, const float2 previous) {
                const float2 sample = lic_sample(vectors, position, axis).xy;
                const float orientation = axis && metal::any(previous != 0.0F) ? metal::copysign(1.0F, metal::dot(sample, previous)) : sense;
                return sample * orientation;
            };
            const auto samples = fold(
                1U,
                counts.y + 1U,
                1U,
                metal::float3x2(at, center.xy * sense, float2(0.0F)),
                [&](const uint index, const metal::float3x2 held) {
                    const float2 initial = index == 1U ? held[1] : heading(held[0], held[1]);
                    const float2 along = heading(held[0] + initial * stride * 0.5F, initial);
                    const float2 next = held[0] + along * stride;
                    const auto contribution = [&] {
                        const float phase = float(index) / (steps + 1.0F);
                        const float weight = (0.5F + 0.5F * metal::fast::cospi(phase)) * (0.7F + 0.3F * metal::fast::cospi(2.0F * (phase - config.z) * sense));
                        const float draw = viz_noise(next * noise_extent + float2(config.z, -config.z), counts.w);
                        return float2(draw * weight, weight);
                    };
                    const bool valid = metal::all(next > 0.0F) && metal::all(next < 1.0F) && metal::any(along != 0.0F);
                    return valid ? metal::float3x2(next, along, held[2] + contribution()) : metal::float3x2(held[0], float2(0.0F), held[2]);
                },
                [](const metal::float3x2 held) { return metal::any(held[1] != 0.0F); });
            return samples[2];
        };
        const float2 integral = config.y > 0.0F ? integrate(-1.0F) + integrate(1.0F) : float2(0.0F);
        const float2 integrated = integral + float2(viz_noise(at * noise_extent, counts.w), 1.0F);
        const float streak = metal::saturate(0.5F + (integrated.x / integrated.y - 0.5F) * config.w * metal::fast::sqrt(integrated.y));
        const float4 color = visualization_ramp(ramp, counts.x, metal::saturate((center.z - range.x) / range.y));
        return premultiply(float4(color.rgb * metal::mix(1.0F - range.z, 1.0F + range.z, streak), color.a));
    };
    output.write(metal::isfinite(center.z) ? colored() : float4(0.0F), gid);
}

[[kernel]] auto spectrogram_append(const device float* const levels [[buffer(0)]],
    const constant uint2& column [[buffer(1)]],
    const metal::texture2d<float, metal::access::write> ring [[texture(0)]],
    const uint bin [[thread_position_in_grid]]) -> void {
    const float magnitude = levels[bin];
    const float db = column.y == 0U ? (magnitude > 0.0F ? 20.0F * metal::log10(magnitude) : -INFINITY) : magnitude;
    ring.write(float4(db, 0.0F, 0.0F, 1.0F), uint2(column.x, bin));
}

[[kernel]] auto spectrogram_resolve(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> ring [[texture(1)]],
    const constant float4& mapping [[buffer(0)]],
    const constant float4* const ramp [[buffer(1)]],
    const constant uint4& history [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) -> void {
#pragma METAL fp math_mode(safe)
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const uint width = ring.get_width();
    const uint bins = ring.get_height();
    const float2 uv = (float2(gid) + 0.5F) / float2(texture_extent(output));
    const uint age = metal::min(uint((1.0F - uv.x) * float(width)), width - 1U);
    const uint unwrapped = history.x + width - 1U - age;
    const uint column = unwrapped >= width ? unwrapped - width : unwrapped;
    const float across = 1.0F - uv.y;
    const float bin = metal::min(history.w != 0U ? metal::fast::exp2(metal::mix(mapping.z, mapping.w, across)) : metal::mix(mapping.z, mapping.w, across), float(bins - 1U));
    const uint nearest = uint(bin);
    const auto resolved = [&]() {
        const auto [lower, upper] = ring.block_read<1, 2>(edge, int2(int(column), int(nearest)));
        const float2 levels(lower.r, upper.r);
        const float2 finite = metal::select(float2(mapping.x), levels, metal::isfinite(levels));
        const float level = metal::mix(finite.x, finite.y, metal::fract(bin));
        return premultiply(visualization_ramp(ramp, history.z, (level - mapping.x) / mapping.y));
    };
    output.write(age < history.y ? resolved() : float4(0.0F), gid);
}
