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

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto lattice(const metal::texture2d_array<float, metal::access::sample> slabs, const int slice, const float2 point) -> float2 {
    const float4 held = slabs.sample(linear_clamp, point, uint(slice / 2));
    return slice % 2 == 0 ? held.xy : held.zw;
}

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
    const float stop = parameters.spacing > 0.0F ? metal::clamp((level - range.read(uint2(0, 0)).r) / parameters.spacing, 0.0F, float(parameters.slices - 2)) : 0.0F;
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
    if (!(color.a > 0.0F)) {
        output.write(color, position);
        return;
    }
    const float4 placed = stops.read(position);
    const int slice = int(metal::floor(placed.z));
    const float2 at = (float2(position) + 0.5F) / float(parameters.pitch);
    const float2 graded = metal::mix(lattice(slabs, slice, at), lattice(slabs, slice + 1, at), placed.z - float(slice));
    const float2 smooth = cells.sample(linear_clamp, at).xy;
    const float2 local = graded.y > 0.0F ? graded : smooth;
    const float gray = metal::log2(parameters.middle_gray);
    const float level = metal::mix(local.x / local.y, smooth.x / smooth.y, 0.6F) - gray;
    const float gain = metal::exp2(gray + level * (level > 0.0F ? parameters.highlights : parameters.shadows) + (placed.x - gray - level) * parameters.detail - placed.x);
    output.write(float4(color.rgb * gain, color.a), position);
}

[[kernel]] void exposure_half(Write output [[texture(0)]], Read source [[texture(1)]], const uint2 position [[thread_position_in_grid]]) { output.write(float4(source.read(uint2(0, 0)).r), position); }
