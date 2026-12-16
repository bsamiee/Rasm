#include <metal_stdlib>

#include "graphics/imaging/optics/flares.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler linear_zero(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_zero);

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto anchor_point(const Anchor_parameters anchor) -> float3 {
    const Projected source = anchor.projected == 0U    ? Projected{float2(anchor.position), INFINITY}
                             : anchor.target.w != 0.0F ? camera_pixel(anchor.camera, float4(float4(anchor.target).xyz, 1.0F))
                                                       : distant(anchor.camera, float4(anchor.target).xyz);
    return present(float3(source.point, source.depth), present(source.point));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void flare_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal_table_texture table [[texture(1)]],
    metal::texture2d<float, metal::access::read> visibility [[texture(2)]],
    constant Flare_layer& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float4 seen = visibility.read(uint2(0U));
    const float visible = seen.a > 0.0F ? seen.r : 1.0F;
    const float3 source = anchor_point(parameters.anchor);
    const bool projected = !metal::isnan(source.z);
    const auto light = [&] {
        const float side = float(metal::min(output.get_width(), output.get_height()));
        const metal::float3x2 frame = transform(parameters.frame);
        const float2 point = frame * float3(float2(position), 1.0F);
        const float2 at = frame * float3(source.xy - 0.5F, 1.0F);
        const float2 offset = point - at;
        const float reach = metal::fast::length(offset);
        const constant Flare_spectra& spectra = parameters.spectra;
        const auto colored = [&](const Flare_ramp ramp, const float4 share) __attribute__((always_inline)) {
            const float4 color = metal::any(share.rgb > 0.0F) ? ramp_sample(table, ramp.first, ramp.count, ramp.offset, share.a) : float4(0.0F);
            return metal::fmax(share.rgb, 0.0F) * (color.rgb * color.a);
        };
        const auto hotspot = [&] {
            const Field_sample disc = {(reach - parameters.hotspot_size) * side, 2.0F * parameters.hotspot_size * side};
            return float4(float3(parameters.hotspot_gain * field_coverage(disc, 0.0F, parameters.hotspot_band)), reach / parameters.hotspot_size);
        };
        const auto starburst = [&] {
            const float share = reach / parameters.starburst_length;
            const float fade = metal::saturate(1.0F - share);
            const float4 streak = float4(parameters.starburst_density / math_tau * (reach > 0.0F ? offset / reach : float2(1.0F, 0.0F)), parameters.shimmer, 0.0F);
            const float level =
                fade > 0.0F ? metal::fast::powr(metal::max(2.0F * basis_sample(parameters.streaks, streak, seeded(parameters.field)).value - 1.0F, FLT_MIN), parameters.starburst_sharpness) : 0.0F;
            return float4(float3(parameters.starburst_gain * level * fade * fade), share);
        };
        const auto bar = [&] {
            const float2 turn = float2(parameters.bar_turn);
            const float share = metal::abs(wedge(offset, turn)) / parameters.bar_length;
            const float fade = metal::saturate(1.0F - share);
            return float4(float3(parameters.bar_gain * fade * fade * field_stroke(metal::dot(offset, turn) * side, parameters.bar_thickness, 1.0F)), share);
        };
        const auto ring = [&] {
            const float delta = metal::fast::distance(point, parameters.ring_magnification * at) - parameters.ring_radius;
            return float4(float3(parameters.ring_gain * field_stroke(delta * side, parameters.ring_width * side, parameters.ring_band)), delta / parameters.ring_width + 0.5F);
        };
        const auto reflection = [&, field = seeded(parameters.draws), outline = iris_outline(parameters.iris), weights = iris_weights(parameters.iris, parameters.fringe)](const int ghost)
                                    __attribute__((always_inline)) {
                                        const float2 draw = unit_draws(int4(ghost, 0, 0, 0), field).xy;
                                        const float place = (float(ghost) + 0.5F + parameters.ghost_variation * (draw.y - 0.5F)) / float(parameters.ghost_count);
                                        const float scale = metal::mix(parameters.ghost_first, parameters.ghost_last, place);
                                        const float shrink = 1.0F - parameters.ghost_variation * draw.x;
                                        const float radius = parameters.ghost_size * shrink;
                                        const float ramp = parameters.ghost_softness * radius + 1.0F;
                                        const float2 delta = (point - scale * at) * side;
                                        const float2 turned = metal::copysign(1.0F, scale) * delta * float2(1.0F, -1.0F);
                                        return shrink > 0.0F && metal::fast::length(delta) <= (parameters.iris.circumradius * radius + ramp / 2.0F) / metal::min(parameters.iris.squeeze, 1.0F)
                                                   ? float4(weights(outline(turned), radius, ramp).rgb * (parameters.ghost_gain / (shrink * shrink)), place)
                                                   : float4(0.0F);
                                    };
        const auto ghosts = [&](const auto& self, const int ghost, const float3 sum) -> float3 {
            return ghost < parameters.ghost_count ? self(self, ghost + 1, sum + colored(spectra.ghosts, reflection(ghost))) : sum;
        };
        const float3 lit = (parameters.hotspot_gain > 0.0F && parameters.hotspot_size > 0.0F ? colored(spectra.hotspot, hotspot()) : float3(0.0F))
                           + (parameters.starburst_gain > 0.0F && parameters.starburst_length > 0.0F ? colored(spectra.starburst, starburst()) : float3(0.0F))
                           + (parameters.bar_gain > 0.0F && parameters.bar_length > 0.0F ? colored(spectra.bar, bar()) : float3(0.0F))
                           + (parameters.ring_gain > 0.0F && parameters.ring_width > 0.0F ? colored(spectra.ring, ring()) : float3(0.0F));
        return parameters.ghost_gain > 0.0F && parameters.ghost_size > 0.0F ? ghosts(ghosts, 0, lit) : lit;
    };
    output.write(float4(projected && visible != 0.0F ? visible * light() : float3(0.0F), float(projected)), position);
}

