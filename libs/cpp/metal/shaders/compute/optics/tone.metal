#include <metal_stdlib>

#include "metal/shaders/compute/optics/filtering.h"

// --- [TYPES] ---------------------------------------------------------------------------

using Read = metal::texture2d<float, metal::access::read>;
using Sampled = metal::texture2d<float, metal::access::sample>;
using Write = metal::texture2d<float, metal::access::write>;

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void tone_stops(Write output [[texture(0)]],
                           Read source [[texture(1)]],
                           Read levels [[texture(2)]],
                           Read range [[texture(3)]],
                           constant Tone_stops& parameters [[buffer(0)]],
                           const uint2 position [[thread_position_in_grid]]) {
    const float raw_level = levels.read(position).r;
    const float level = metal::isfinite(raw_level) ? raw_level : 0.0F;
    const float stop = parameters.density > 0.0F ? metal::clamp((level - range.read(uint2(0, 0)).r) * parameters.density, 0.0F, float(parameters.slices - 2)) : 0.0F;
    output.write(float4(level, metal::max(source.read(position).a, 0.0F), stop, 0.0F), position);
}

[[kernel]] void local_tone(Write output [[texture(0)]],
                           Read source [[texture(1)]],
                           Read stops [[texture(2)]],
                           metal::texture2d_array<float, metal::access::sample> slabs [[texture(3)]],
                           Sampled cells [[texture(4)]],
                           constant Local_tone_parameters& parameters [[buffer(0)]],
                           const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const auto gain = [&] {
        const float4 placed = stops.read(position);
        const float below = metal::floor(placed.z);
        const uint slice = uint(below);
        const float2 at = (float2(position) + 0.5F) * parameters.scale;
        const float4 low = slabs.sample(linear_clamp, at, slice >> 1U);
        const float4 high = slabs.sample(linear_clamp, at, (slice + 1U) >> 1U);
        const float4 pair = bool(slice & 1U) ? float4(low.zw, high.xy) : float4(low.xy, high.zw);
        const float2 graded = metal::mix(pair.xy, pair.zw, placed.z - below);
        const float2 smooth = cells.sample(linear_clamp, at).xy;
        const float2 local = graded.y > 0.0F ? graded : smooth;
        const float base = metal::mix(local.x / local.y, smooth.x / smooth.y, 0.6F);
        const float level = base - parameters.pivot;
        return metal::exp2(parameters.pivot + level * (level > 0.0F ? parameters.highlights : parameters.shadows) + (placed.x - base) * parameters.detail - placed.x);
    };
    output.write(color.a > 0.0F ? float4(color.rgb * gain(), color.a) : color, position);
}

[[kernel]] void exposure_half(Write output [[texture(0)]], Read source [[texture(1)]], const uint2 position [[thread_position_in_grid]]) { output.write(float4(source.read(uint2(0, 0)).r), position); }
