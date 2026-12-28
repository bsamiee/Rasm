#include <metal_stdlib>

#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/patches.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_patches(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant field_patches& patches [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float pixel = 1.0F / metal::min(extent.x, extent.y);
    const Field_site at(Surface_location{float3(pixel_offset(position, extent) * pixel, 0.0F), float3(pixel, 0.0F, 0.0F), float3(0.0F, pixel, 0.0F)});
    const field_patches field = patches;
    output.write(float4(field(place_duals(field.place(at))).value), position);
}