[[kernel]] void flare_occlusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> depth [[texture(1)]],
    constant Flare_occlusion& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float3 source = anchor_point(parameters.anchor);
    const float2 pixel = metal::floor(source.xy - parameters.radius) + float2(position);
    const bool reached = metal::fast::distance(pixel + 0.5F, source.xy) <= parameters.radius || metal::all(pixel == metal::floor(source.xy));
    const bool inside = reached && metal::all(pixel >= 0.0F && pixel < float2(texture_extent(depth)));
    const bool clear = inside && !(depth.read(uint2(pixel)).r < source.z);
    output.write(float4(float(clear), 0.0F, 0.0F, float(inside)), position);
}

[[kernel]] void ray_occlusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant Ray_occlusion& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float3 source = anchor_point(parameters.anchor);
    const bool hidden = metal::all(position < texture_extent(depth)) && depth.read(position).r < source.z;
    output.write(hidden ? float4(0.0F) : light.read(position), position);
}

[[kernel]] void ray_march(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> light [[texture(1)]],
    metal_table_texture tint [[texture(2)]],
    constant Ray_march& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float3 source = anchor_point(parameters.anchor);
    const auto rays = [&] {
        const float2 point = float2(position) + 0.5F;
        const float distance = metal::max(1.0F, metal::fast::distance(source.xy, point));
        const float density = metal::max(1.0F - parameters.jitter, 0.0F);
        const float last = density * metal::floor(metal::min(parameters.reach, distance));
        const float offset = parameters.jitter == 0.0F ? 0.0F : unit_draws(int4(int2(position), 0, 0), seeded(parameters.seed)).x;
        const float2 step = (source.xy - point) / metal::max(distance * density, FLT_MIN);
        const float2 extent = float2(texture_extent(light));
        const auto marched = [&, portion = last > 0.0F ? 1.0F / last : 0.0F](const thread auto& self, const float taken, const float4 sum) -> float4 {
            const float2 at = point + taken * step;
            const float fade = 1.0F - taken * portion;
            return taken < last && metal::all(at >= 0.0F && at <= extent) ? self(self, taken + 1.0F, sum + fade * fade * float4(light.sample(linear_zero, at).rgb, 1.0F)) : sum;
        };
        const float4 sum = marched(marched, offset, float4(0.0F));
        return sum.a != 0.0F ? sum.rgb / sum.a : light.sample(linear_zero, point).rgb;
    };
    output.write(metal::isnan(source.z) ? float4(0.0F) : float4(parameters.gain * tint.read(uint2(0U)).rgb * rays(), 1.0F), position);
}
