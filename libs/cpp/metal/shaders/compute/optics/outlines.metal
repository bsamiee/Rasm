#include <metal_stdlib>

#include "metal/shaders/compute/optics/filtering.h"
#include "metal/shaders/shared/projections.h"

// --- [TYPES] ---------------------------------------------------------------------------

using Read = metal::texture2d<float, metal::access::read>;
using Write = metal::texture2d<float, metal::access::write>;

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constant int2 neighbors[4] = {int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1)};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto extent_of(const Read texture) -> int2 { return int2(uint2(texture.get_width(), texture.get_height())); }

template <typename Edge>
inline auto marked(const Read depth, const Read prior, const uint first, const uint2 position, const Edge edge) -> float4 {
    const int2 size = extent_of(depth);
    const float own = depth.read(position).r;
    float4 held = first != 0 ? float4(0.0F, 0.0F, INFINITY, 0.0F) : prior.read(position);
    for (uint side = 0; side < 4; ++side) {
        const int2 partner = int2(position) + neighbors[side];
        if (metal::any(partner < int2(0)) || metal::any(partner >= size) || !edge(int2(position), partner, side)) {
            continue;
        }
        const float other = depth.read(uint2(partner)).r;
        held = float4(own < other ? 1.0F : held.x, own >= other ? 1.0F : held.y, metal::min(held.z, metal::min(own, other)), 0.0F);
    }
    return held;
}

inline auto outline_distances(const int2 point, const float4 seeds) -> int2 {
    const int4 offset = point.xyxy - int4(seeds);
    const int4 squared = offset * offset;
    return metal::select(int2(INT_MAX), squared.xz + squared.yw, seeds.xz >= 0.0F);
}

