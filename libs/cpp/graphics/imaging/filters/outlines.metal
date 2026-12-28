#include <metal_stdlib>

#include "distance_transform.h"
#include "edges.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/textures.h"
#include "outlines.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float farthest_partner = 1.5F;

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename ID>
inline auto crossing(const metal::texture2d<ID, metal::access::read> guide, const uint2 position, const Outlines_identity_parameters) {
    return [=, own = guide.read(position).r](const uint2 partner) { return guide.read(partner).r != own; };
}

inline auto crossing(const metal::texture2d<float, metal::access::read> guide, const uint2 position, const Outlines_crease_parameters crease) {
    return [=, own = guide.read(position).rgb](const uint2 partner) {
        const float3 other = guide.read(partner).rgb;
        const float2 squared(metal::length_squared(own), metal::length_squared(other));
        return metal::all(squared > 0.0F) && metal::dot(own, other) < crease.cosine * metal::sqrt(squared.x) * metal::sqrt(squared.y);
    };
}

inline auto crossing(const metal::texture2d<float, metal::access::read> guide, const uint2 position, const Outlines_silhouette_parameters silhouette) {
    const int2 at = int2(position);
    const auto tap = [=](const int2 offset) { return clamped(guide, at, offset).r; };
    const auto level_of = [=](const float distance) { return surface_depth(distance) ? (silhouette.orthographic == 0U ? 1.0F / distance : distance) : 0.0F; };
    const auto steep = [=](const auto bend, const float level) { return bend * bend > silhouette.step_squared * level * level; };
    const float own = tap(int2(0));
    const float center = level_of(own);
    const float4 depths(tap(int2(-1, 0)), tap(int2(0, -1)), tap(int2(1, 0)), tap(int2(0, 1)));
    const float4 neighbors(level_of(depths.x), level_of(depths.y), level_of(depths.z), level_of(depths.w));
    return [=, bent = steep(neighbors.xy - 2.0F * center + neighbors.zw, center)](const uint2 partner) {
        const int2 offset = int2(partner) - at;
        const uint axis = uint(offset.y != 0);
        const uint neighbor = axis + 2U * uint(offset[axis] > 0);
        const float level = neighbors[neighbor];
        const bool occlusion = (center > 0.0F && depths[neighbor] >= depth_background_limit) || (level > 0.0F && own >= depth_background_limit);
        return occlusion || (bent[axis] && steep(center + level_of(tap(2 * offset)) - 2.0F * level, level));
    };
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Marks, typename Guide>
[[kernel]] void outline_marks(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<Guide, metal::access::read> guide [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    metal::texture2d<float, metal::access::read> prior [[texture(3)]],
    constant Marks& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int2 extent = int2(texture_extent(depth));
    const auto edge = crossing(guide, position, parameters);
    const auto crossed = [&](const int2 offset) {
        const int2 partner = int2(position) + offset;
        return metal::all(partner >= 0 && partner < extent) && edge(uint2(partner)) ? depth.read(uint2(partner)).r : NAN;
    };
    const float own = depth.read(position).r;
    const float4 others(crossed(int2(1, 0)), crossed(int2(0, 1)), crossed(int2(-1, 0)), crossed(int2(0, -1)));
    const float2 nearest = metal::fmin(others.xy, others.zw);
    const bool4 level = own == others;
    const bool4 leading(true, true, false, false);
    const float2 sides(metal::any(own < others || (level && leading)), metal::any(own > others || (level && !leading)));
    const float4 held = parameters.first != 0U ? float4(0.0F, 0.0F, own, 0.0F) : prior.read(position);
    output.write(float4(metal::max(held.xy, sides), metal::fmin(held.z, metal::fmin(nearest.x, nearest.y)), 0.0F), position);
}

INSTANTIATE_KERNEL("outlines_identity", outline_marks, Outlines_identity_parameters, float);
INSTANTIATE_KERNEL("outlines_uint_identity", outline_marks, Outlines_identity_parameters, uint);
INSTANTIATE_KERNEL("outlines_int_identity", outline_marks, Outlines_identity_parameters, int);
INSTANTIATE_KERNEL("outlines_crease", outline_marks, Outlines_crease_parameters, float);
INSTANTIATE_KERNEL("outlines_silhouette", outline_marks, Outlines_silhouette_parameters, float);

[[kernel]] void outline_claim(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> marks [[texture(1)]],
    metal::texture2d<float, metal::access::read> claims [[texture(2)]],
    constant Outline_claim& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 mark = marks.read(position);
    const float claimed = parameters.first != 0 ? 0.0F : claims.read(position).w;
    output.write(float4(metal::select(float2(0.0F), mark.xy, claimed == 0.0F), mark.z, metal::max3(claimed, mark.x, mark.y)), position);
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
    const auto inked = [&](const float4 label) {
        const int4 sites = flood_sites(label);
        const float4 offsets = at.xyxy - float4(sites);
        const float2 reach = metal::select(float2(INFINITY), float2(metal::length(offsets.xy), metal::length(offsets.zw)), sites.xz >= 0);
        const bool behind = reach.y < reach.x;
        const bool paired = metal::abs(reach.x - reach.y) < farthest_partner;
        const auto painted = [&](const int2 site) {
            const float2 across = behind == paired ? offsets.xy : offsets.zw;
            const float2 center = float2(site) + 0.5F;
            const float pixels = varied(parameters.pixels, center / float2(texture_extent(output)));
            const float depth = parameters.has_world_width != 0U || parameters.has_taper != 0U ? claims.read(uint2(site)).z : 0.0F;
            const auto projected_width = [&] {
                const auto lens = parameters.camera.lens;
                const float2 half_pixel = 0.5F * (metal::any(across != 0.0F) ? metal::normalize(across) : float2(1.0F, 0.0F));
                const float span = metal::distance(projection_point(lens, center - half_pixel, depth), projection_point(lens, center + half_pixel, depth));
                return present(span) && span > 0.0F ? metal::min(parameters.meters / span, pixels) : pixels;
            };
            const float tapered = parameters.has_taper != 0U ? channel_range(ramp_sample(taper, 0U, taper.get_width(), 0.0F, surface_depth(depth) ? parameters.near / depth : 0.0F).rgb).y : 1.0F;
            const float width = tapered * (parameters.has_world_width != 0U && surface_depth(depth) ? projected_width() : pixels);
            const float aligned = 0.5F * (reach.x + reach.y) + (behind ? -0.5F : 0.5F) * parameters.alignment * width;
            const float coverage = stroke_coverage(across, metal::abs(paired ? aligned : metal::min(reach.x, reach.y)), width);
            const auto unbroken = [&] {
                const float shade = normal_survival(-gradient_noise(float2(site) / parameters.spacing, branch(seed, 2U)) / noise_deviation);
                const float feather = metal::min(1.0F / parameters.spacing, 0.25F);
                return metal::smoothstep(parameters.breaks - feather, parameters.breaks + feather, shade);
            };
            return coverage > 0.0F && parameters.breaks > 0.0F ? coverage * unbroken() : coverage;
        };
        return metal::any(sites.xz >= 0) ? painted(behind ? sites.zw : sites.xy) : 0.0F;
    };
    constexpr auto clamp = metal_wrap_mode_code_clamp;
    const float coverage =
        parameters.wobble > 0.0F ? bilinear(labels, at + 0.5F, clamp, clamp, float2(0.0F), [&](const float4 label) { return float4(inked(label)); }).r : inked(labels.read(position));
    output.write(coverage > 0.0F ? source_over(coverage * light.read(uint2(0U)), held) : held, position);
}
