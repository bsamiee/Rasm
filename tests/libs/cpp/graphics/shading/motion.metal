#include <metal_stdlib>

#include "graphics/shading/motion.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void motion_probe(
    device packed_float4* output [[buffer(0)]], constant packed_float2* places [[buffer(1)]], metal::texture2d<float> picture [[texture(0)]], uint index [[thread_position_in_grid]]) {
    const auto reader = shading::Motion_reader::over(picture, motion_field_displacement(1.0F), float2(texture_extent(picture)));
    const shading::Motion found = reader(float2(places[index]), 1.0F);
    output[index] = packed_float4(found.offset, found.confidence, found.recession);
}

[[kernel]] void motion_cut_probe(device packed_float4* output [[buffer(0)]],
    constant motion_field* fields [[buffer(1)]],
    constant float& seconds [[buffer(2)]],
    metal::texture2d<float> picture [[texture(0)]],
    uint index [[thread_position_in_grid]]) {
    const auto reader = shading::Motion_reader::over(picture, fields[index], float2(texture_extent(picture)));
    output[index] = packed_float4(float(reader.cut(float2(0.5F), seconds)), 0.0F, 0.0F, 0.0F);
}
