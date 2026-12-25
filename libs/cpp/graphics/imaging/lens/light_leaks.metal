#include "graphics/imaging/lens/light_leaks.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/sampling.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void light_leak(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    constant Light_leak& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float4 under = metal::is_null_texture(picture) ? float4(0.0F, 0.0F, 0.0F, 1.0F) : picture.read(pixel);
    const float amount = leaked_light(shading::sample_position(pixel) / extent, extent.x / extent.y, settings.light);
    output.write(float4(under.rgb + float3(settings.color) * (amount * under.a), under.a), pixel);
}
