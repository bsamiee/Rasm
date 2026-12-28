#include <metal_stdlib>

#include "affine_grid.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void affine_grid(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> grid [[texture(2)]],
    constant Affine_grid& parameters [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 at = grid_position();
    const float4 color = source.read(at);
    const auto graded = [&] {
        const float2 place = shading::sample_position(at) / float2(texture_extent(output));
        const float last = float(grid.get_array_size() / 2U - 1U);
        const float light = metal::dot(unpremultiply(color).rgb, float3(parameters.luminance));
        const float depth = last * metal::saturate(safe_div(light - parameters.range.x, parameters.range.y - parameters.range.x));
        const float lower = metal::floor(depth);
        const auto coefficient = [&](const uint part) {
            const auto slice = [&](const float level) { return grid.sample(smooth, place, 2U * uint(level) + part).rgb; };
            return metal::mix(slice(lower), slice(metal::min(lower + 1.0F, last)), depth - lower);
        };
        const float3 gain = metal::exp2(metal::clamp(coefficient(0U), parameters.stops.x, parameters.stops.y));
        return float4(metal::mix(color.rgb, metal::fma(color.rgb, gain, coefficient(1U) * color.a), parameters.strength), color.a);
    };
    output.write(parameters.strength > 0.0F && color.a > 0.0F ? graded() : color, at);
}
