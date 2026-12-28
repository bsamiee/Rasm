#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "light_leaks.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void light_leak(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], constant Light_leak& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const Light_leak leak = settings;
    const float2 extent = float2(texture_extent(output));
    const float4 under = clamped(picture, int2(pixel));
    output.write(float4(under.rgb + under.a * leak(shading::sample_position(pixel) / extent, extent.x / extent.y), under.a), pixel);
}
