#include <Hash.h>

#include "Glitch.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto glitch_offset(const uint2 position, const float2 extent) -> float2 { return float2(position) + 0.5f - extent / 2.0f; }

inline auto glitch_cell(const float2 block, const float2 offset) -> int4 { return int4(int2(metal::floor(offset / block)), 0, 0); }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void
glitch_offsets(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant GlitchOffsets& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const uint field = seeded(parameters.Seed);
    const float4 draw = uniforms(int4(0), branch(field, 3u));
    const float2 offset = glitch_offset(position, float2(output.get_width(), output.get_height()));
    const float4 block = uniforms(glitch_cell(float2(parameters.Block), offset), branch(field, 1u));
    const float2 moved = block.x < parameters.Density ? float2(parameters.Shift) * (2.0f * block.yz - 1.0f) : float2(0.0f);
    const float turns = offset.y / parameters.TearPeriod + draw.x;
    output.write(float4(-moved - float2(parameters.Tear * (turns - metal::floor(turns) - 0.5f), 0.0f), 1.0f - parameters.Jitter + parameters.Jitter * (2.0f * draw.y - 1.0f), 1.0f), position);
}

[[kernel]] void glitch_corruption(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                  metal::texture2d<float, metal::access::read> planes [[texture(1)]],
                                  constant GlitchCorruption& parameters [[buffer(0)]],
                                  const uint2 position [[thread_position_in_grid]]) {
    const uint field = seeded(parameters.Seed);
    const int4 cell = glitch_cell(float2(parameters.Block), glitch_offset(position, float2(output.get_width(), output.get_height())));
    const float4 signal = planes.read(position);
    const float3 reach = float3(1.0f, 2.0f, 2.0f);
    const float3 bent = metal::copysign(metal::pow(metal::abs(signal.xyz * reach), metal::exp2(4.0f * uniforms(cell, branch(field, 2u)).xyy - 2.0f)), signal.xyz) / reach;
    output.write(uniforms(cell, branch(field, 1u)).x < parameters.Density ? float4(metal::mix(signal.xyz, bent, float3(parameters.Luma, parameters.Chroma, parameters.Chroma)), signal.w) : signal,
                 position);
}
