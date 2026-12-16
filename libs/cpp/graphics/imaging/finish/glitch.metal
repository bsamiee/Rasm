#include "graphics/imaging/finish/glitch.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void glitch_offsets(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Glitch_offsets& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(texture_extent(output));
    output.write(glitch_offsets_at(pixel_offset(position, extent), extent, parameters), position);
}

[[kernel]] void glitch_corruption(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> planes [[texture(1)]],
    constant Glitch_corruption& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(texture_extent(output));
    const float4 block = glitch_block(parameters.blocks, parameters.aspect, pixel_offset(position, extent), extent);
    output.write(glitch_bent(planes.read(position), block, parameters), position);
}
