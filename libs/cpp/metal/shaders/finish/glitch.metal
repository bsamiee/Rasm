#include "metal/shaders/finish/glitch.h"
#include "metal/shaders/shared/hash.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto glitch_offset(const uint2 position, const float2 extent) -> float2 { return float2(position) + 0.5F - extent / 2.0F; }

inline auto glitch_cell(const float2 block, const float2 offset) -> int4 { return int4(int2(metal::floor(offset / block)), 0, 0); }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void
glitch_offsets(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Glitch_offsets& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const uint field = seeded(parameters.seed);
    const float4 draw = uniforms(int4(0), branch(field, 3U));
    const float2 offset = glitch_offset(position, float2(output.get_width(), output.get_height()));
    const float4 block = uniforms(glitch_cell(float2(parameters.block), offset), branch(field, 1U));
    const float2 moved = block.x < parameters.density ? float2(parameters.shift) * (2.0F * block.yz - 1.0F) : float2(0.0F);
    const float turns = offset.y / parameters.tear_period + draw.x;
    output.write(float4(-moved - float2(parameters.tear * (turns - metal::floor(turns) - 0.5F), 0.0F), 1.0F - parameters.jitter + parameters.jitter * (2.0F * draw.y - 1.0F), 1.0F), position);
}

[[kernel]] void glitch_corruption(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                  metal::texture2d<float, metal::access::read> planes [[texture(1)]],
                                  constant Glitch_corruption& parameters [[buffer(0)]],
                                  const uint2 position [[thread_position_in_grid]]) {
    const uint field = seeded(parameters.seed);
    const int4 cell = glitch_cell(float2(parameters.block), glitch_offset(position, float2(output.get_width(), output.get_height())));
    const float4 signal = planes.read(position);
    const float3 reach = float3(1.0F, 2.0F, 2.0F);
    const float3 bent = metal::copysign(metal::pow(metal::abs(signal.xyz * reach), metal::exp2(4.0F * uniforms(cell, branch(field, 2U)).xyy - 2.0F)), signal.xyz) / reach;
    const float3 amount = float3(parameters.luma, parameters.chroma, parameters.chroma);
    const float3 color = metal::select(signal.xyz, metal::mix(signal.xyz, bent, amount), amount != 0.0F);
    output.write(uniforms(cell, branch(field, 1U)).x < parameters.density ? float4(color, signal.w) : signal, position);
}
