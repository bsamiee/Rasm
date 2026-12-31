#include <metal_stdlib>

#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "selection.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_selection_matte(metal::texture2d<float, metal::access::write> matte [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    const device uchar* chain [[buffer(0)]],
    constant imaging_canvas& settings [[buffer(1)]]) {
    const uint2 position = grid_position();
    const float2 pixels = float2(texture_extent(matte));
    const imaging_canvas canvas = settings;
    const Selection_host host{Field_textures::behind(chain, canvas.lengths(pixels)), read_or(picture, position, float4(0.0F))};
    matte.write(float4(float3(selected(chain, canvas.site(graphics::shading::sample_position(position), pixels), host)), 1.0F), position);
}
