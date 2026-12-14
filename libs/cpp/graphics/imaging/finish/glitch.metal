#include "graphics/imaging/finish/glitch.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void glitch_offsets(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Glitch_offsets& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const uint3 fields = glitch_offset_streams(parameters.seed);
    const float2 offset = pixel_offset(position, float2(output.get_width(), output.get_height()));
    output.write(glitch_offset_applied(offset, parameters, fields), position);
}

[[kernel]] void glitch_corruption(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> planes [[texture(1)]],
    constant Glitch_corruption& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float4 signal = planes.read(position);
    const uint field = seeded(parameters.seed);
    const uint2 fields = uint2(branch(field, 1U), branch(field, 2U));
    const int4 cell = glitch_cell(pixel_offset(position, float2(output.get_width(), output.get_height())), float2(parameters.block));
    const float3 reach = float3(1.0F, 2.0F, 2.0F);
    const float3 bent = metal::copysign(metal::fast::powr(metal::abs(signal.xyz * reach), metal::exp2(4.0F * unit_draws(cell, fields.y).xy - 2.0F).xyy), signal.xyz) / reach;
    const float3 amount = float3(parameters.luma, parameters.chroma, parameters.chroma);
    const float3 color = metal::select(signal.xyz, metal::mix(signal.xyz, bent, amount), amount != 0.0F);
    output.write(unit_draws(cell, fields.x).x < parameters.density ? float4(color, signal.w) : signal, position);
}
