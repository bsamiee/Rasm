#include <metal_stdlib>

#include "graphics/shading/fields.h"
#include "graphics/shading/sampling.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void field_jump_flood_seed(metal::texture2d<float, metal::access::write> labels [[texture(0)]],
    metal::texture2d<float, metal::access::read> mask [[texture(1)]],
    constant float& alpha_threshold [[buffer(0)]],
    constant uint& channel [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const bool inside = mask.read(gid)[metal::min(channel, 3U)] > alpha_threshold;
    const float2 p = float2(gid);
    const float2 absent(-1.0F);
    labels.write(float4(inside ? p : absent, inside ? absent : p), gid);
}

[[kernel]] void field_jump_flood(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> labels [[texture(1)]],
    constant int& step [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    output.write(jump_flood_step(labels, gid, step), gid);
}

[[kernel]] void field_jump_flood_resolve(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> labels [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    const float4 seed = labels.read(gid);
    const int2 distances = seed_distances_squared(int2(gid), seed);
    const float diagonal_squared = metal::length_squared(float2(texture_extent(labels)));
    const float2 distance = metal::sqrt(metal::select(float2(distances), float2(diagonal_squared), distances == INT_MAX));
    output.write(float4(distance.x - distance.y, distance, 1.0F), gid);
}
