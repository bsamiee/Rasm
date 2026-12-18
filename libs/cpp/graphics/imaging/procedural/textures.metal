#include <metal_stdlib>

#include "graphics/imaging/procedural/textures.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void noise_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    constant Noise_layer& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const uint count = parameters.colors;
    const auto color = [&](const float level) { return ramp_sample(colors, 0U, count, 0.0F, level); };
    const auto glow = [&](const float4 ink) { return colors.get_width() > count ? ramp_sample(colors, count, colors.get_width() - count, 0.0F, ink.a).rgb : ink.rgb; };
    const auto read = [within = transform(parameters.within)](const metal_varying_parameters number, const float2 site)
                          __attribute__((always_inline)) { return varied(number, within * float3(site, 1.0F)); };
    output.write(noise_light(parameters, float2(position), float2(texture_extent(output)), color, glow, read), position);
}
