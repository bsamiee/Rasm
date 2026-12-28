#include <metal_stdlib>

#include "graphics/imaging/masks/selection.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/ornament.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "ornament.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_ornament_shown(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    constant imaging_ornament_picture& picture [[buffer(0)]],
    const device uchar* rows [[buffer(1)]],
    constant imaging_canvas& settings [[buffer(2)]],
    const device uchar* fields [[buffer(3)]]) {
    const uint2 position = grid_position();
    const float2 at = shading::sample_position(position);
    const float2 pixels = float2(texture_extent(output));
    const imaging_canvas canvas = settings;
    const imaging_ornament_picture plain = picture;
    const imaging_ornament_picture here = fields_followed(fields, shared_fields(fields_form), canvas.site(at, pixels), Field_textures::behind(fields, canvas.lengths(pixels)), plain);
    output.write(ornament_painted(here, Ornament::in(rows), at, [&](const uint entry) { return colors.read(uint2(entry, 0U)); }), position);
}
