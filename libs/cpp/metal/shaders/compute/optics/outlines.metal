#include <metal_stdlib>

#include "metal/shaders/compute/optics/filtering.h"
#include "metal/shaders/shared/projections.h"
#include "metal/shaders/shared/sampling.h"

// --- [TYPES] ---------------------------------------------------------------------------

using Read = metal::texture2d<float, metal::access::read>;
using Write = metal::texture2d<float, metal::access::write>;

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Edge>
inline auto marked(const Read depth, const Read prior, const uint first, const uint2 position, const Edge edge) -> float4 {
    const auto crossed = [=](const uint2 partner) { return metal::all(partner < uint2(depth.get_width(), depth.get_height())) && edge(partner) ? depth.read(partner).r : NAN; };
    const float own = depth.read(position).r;
    const float4 others = float4(crossed(position + uint2(1, 0)), crossed(position - uint2(1, 0)), crossed(position + uint2(0, 1)), crossed(position - uint2(0, 1)));
    const float2 nearest = metal::min(others.xy, others.zw);
    const float4 held = first != 0 ? float4(0.0F, 0.0F, own, 0.0F) : prior.read(position);
    return float4(metal::max(held.xy, float2(metal::any(own < others), metal::any(own >= others))), metal::min3(held.z, nearest.x, nearest.y), 0.0F);
}

inline auto outline_distances(const int2 point, const float4 seeds) -> int2 {
    const int4 offset = point.xyxy - int4(seeds);
    const int4 squared = offset * offset;
    return metal::select(int2(INT_MAX), squared.xz + squared.yw, seeds.xz >= 0.0F);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void outline_disparity(Write output [[texture(0)]], Read guide [[texture(1)]], constant Outline_disparity& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float depth = guide.read(position).r;
    output.write(float4(parameters.orthographic != 0 ? metal::select(depth, 0.0F, metal::isinf(depth)) : 1.0F / depth), position);
}

[[kernel]] void outlines_identity(Write output [[texture(0)]],
                                  Read guide [[texture(1)]],
                                  Read depth [[texture(2)]],
                                  Read prior [[texture(3)]],
                                  constant Outlines_identity_parameters& parameters [[buffer(0)]],
                                  const uint2 position [[thread_position_in_grid]]) {
    output.write(marked(depth, prior, parameters.first, position, [=, own = guide.read(position).r](const uint2 partner) { return guide.read(partner).r != own; }), position);
}

[[kernel]] void outlines_crease(Write output [[texture(0)]],
                                Read guide [[texture(1)]],
                                Read depth [[texture(2)]],
                                Read prior [[texture(3)]],
                                constant Outlines_crease_parameters& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const float3 own = guide.read(position).rgb;
    const auto creased = [=, squared = metal::length_squared(own)](const uint2 partner) {
        const float3 other = guide.read(partner).rgb;
        return metal::dot(own, other) < parameters.cosine * metal::sqrt(squared * metal::length_squared(other));
    };
    output.write(marked(depth, prior, parameters.first, position, creased), position);
}

[[kernel]] void outlines_silhouette(Write output [[texture(0)]],
                                    Read disparity [[texture(1)]],
                                    Read depth [[texture(2)]],
                                    Read prior [[texture(3)]],
                                    Read across [[texture(4)]],
                                    Read down [[texture(5)]],
                                    constant Outlines_silhouette_parameters& parameters [[buffer(0)]],
                                    const uint2 position [[thread_position_in_grid]]) {
    const auto over = [=](const auto bend, const float level) { return bend * bend > parameters.step_squared * level * level; };
    const bool2 own = over(float2(across.read(position).r, down.read(position).r), disparity.read(position).r);
    const auto bent = [=](const uint2 partner) {
        const bool vertical = partner.y != position.y;
        return (vertical ? own.y : own.x) && over((vertical ? down : across).read(partner).r, disparity.read(partner).r);
    };
    output.write(marked(depth, prior, parameters.first, position, bent), position);
}

[[kernel]] void
outline_claim(Write output [[texture(0)]], Read marks [[texture(1)]], Read claims [[texture(2)]], constant Outline_claim& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float4 mark = marks.read(position);
    const float claimed = parameters.first != 0 ? 0.0F : claims.read(position).w;
    output.write(float4(metal::select(float2(0.0F), mark.xy, claimed == 0.0F), mark.z, metal::max3(claimed, mark.x, mark.y)), position);
}

[[kernel]] void outline_seeds(Write output [[texture(0)]], Read claims [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(metal::select(float4(-1.0F), float4(position.xyxy), claims.read(position).xxyy > 0.0F), position);
}

[[kernel]] void jump_flood(Write output [[texture(0)]], Read labels [[texture(1)]], constant Jump_flood& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const int2 own = int2(position);
    const float4 label = labels.read(position);
    const auto flooded = [&](const thread auto& self, const int tap, const float4 best, const int2 distances) -> float4 {
        const int cell = tap + tap / 4;
        const uint2 at = uint2(own + parameters.step * int2(cell % 3 - 1, cell / 3 - 1));
        const float4 candidate = metal::all(at < uint2(labels.get_width(), labels.get_height())) ? labels.read(at) : best;
        const int2 separations = outline_distances(own, candidate);
        const float4 nearest = metal::select(best, candidate, (separations < distances).xxyy);
        return tap < 7 ? self(self, tap + 1, nearest, metal::min(separations, distances)) : nearest;
    };
    output.write(flooded(flooded, 0, label, outline_distances(own, label)), position);
}

[[kernel]] void outlines(Write output [[texture(0)]],
                         Read labels [[texture(1)]],
                         Read claims [[texture(2)]],
                         Read light [[texture(3)]],
                         Read taper [[texture(4)]],
                         Read layer [[texture(5)]],
                         constant Outlines_parameters& parameters [[buffer(0)]],
                         const uint2 position [[thread_position_in_grid]],
                         const uint index [[thread_index_in_threadgroup]]) {
    const float4 seeds = labels.read(position);
    const int2 distances = outline_distances(int2(position), seeds);
    const float3 side = metal::select(float3(seeds.zw, parameters.alignment), float3(seeds.xy, -parameters.alignment), bool3(distances.x <= distances.y));
    const float4 held = parameters.first != 0 ? float4(0.0F) : layer.read(position);
    const constant rasm_metal_projection_parameters& lens = parameters.camera.lens;
    const bool perspective = lens.kind != rasm_metal_projection_code_orthographic;
    threadgroup float spanned;
    const auto world = [&] {
        return metal::distance(projection_point(lens, extent_of(lens) * 0.5F + float2(1.0F, 0.0F), float(perspective)), projection_point(lens, extent_of(lens) * 0.5F, float(perspective)));
    };
    const float span = parameters.has_world != 0 ? shared(spanned, index, world) : 0.0F;
    const auto width = [&](const float depth) {
        const float stroke = parameters.has_world != 0 ? metal::min(parameters.meters / metal::select(1.0F, metal::abs(depth), perspective) / span, parameters.pixels) : parameters.pixels;
        const float3 scale = parameters.has_taper != 0 ? ramp_sample(taper, 0U, taper.get_width(), 0.0F, parameters.near / depth).rgb : float3(1.0F);
        return stroke * metal::max3(scale.r, scale.g, scale.b);
    };
    const float cover = side.x >= 0.0F ? width(claims.read(uint2(side.xy)).z) * (1.0F + side.z) / 2.0F - metal::sqrt(float(metal::min(distances.x, distances.y))) : 0.0F;
    output.write(held + (1.0F - held.a) * metal::saturate(cover) * float4(light.read(uint2(0, 0)).rgb, 1.0F), position);
}
