#include <metal_stdlib>

#include "graphics/imaging/media/grain.h"
#include "graphics/shading/grid.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void film_grain(metal::texture2d<float, metal::access::write> fast [[texture(0)]],
    metal::texture2d<float, metal::access::write> medium [[texture(1)]],
    metal::texture2d<float, metal::access::write> slow [[texture(2)]],
    metal::texture2d<float, metal::access::read> dyes [[texture(3)]],
    metal::texture2d<float, metal::access::read> table [[texture(4)]],
    constant Film_grain& parameters [[buffer(0)]]) {
    const uint2 at = grid_position();
    const metal::float3x3 grain = film_grain(Film_table{table}.crystals(parameters.format.stage), dyes.read(at).rgb, at + uint2(parameters.origin.x, parameters.origin.y), parameters);
    fast.write(float4(grain[0], 0.0F), at);
    medium.write(float4(grain[1], 0.0F), at);
    slow.write(float4(grain[2], 0.0F), at);
}

[[stitchable]] auto picture_grain(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    return grained(color, position, parameters_of<Picture_grain>(step));
}
