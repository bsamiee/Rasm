#include <metal_stdlib>

#include "graphics/effects/coverage.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void field_jump_flood_seed(metal::texture2d<short, metal::access::write> labels [[texture(0)]],
    metal::texture2d<float, metal::access::read> mask [[texture(1)]],
    constant float& alpha_threshold [[buffer(0)]],
    constant shader_texture_channel& channel [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const bool inside = mask.read(gid)[channel] > alpha_threshold;
    labels.write(metal::select(short4(-1), short4(gid.xyxy), bool4(inside, inside, !inside, !inside)), gid);
}

[[kernel]] void field_jump_flood(metal::texture2d<short, metal::access::write> output [[texture(0)]],
    metal::texture2d<short, metal::access::read> labels [[texture(1)]],
    constant int& step [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    output.write(jump_flood_step(labels, gid, step), gid);
}

[[kernel]] void field_jump_flood_resolve(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<short, metal::access::read> labels [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    const int2 distances = seed_distances_squared(int2(gid), labels.read(gid));
    const float diagonal_squared = metal::length_squared(float2(texture_extent(labels)));
    const float2 distance = metal::fast::sqrt(metal::select(float2(distances), float2(diagonal_squared), distances == INT_MAX));
    output.write(float4(distance.x - distance.y, distance, 1.0F), gid);
}
