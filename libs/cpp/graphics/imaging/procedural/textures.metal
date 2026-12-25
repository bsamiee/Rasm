#include <metal_stdlib>

#include "graphics/imaging/procedural/textures.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/scatter.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void noise_layer(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> colors [[texture(1)]], constant Noise_layer& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint count = metal::min(parameters.colors, colors.get_width());
    const uint glow_count = colors.get_width() - count;
    const auto color = [&](const float level) { return ramp_sample(colors, 0U, count, 0.0F, level); };
    const auto glow = [&](const float4 ink) { return glow_count > 0U ? ramp_sample(colors, count, glow_count, 0.0F, ink.a).rgb : ink.rgb; };
    output.write(noise_light(parameters, shading::sample_position(position), float2(texture_extent(output)), color, glow, Scatter_frame{transform(parameters.within)}, 1.0F), position);
}
