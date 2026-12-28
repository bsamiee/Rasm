#include <metal_stdlib>

#include "grain.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [CRYSTAL_DENSITY]

[[kernel]] void imaging_film_grain(metal::texture2d<float, metal::access::write> fast [[texture(0)]],
    metal::texture2d<float, metal::access::write> medium [[texture(1)]],
    metal::texture2d<float, metal::access::write> slow [[texture(2)]],
    metal::texture2d<float, metal::access::read> image [[texture(3)]],
    metal::texture2d<float, metal::access::read> table [[texture(4)]],
    constant Film_grain& settings [[buffer(0)]]) {
    const uint2 at = grid_position();
    const metal::float3x4 grain = sample_grain_density(Film_table{table}.crystals(settings.frame.stage), image.read(at), float2(at), settings);
    fast.write(grain[0], at);
    medium.write(grain[1], at);
    slow.write(grain[2], at);
}

// --- [IMAGE_GRAIN]

[[stitchable]] auto picture_grain(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const auto picture = parameters_of<Picture_grain>(step);
    const Film_crystals film = Film_crystals::of(picture.crystals, float4(1.0F), picture.ceiling, picture.image == film_image_code_unexposed);
    return apply_picture_grain(color, float2(position), film, picture.grain, picture.chroma, picture.scan);
}
