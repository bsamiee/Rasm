#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/optics/edges.h"
#include "graphics/imaging/optics/outlines.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Edge>
inline auto marked(const metal::texture2d<float, metal::access::read> depth, const metal::texture2d<float, metal::access::read> prior, const uint first, const uint2 position, const Edge edge)
    -> float4 {
    const int2 extent = int2(texture_extent(depth));
    const auto crossed = [&](const int2 offset) {
        const int2 partner = int2(position) + offset;
        return metal::all(partner >= 0 && partner < extent) && edge(uint2(partner)) ? depth.read(uint2(partner)).r : NAN;
    };
    const float own = depth.read(position).r;
    const float4 others(crossed(int2(1, 0)), crossed(int2(-1, 0)), crossed(int2(0, 1)), crossed(int2(0, -1)));
    const float2 nearest = metal::fmin(others.xy, others.zw);
    const float4 held = first != 0U ? float4(0.0F, 0.0F, own, 0.0F) : prior.read(position);
    return float4(metal::max(held.xy, float2(metal::any(own < others), metal::any(own >= others))), metal::fmin(held.z, metal::fmin(nearest.x, nearest.y)), 0.0F);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

template <typename ID>
[[kernel]] void outlines_identity(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<ID, metal::access::read> guide [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    metal::texture2d<float, metal::access::read> prior [[texture(3)]],
    constant Outlines_identity_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(marked(depth, prior, parameters.first, position, [=, own = guide.read(position).r](const uint2 partner) { return guide.read(partner).r != own; }), position);
}

INSTANTIATE_KERNEL("outlines_identity", outlines_identity, float);
INSTANTIATE_KERNEL("outlines_uint_identity", outlines_identity, uint);
INSTANTIATE_KERNEL("outlines_int_identity", outlines_identity, int);

[[kernel]] void outlines_crease(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> guide [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    metal::texture2d<float, metal::access::read> prior [[texture(3)]],
    constant Outlines_crease_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float3 own = guide.read(position).rgb;
    const auto creased = [=, squared = metal::length_squared(own)](const uint2 partner) {
        const float3 other = guide.read(partner).rgb;
        const float other_squared = metal::length_squared(other);
        return squared > 0.0F && other_squared > 0.0F && metal::dot(own, other) < parameters.cosine * metal::sqrt(squared) * metal::sqrt(other_squared);
    };
    output.write(marked(depth, prior, parameters.first, position, creased), position);
}

[[kernel]] void outlines_silhouette(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> guide [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    metal::texture2d<float, metal::access::read> prior [[texture(3)]],
    constant Outlines_silhouette_parameters& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const int2 at = int2(position);
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const auto tap = [&](const int2 offset) { return guide.read(edge, at, offset).r; };
    const auto level_of = [&](const float distance) { return surface_depth(distance) ? (parameters.orthographic == 0U ? 1.0F / distance : distance) : 0.0F; };
    const auto steep = [&](const auto bend, const float level) { return bend * bend > parameters.step_squared * level * level; };
    const float depth_at_center = tap(int2(0));
    const float center = level_of(depth_at_center);
    const float4 depths(tap(int2(-1, 0)), tap(int2(0, -1)), tap(int2(1, 0)), tap(int2(0, 1)));
    const float4 neighbors(level_of(depths.x), level_of(depths.y), level_of(depths.z), level_of(depths.w));
    const float2 across = neighbors.xy - 2.0F * center + neighbors.zw;
    const bool2 own = steep(across, center);
    const auto bent = [&](const uint2 partner) {
        const int2 offset = int2(partner) - at;
        const uint axis = uint(offset.y != 0);
        const uint neighbor = axis + 2U * uint(offset[axis] > 0);
        const float level = neighbors[neighbor];
        const bool occlusion = (center > 0.0F && depths[neighbor] >= depth_background_limit) || (level > 0.0F && depth_at_center >= depth_background_limit);
        return occlusion || (own[axis] && steep(center + level_of(tap(2 * offset)) - 2.0F * level, level));
    };
    output.write(marked(depth, prior, parameters.first, position, bent), position);
}

[[kernel]] void outline_claim(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> marks [[texture(1)]],
    metal::texture2d<float, metal::access::read> claims [[texture(2)]],
    constant Outline_claim& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 mark = marks.read(position);
    const float claimed = parameters.first != 0 ? 0.0F : claims.read(position).w;
    output.write(float4(metal::select(float2(0.0F), mark.xy, claimed == 0.0F), mark.z, metal::max3(claimed, mark.x, mark.y)), position);
}

[[kernel]] void outline_seeds(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> claims [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(metal::select(float4(-1.0F), float4(position.xyxy), claims.read(position).xxyy > 0.0F), position);
}

[[kernel]] void jump_flood(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> labels [[texture(1)]], constant Jump_flood& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(jump_flood_step(labels, position, parameters.step), position);
}

[[kernel]] void outlines(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> labels [[texture(1)]],
    metal::texture2d<float, metal::access::read> claims [[texture(2)]],
    metal::texture2d<float, metal::access::read> light [[texture(3)]],
    metal::texture2d<float, metal::access::read> taper [[texture(4)]],
    metal::texture2d<float, metal::access::read> layer [[texture(5)]],
    constant Outlines_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint seed = as_type<uint>(parameters.seed);
    const float2 pixel = float2(position);
    const auto wandering = [&] {
        const float2 site = pixel / parameters.spacing;
        return pixel + parameters.wobble * float2(gradient_noise(site, branch(seed, 0U)), gradient_noise(site, branch(seed, 1U)));
    };
    const float2 at = parameters.wobble > 0.0F ? wandering() : pixel;
    const float4 held = parameters.first != 0 ? float4(0.0F) : layer.read(position);
    const auto painted = [&](const float2 point, const float alignment) {
        const float2 offset = at - point;
        const float distance = metal::length(offset);
        const float2 center = point + 0.5F;
        const float2 uv = center / float2(texture_extent(output));
        const float pixels = varied(parameters.pixels, uv);
        const float depth = parameters.has_world != 0U || parameters.has_taper != 0U ? claims.read(uint2(point)).z : 0.0F;
        const auto projected_width = [&] {
            const auto lens = parameters.camera.lens;
            const float2 normal = distance > 0.0F ? offset / distance : float2(1.0F, 0.0F);
            const float2 half_pixel = 0.5F * normal;
            const float span = metal::distance(projection_point(lens, center - half_pixel, depth), projection_point(lens, center + half_pixel, depth));
            return present(span) && span > 0.0F ? metal::min(parameters.meters / span, pixels) : pixels;
        };
        const float width = parameters.has_world != 0U && surface_depth(depth) ? projected_width() : pixels;
        const float3 scale = parameters.has_taper != 0U ? ramp_sample(taper, 0U, taper.get_width(), 0.0F, surface_depth(depth) ? parameters.near / depth : 0.0F).rgb : float3(1.0F);
        const float spread = (1.0F + alignment) * width * metal::max3(scale.r, scale.g, scale.b);
        const float coverage = stroke_coverage(offset, distance, spread);
        const auto unbroken = [&] {
            const float shade = 0.5F + 0.5F * gradient_noise(point / parameters.spacing, branch(seed, 2U));
            const float feather = metal::min(1.0F / parameters.spacing, 0.25F);
            return metal::smoothstep(parameters.breaks - feather, parameters.breaks + feather, shade);
        };
        return coverage > 0.0F && parameters.breaks > 0.0F ? coverage * unbroken() : coverage;
    };
    const auto inked = [&](const float4 seeds) {
        const float front = seeds.x >= 0.0F ? painted(seeds.xy, -parameters.alignment) : 0.0F;
        const float back = seeds.z >= 0.0F ? painted(seeds.zw, parameters.alignment) : 0.0F;
        return metal::max(front, back);
    };
    constexpr auto clamp = metal_wrap_mode_code_clamp;
    const float coverage =
        parameters.wobble > 0.0F ? bilinear(labels, at + 0.5F, clamp, clamp, float2(0.0F), [&](const float4 seeds) { return float4(inked(seeds)); }).r : inked(labels.read(position));
    output.write(coverage > 0.0F ? blend_normal_premul(coverage * light.read(uint2(0U)), held) : held, position);
}

[[kernel]] void image_seed_distance(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> labels [[texture(1)]]) {
    const uint2 position = grid_position();
    const float4 nearest = labels.read(position);
    output.write(float4(nearest.x >= 0.0F ? metal::fast::distance(float2(position), nearest.xy) : INFINITY), position);
}
