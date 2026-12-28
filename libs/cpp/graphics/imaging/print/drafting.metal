#include <metal_stdlib>

#include "drafting.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/lines.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void isoline_band(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> scalar [[texture(1)]],
    const metal::texture2d<float, metal::access::read> labels [[texture(2)]],
    const metal::texture2d<float, metal::access::read> ramp [[texture(3)]],
    const constant Isoline_band& settings [[buffer(0)]]) {
    const uint2 p = grid_position();
    const auto at = [&](const int2 offset) {
        constexpr metal_wrap_mode_code outside = metal_wrap_mode_code_black;
        const float4 sample = texel(scalar, int2(p) + offset, outside, outside);
        return float2(sample[settings.channel], sample.a);
    };
    const auto gap = [&] {
        constexpr metal_wrap_mode_code edge = metal_wrap_mode_code_clamp;
        const float2 cell = float2(texture_extent(labels)) / float2(texture_extent(output));
        const float2 place = (float2(p) + 0.5F) * cell;
        return (metal::any(cell > 1.0F) ? area_average(labels, place, metal::max(cell, 1.0F)) : bilinear(labels, place, edge, edge)).r;
    };
    output.write(shading::isoline_band(at, ramp, settings.lines, gap), p);
}
