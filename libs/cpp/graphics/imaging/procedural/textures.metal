#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/procedural/textures.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/sampling.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void noise_layer(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> colors [[texture(1)]], constant Noise_layer& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint count = metal::min(parameters.colors, colors.get_width());
    const uint glow_count = colors.get_width() - count;
    const auto color = [&](const float level) { return ramp_sample(colors, 0U, count, 0.0F, level); };
    const auto glow = [&](const float4 ink) { return glow_count > 0U ? ramp_sample(colors, count, glow_count, 0.0F, ink.a).rgb : ink.rgb; };
    const auto read = [within = transform(parameters.within)](const metal_varying_parameters number, const float2 site)
                          __attribute__((always_inline)) { return varied(number, within * float3(site, 1.0F)); };
    output.write(noise_light(parameters, float2(position), float2(texture_extent(output)), color, glow, read, 1.0F), position);
}
