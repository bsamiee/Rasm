#include <metal_stdlib>

#include "graphics/effects/coverage.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/sampling.h"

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
    const int4 nearest = int4(labels.read(gid));
    const bool inside = metal::all(nearest.xy == int2(gid));
    const int2 opposite = inside ? nearest.zw : nearest.xy;
    const int2 delta = int2(gid) - opposite;
    const float squared = opposite.x >= 0 ? float(delta.x * delta.x + delta.y * delta.y) : metal::length_squared(float2(texture_extent(labels)));
    const float distance = metal::fast::sqrt(squared);
    output.write(float4(inside ? float3(-distance, 0.0F, distance) : float3(distance, distance, 0.0F), 1.0F), gid);
}
