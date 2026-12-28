#include <metal_stdlib>

#include "density.h"
#include "graphics/imaging/masks/selection.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_density_shown(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    metal::texture2d<float, metal::access::read> glow [[texture(2)]],
    constant imaging_density_picture& picture [[buffer(0)]],
    constant imaging_canvas& settings [[buffer(1)]],
    const device uchar* fields [[buffer(2)]]) {
    const uint2 position = grid_position();
    const float2 at = shading::sample_position(position);
    const float2 pixels = float2(texture_extent(output));
    const imaging_canvas canvas = settings;
    const imaging_density_picture plain = picture;
    const imaging_density_picture here = fields_followed(fields, shared_fields(fields_form), canvas.site(at, pixels), Field_textures::behind(fields, canvas.lengths(pixels)), plain);
    output.write(density_layer(float4(0.0F), at, here, colors, glow), position);
}

[[stitchable]] auto imaging_density_step(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    return Step_call::run<density_applied>(color, {shading::sample_position(position), float2(extent)}, step);
}
