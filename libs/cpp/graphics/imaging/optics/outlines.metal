#include <metal_stdlib>

#include "graphics/imaging/optics/outlines.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Edge>
inline auto marked(const metal::texture2d<float, metal::access::read> depth, const metal::texture2d<float, metal::access::read> prior, const uint first, const uint2 position, const Edge edge)
    -> float4 {
    const auto crossed = [=](const uint2 partner) { return metal::all(partner < uint2(depth.get_width(), depth.get_height())) && edge(partner) ? depth.read(partner).r : NAN; };
    const float own = depth.read(position).r;
    const float4 others = float4(crossed(position + uint2(1, 0)), crossed(position - uint2(1, 0)), crossed(position + uint2(0, 1)), crossed(position - uint2(0, 1)));
    const float2 nearest = metal::min(others.xy, others.zw);
    const float4 held = first != 0 ? float4(0.0F, 0.0F, own, 0.0F) : prior.read(position);
    return float4(metal::max(held.xy, float2(metal::any(own < others), metal::any(own >= others))), metal::min3(held.z, nearest.x, nearest.y), 0.0F);
}

inline auto disparity_of(const float depth, const bool orthographic) -> float { return orthographic ? metal::select(depth, 0.0F, metal::isinf(depth)) : 1.0F / depth; }

