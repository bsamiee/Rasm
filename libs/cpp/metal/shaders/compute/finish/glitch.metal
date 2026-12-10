#include "metal/shaders/compute/finish/glitch.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/shader_types.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto glitch_cell(const float2 offset, const float2 block) -> int4 { return int4(int2(metal::floor(offset / block)), 0, 0); }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void glitch_offsets(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                               constant Glitch_offsets& parameters [[buffer(0)]],
                               const uint2 position [[thread_position_in_grid]],
                               const uint index [[thread_index_in_threadgroup]]) {
    threadgroup uint3 streams;
    const uint3 fields = shared(streams, index, [&] {
        const uint field = seeded(parameters.seed);
        return uint3(branch(field, 1U), hashed(int4(0), branch(field, 3U)).xy);
    });
    const float2 draw = unit_draws(fields.yz);
    const float2 offset = pixel_offset(position, float2(output.get_width(), output.get_height()));
    const float3 block = unit_draws(hashed(glitch_cell(offset, float2(parameters.block)), fields.x));
    const float2 moved = metal::select(float2(0.0F), float2(parameters.shift) * (2.0F * block.yz - 1.0F), block.x < parameters.density);
    const float turns = offset.y / parameters.tear_period + draw.x;
    output.write(float4(-moved - float2(parameters.tear * (turns - metal::floor(turns) - 0.5F), 0.0F), 1.0F - parameters.jitter + parameters.jitter * (2.0F * draw.y - 1.0F), 1.0F), position);
}

[[kernel]] void glitch_corruption(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                  metal::texture2d<float, metal::access::read> planes [[texture(1)]],
                                  constant Glitch_corruption& parameters [[buffer(0)]],
                                  const uint2 position [[thread_position_in_grid]],
                                  const uint index [[thread_index_in_threadgroup]]) {
    const float4 signal = planes.read(position);
    threadgroup uint2 streams;
    const uint2 fields = shared(streams, index, [&] {
        const uint field = seeded(parameters.seed);
        return uint2(branch(field, 1U), branch(field, 2U));
    });
    const int4 cell = glitch_cell(pixel_offset(position, float2(output.get_width(), output.get_height())), float2(parameters.block));
    const float3 reach = float3(1.0F, 2.0F, 2.0F);
    const float3 bent = metal::copysign(metal::pow(metal::abs(signal.xyz * reach), metal::exp2(4.0F * unit_draws(hashed(cell, fields.y).xy) - 2.0F).xyy), signal.xyz) / reach;
    const float3 amount = float3(parameters.luma, parameters.chroma, parameters.chroma);
    const float3 color = metal::select(signal.xyz, metal::mix(signal.xyz, bent, amount), amount != 0.0F);
    output.write(unit_draws(hashed(cell, fields.x)).x < parameters.density ? float4(color, signal.w) : signal, position);
}