inline auto contour_width(const constant Outlines_parameters& parameters, const Read taper, const float depth) -> float {
    float width = parameters.pixels;
    if (parameters.has_world != 0) {
        const rasm_metal_projection_parameters lens = parameters.camera.lens;
        const bool orthographic = lens.kind == rasm_metal_projection_code_orthographic;
        const float distance = orthographic ? 1.0F : metal::abs(depth);
        if (metal::isinf(distance)) {
            return 0.0F;
        }
        const float2 center = extent_of(lens) * 0.5F;
        const float unit = orthographic ? 0.0F : 1.0F;
        const float3 across = projection_point(lens, center + float2(1.0F, 0.0F), unit) - projection_point(lens, center, unit);
        width = metal::min((parameters.meters / distance) / metal::precise::length(across), width);
    }
    if (parameters.has_taper == 0) {
        return width;
    }
    const float stop = metal::clamp(parameters.near / depth, 0.0F, 1.0F) * float(taper.get_width() - 1);
    const float4 scale = metal::mix(taper.read(uint2(uint(stop), 0)), taper.read(uint2(metal::min(uint(stop) + 1, taper.get_width() - 1), 0)), metal::fract(stop));
    return width * metal::max3(scale.r, scale.g, scale.b);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void outline_disparity(Write output [[texture(0)]], Read guide [[texture(1)]], constant Outline_disparity& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float depth = guide.read(position).r;
    output.write(float4(parameters.orthographic != 0 ? (metal::isinf(depth) ? 0.0F : depth) : 1.0F / depth), position);
}

[[kernel]] void outlines_identity(Write output [[texture(0)]],
                                  Read guide [[texture(1)]],
                                  Read depth [[texture(2)]],
                                  Read prior [[texture(3)]],
                                  constant Outlines_identity_parameters& parameters [[buffer(0)]],
                                  const uint2 position [[thread_position_in_grid]]) {
    output.write(marked(depth, prior, parameters.first, position, [=](const int2 own, const int2 partner, const uint) { return guide.read(uint2(own)).r != guide.read(uint2(partner)).r; }), position);
}

[[kernel]] void outlines_crease(Write output [[texture(0)]],
                                Read guide [[texture(1)]],
                                Read depth [[texture(2)]],
                                Read prior [[texture(3)]],
                                constant Outlines_crease_parameters& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    output.write(marked(depth,
                        prior,
                        parameters.first,
                        position,
                        [=](const int2 own, const int2 partner, const uint) {
                            const float3 first = guide.read(uint2(own)).rgb;
                            const float3 second = guide.read(uint2(partner)).rgb;
                            return metal::dot(first, second) < parameters.cosine * metal::sqrt(metal::dot(first, first) * metal::dot(second, second));
                        }),
                 position);
}

[[kernel]] void outlines_silhouette(Write output [[texture(0)]],
                                    Read disparity [[texture(1)]],
                                    Read depth [[texture(2)]],
                                    Read prior [[texture(3)]],
                                    Read across [[texture(4)]],
                                    Read down [[texture(5)]],
                                    constant Outlines_silhouette_parameters& parameters [[buffer(0)]],
                                    const uint2 position [[thread_position_in_grid]]) {
    const auto bent = [=](const int2 at, const uint side) {
        const float curvature = (side < 2 ? across : down).read(uint2(at)).r;
        const float level = disparity.read(uint2(at)).r;
        return curvature * curvature > parameters.step_squared * level * level;
    };
    output.write(marked(depth, prior, parameters.first, position, [=](const int2 own, const int2 partner, const uint side) { return bent(own, side) && bent(partner, side); }), position);
}

[[kernel]] void
outline_claim(Write output [[texture(0)]], Read marks [[texture(1)]], Read claims [[texture(2)]], constant Outline_claim& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float4 mark = marks.read(position);
    const float claimed = parameters.first != 0 ? 0.0F : claims.read(position).w;
    output.write(float4(claimed == 0.0F ? mark.x : 0.0F, claimed == 0.0F ? mark.y : 0.0F, mark.z, metal::max(claimed, metal::max(mark.x, mark.y))), position);
}

[[kernel]] void outline_seeds(Write output [[texture(0)]], Read claims [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const float4 claim = claims.read(position);
    const float2 seed = float2(position);
    output.write(float4(claim.x > 0.0F ? seed : float2(-1.0F), claim.y > 0.0F ? seed : float2(-1.0F)), position);
}

[[kernel]] void jump_flood(Write output [[texture(0)]], Read labels [[texture(1)]], constant Jump_flood& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const int2 own = int2(position);
    const int2 size = extent_of(labels);
    float4 best = labels.read(position);
    int2 distance = outline_distances(own, best);
    for (int down = -1; down <= 1; ++down) {
        for (int across = -1; across <= 1; ++across) {
            const int2 at = own + parameters.step * int2(across, down);
            if ((across == 0 && down == 0) || metal::any(at < int2(0) || at >= size)) {
                continue;
            }
            const float4 candidate = labels.read(uint2(at));
            const int2 separation = outline_distances(own, candidate);
            const bool2 closer = separation < distance;
            best = metal::select(best, candidate, closer.xxyy);
            distance = metal::select(distance, separation, closer);
        }
    }
    output.write(best, position);
}

[[kernel]] void outlines(Write output [[texture(0)]],
                         Read labels [[texture(1)]],
                         Read claims [[texture(2)]],
                         Read light [[texture(3)]],
                         Read taper [[texture(4)]],
                         Read layer [[texture(5)]],
                         constant Outlines_parameters& parameters [[buffer(0)]],
                         const uint2 position [[thread_position_in_grid]]) {
    const float4 seeds = labels.read(position);
    const int2 distances = outline_distances(int2(position), seeds);
    const bool inner = distances.x <= distances.y;
    const float2 seed = inner ? seeds.xy : seeds.zw;
    const int squared = inner ? distances.x : distances.y;
    const float alignment = inner ? -parameters.alignment : parameters.alignment;
    const float cover = seed.x >= 0.0F ? contour_width(parameters, taper, claims.read(uint2(seed)).z) * (1.0F + alignment) / 2.0F - metal::sqrt(float(squared)) : 0.0F;
    const float4 held = parameters.first != 0 ? float4(0.0F) : layer.read(position);
    output.write(held + (1.0F - held.a) * metal::clamp(cover, 0.0F, 1.0F) * float4(light.read(uint2(0, 0)).rgb, 1.0F), position);
}