template <typename Bend>
inline auto silhouette_step(const Bend bend, const float level, const float step_squared) {
    return bend * bend > step_squared * level * level;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void outline_disparity(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> guide [[texture(1)]],
    constant Outline_disparity& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    output.write(float4(disparity_of(guide.read(position).r, parameters.orthographic != 0U)), position);
}

[[kernel]] void outlines_identity(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> guide [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    metal::texture2d<float, metal::access::read> prior [[texture(3)]],
    constant Outlines_identity_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    output.write(marked(depth, prior, parameters.first, position, [=, own = guide.read(position).r](const uint2 partner) { return guide.read(partner).r != own; }), position);
}

[[kernel]] void outlines_crease(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> guide [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    metal::texture2d<float, metal::access::read> prior [[texture(3)]],
    constant Outlines_crease_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float3 own = guide.read(position).rgb;
    const auto creased = [=, squared = metal::length_squared(own)](const uint2 partner) {
        const float3 other = guide.read(partner).rgb;
        return metal::dot(own, other) < parameters.cosine * metal::sqrt(squared * metal::length_squared(other));
    };
    output.write(marked(depth, prior, parameters.first, position, creased), position);
}

[[kernel]] void outlines_silhouette(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> disparity [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    metal::texture2d<float, metal::access::read> prior [[texture(3)]],
    metal::texture2d<float, metal::access::read> across [[texture(4)]],
    metal::texture2d<float, metal::access::read> down [[texture(5)]],
    constant Outlines_silhouette_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const auto over = [=](const auto bend, const float level) { return silhouette_step(bend, level, parameters.step_squared); };
    const bool2 own = over(float2(across.read(position).r, down.read(position).r), disparity.read(position).r);
    const auto bent = [=](const uint2 partner) {
        const bool vertical = partner.y != position.y;
        return (vertical ? own.y : own.x) && over((vertical ? down : across).read(partner).r, disparity.read(partner).r);
    };
    output.write(marked(depth, prior, parameters.first, position, bent), position);
}

[[kernel]] void outlines_silhouette_fused(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> guide [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    metal::texture2d<float, metal::access::read> prior [[texture(3)]],
    constant Outlines_silhouette_fused_parameters& parameters [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const int2 at = int2(position);
    const uint2 extent(output.get_width(), output.get_height());
    const auto tap = [&](const int2 offset) {
        const uint2 sample = uint2(metal::clamp(at + offset, int2(0), int2(extent) - 1));
        return disparity_of(guide.read(sample).r, parameters.orthographic != 0U);
    };
    const float center = tap(int2(0));
    const float4 neighbors(tap(int2(-1, 0)), tap(int2(0, -1)), tap(int2(1, 0)), tap(int2(0, 1)));
    const float2 across = neighbors.xy - 2.0F * center + neighbors.zw;
    const bool2 own = silhouette_step(across, center, parameters.marking.step_squared);
    const auto bent = [&](const uint2 partner) {
        const int2 offset = int2(partner) - at;
        const bool vertical = offset.y != 0;
        const bool positive = offset.x + offset.y > 0;
        const auto near = [&] {
            const float level = neighbors[uint(vertical) + 2U * uint(positive)];
            const float outer = tap(2 * offset);
            const float first = positive ? center : outer;
            const float last = positive ? outer : center;
            return silhouette_step(first - 2.0F * level + last, level, parameters.marking.step_squared);
        };
        return metal::all(partner < extent) && own[uint(vertical)] && near();
    };
    output.write(marked(depth, prior, parameters.marking.first, position, bent), position);
}

[[kernel]] void outline_claim(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> marks [[texture(1)]],
    metal::texture2d<float, metal::access::read> claims [[texture(2)]],
    constant Outline_claim& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float4 mark = marks.read(position);
    const float claimed = parameters.first != 0 ? 0.0F : claims.read(position).w;
    output.write(float4(metal::select(float2(0.0F), mark.xy, claimed == 0.0F), mark.z, metal::max3(claimed, mark.x, mark.y)), position);
}

[[kernel]] void outline_seeds(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> claims [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(metal::select(float4(-1.0F), float4(position.xyxy), claims.read(position).xxyy > 0.0F), position);
}

[[kernel]] void jump_flood(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> labels [[texture(1)]],
    constant Jump_flood& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const uint2 extent(labels.get_width(), labels.get_height());
    output.write(jump_flood_step(position, extent, parameters.step, [&](const uint2 at) { return labels.read(at); }), position);
}

[[kernel]] void outlines(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> labels [[texture(1)]],
    metal::texture2d<float, metal::access::read> claims [[texture(2)]],
    metal::texture2d<float, metal::access::read> light [[texture(3)]],
    metal::texture2d<float, metal::access::read> taper [[texture(4)]],
    metal::texture2d<float, metal::access::read> layer [[texture(5)]],
    constant Outlines_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float4 seeds = labels.read(position);
    const int2 distances = seed_distances_squared(int2(position), seeds);
    const float3 side = metal::select(float3(seeds.zw, parameters.alignment), float3(seeds.xy, -parameters.alignment), bool3(distances.x <= distances.y));
    const float4 held = parameters.first != 0 ? float4(0.0F) : layer.read(position);
    const constant rasm_metal_projection_parameters& lens = parameters.camera.lens;
    const bool perspective = lens.kind != rasm_metal_projection_code_orthographic;
    const auto world = [&] {
        return metal::distance(projection_point(lens, extent_of(lens) * 0.5F + float2(1.0F, 0.0F), float(perspective)), projection_point(lens, extent_of(lens) * 0.5F, float(perspective)));
    };
    const float span = parameters.has_world != 0 ? world() : 0.0F;
    const auto width = [&](const float depth) {
        const float stroke = parameters.has_world != 0 ? metal::min(parameters.meters / metal::select(1.0F, metal::abs(depth), perspective) / span, parameters.pixels) : parameters.pixels;
        const float3 scale = parameters.has_taper != 0 ? ramp_sample(taper, 0U, taper.get_width(), 0.0F, parameters.near / depth).rgb : float3(1.0F);
        return stroke * metal::max3(scale.r, scale.g, scale.b);
    };
    const float cover = side.x >= 0.0F ? width(claims.read(uint2(side.xy)).z) * (1.0F + side.z) / 2.0F - metal::sqrt(float(metal::min(distances.x, distances.y))) : 0.0F;
    output.write(held + (1.0F - held.a) * metal::saturate(cover) * float4(light.read(uint2(0, 0)).rgb, 1.0F), position);
}
