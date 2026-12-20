#include "graphics/imaging/finish/glitch.h"
#include "graphics/imaging/grid.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void glitch_offsets(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Glitch_offsets& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    output.write(glitch_offsets_at(pixel_offset(position, extent), extent, parameters), position);
}

[[kernel]] void glitch_corruption(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> planes [[texture(1)]], constant Glitch_corruption& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 signal = planes.read(position);
    const float2 extent = float2(texture_extent(output));
    const auto corrupt = [&] { return glitch_bent(signal, glitch_block(parameters.blocks, parameters.aspect, pixel_offset(position, extent), extent), parameters); };
    const bool active = parameters.stops != 0.0F && metal::any(float2(parameters.luma, parameters.chroma) != 0.0F);
    output.write(active ? corrupt() : signal, position);
}
