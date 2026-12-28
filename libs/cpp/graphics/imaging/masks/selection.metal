#include <metal_stdlib>

#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "selection.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_selection_matte(metal::texture2d<float, metal::access::write> matte [[texture(0)]], const device uchar* chain [[buffer(0)]], constant imaging_canvas& settings [[buffer(1)]]) {
    const uint2 position = grid_position();
    const float2 pixels = float2(texture_extent(matte));
    const imaging_canvas canvas = settings;
    const float level = selected(chain, canvas.site(shading::sample_position(position), pixels), Field_textures{chain_pictures(chain), canvas.lengths(pixels)});
    matte.write(float4(float3(level), 1.0F), position);
}
