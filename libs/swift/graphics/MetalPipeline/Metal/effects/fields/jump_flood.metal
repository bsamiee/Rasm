#include <metal_stdlib>

#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto seed_distance_squared(const float2 p, const float2 seed) -> float { return seed.x < 0.0F ? FLT_MAX : metal::length_squared(seed - p); }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void field_jump_flood_seed(Write labels [[texture(0)]], Read mask [[texture(1)]], constant float& alpha_threshold [[buffer(0)]], const uint2 gid [[thread_position_in_grid]]) {
    const bool inside = mask.read(gid).a > alpha_threshold;
    const float2 p = float2(gid);
    const float2 absent(-1.0F);
    labels.write(float4(inside ? p : absent, inside ? absent : p), gid);
}

[[kernel]] void field_jump_flood(Write output [[texture(0)]], Read labels [[texture(1)]], constant int& step [[buffer(0)]], const uint2 gid [[thread_position_in_grid]]) {
    const uint2 size(labels.get_width(), labels.get_height());
    const float2 p = float2(gid);
    const auto nearest = [&](const float4 best, const float4 candidate) {
        const float2 distance(seed_distance_squared(p, candidate.xy), seed_distance_squared(p, candidate.zw));
        const float2 incumbent(seed_distance_squared(p, best.xy), seed_distance_squared(p, best.zw));
        return metal::select(best, candidate, (distance < incumbent).xxyy);
    };
    const auto flood = [&](const auto& self, const int tap, const float4 best) -> float4 {
        const int cell = tap + tap / 4;
        const uint2 at = uint2(int2(gid) + step * int2(cell % 3 - 1, cell / 3 - 1));
        const float4 next = metal::all(at < size) ? nearest(best, labels.read(at)) : best;
        return tap == 7 ? next : self(self, tap + 1, next);
    };
    output.write(flood(flood, 0, labels.read(gid)), gid);
}

[[kernel]] void field_jump_flood_resolve(Write output [[texture(0)]], Read labels [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    const float4 seed = labels.read(gid);
    const float2 p = float2(gid);
    const float limit = metal::length(float2(labels.get_width(), labels.get_height()));
    const float2 distance = metal::sqrt(metal::min(float2(seed_distance_squared(p, seed.xy), seed_distance_squared(p, seed.zw)), limit * limit));
    output.write(float4(distance.x - distance.y, distance, 1.0F), gid);
}
