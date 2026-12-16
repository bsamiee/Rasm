#include "graphics/imaging/finish/glitch.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto block_draws(const float2 offset, const float2 block, const uint field) {
    const int4 cell = int4(int2(metal::floor(offset / block)), 0, 0);
    return [cell, field](const uint stream) { return unit_draws(cell, branch(field, stream)); };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void glitch_offsets(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Glitch_offsets& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(texture_extent(output));
    const float2 offset = pixel_offset(position, extent);
    const float2 uv = (float2(position) + 0.5F) / extent;
    const uint field = seeded(parameters.seed);
    const float3 draw = block_draws(offset, float2(parameters.block), field)(1U).xyz;
    const float2 moved = draw.x < varied(parameters.density, uv) ? float2(parameters.shift) * (2.0F * draw.yz - 1.0F) : float2(0.0F);
    const float2 frame = unit_draws(int4(0), branch(field, 3U)).xy;
    const float turns = parameters.tear != 0.0F && parameters.tear_period != 0.0F ? offset.y / parameters.tear_period + frame.x : 0.0F;
    const float2 shift = -moved - float2(parameters.tear * (turns - metal::floor(turns) - 0.5F), 0.0F);
    output.write(float4(shift, metal::mix(1.0F, 2.0F * frame.y - 1.0F, parameters.jitter), 1.0F), position);
}

[[kernel]] void glitch_corruption(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> planes [[texture(1)]],
    constant Glitch_corruption& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(texture_extent(output));
    const float2 uv = (float2(position) + 0.5F) / extent;
    const auto draw = block_draws(pixel_offset(position, extent), float2(parameters.block), seeded(parameters.seed));
    const float4 signal = planes.read(position);
    const auto damaged = [&] {
        const float3 reach = float3(1.0F, 2.0F, 2.0F);
        const float3 power = metal::exp2(4.0F * draw(2U).xy - 2.0F).xyy;
        const float3 bent = metal::copysign(metal::fast::powr(metal::abs(signal.xyz * reach), power), signal.xyz) / reach;
        const float3 amount = float3(parameters.luma, parameters.chroma, parameters.chroma);
        return float4(metal::select(signal.xyz, metal::mix(signal.xyz, bent, amount), amount != 0.0F), signal.w);
    };
    const bool active = (parameters.luma != 0.0F || parameters.chroma != 0.0F) && draw(1U).x < varied(parameters.density, uv);
    output.write(active ? damaged() : signal, position);
}
