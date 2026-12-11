#include "graphics/imaging/optics/flares.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ANCHORS]

inline auto anchor_point(const thread Anchor_parameters& anchor) -> float3 {
    const Optional<Projected> source = anchor.projected == 0U    ? Optional<Projected>{{float2(anchor.position), INFINITY}, true}
                                       : anchor.target.w != 0.0F ? camera_pixel(anchor.camera, float4(anchor.target).xyz)
                                                                 : distant(anchor.camera, float4(anchor.target).xyz);
    return metal::select(float3(NAN), float3(source.value.point, source.value.depth), bool3(source.has_value && metal::all(metal::isfinite(source.value.point))));
}

// --- [ELEMENTS]

inline auto flare_hotspot(const thread Flare_layer& parameters, const float reach, const float side) -> float4 {
    const Field_sample disc = {(reach - parameters.hotspot_size) * side, 2.0F * parameters.hotspot_size * side};
    return float4(float3(parameters.hotspot_gain * field_coverage(disc, 0.0F, parameters.hotspot_band)), reach / parameters.hotspot_size);
}

inline auto flare_starburst(const thread Flare_layer& parameters, const float2 offset, const float reach) -> float4 {
    const float share = reach / parameters.starburst_length;
    const float fade = metal::saturate(1.0F - share);
    const float4 streak = float4(parameters.starburst_density / (2.0F * M_PI_F) * metal::select(float2(1.0F, 0.0F), offset / reach, bool2(reach > 0.0F)), parameters.shimmer, 0.0F);
    const float level = parameters.starburst_gain * fade > 0.0F
                            ? metal::pow(metal::max(0.0F, 2.0F * basis_sample(parameters.streaks, streak, seeded(parameters.field)).value - 1.0F), parameters.starburst_sharpness)
                            : 0.0F;
    return float4(float3(parameters.starburst_gain * level * fade * fade), share);
}

inline auto flare_bar(const thread Flare_layer& parameters, const float2 offset, const float side) -> float4 {
    const float2 turn = float2(parameters.bar_turn);
    const float share = metal::abs(wedge(offset, turn)) / parameters.bar_length;
    const float fade = metal::saturate(1.0F - share);
    return float4(float3(parameters.bar_gain * fade * fade * field_stroke(metal::dot(offset, turn) * side, parameters.bar_thickness, 1.0F)), share);
}

inline auto flare_ring(const thread Flare_layer& parameters, const float2 point, const float2 at, const float side) -> float4 {
    const float delta = metal::distance(point, parameters.ring_magnification * at) - parameters.ring_radius;
    return float4(float3(parameters.ring_gain * field_stroke(delta * side, parameters.ring_width * side, parameters.ring_band)), delta / parameters.ring_width + 0.5F);
}

inline auto flare_ghost(const thread Flare_layer& parameters, const float2 point, const float2 at, const float side, const int ghost, const uint field) -> float4 {
    const float2 draw = unit_draws(hashed(int4(ghost, 0, 0, 0), field).xy);
    const float place = (float(ghost) + 0.5F + parameters.ghost_variation * (draw.y - 0.5F)) / float(parameters.ghost_count);
    const float scale = metal::mix(parameters.ghost_first, parameters.ghost_last, place);
    const float shrink = 1.0F - parameters.ghost_variation * draw.x;
    const float radius = parameters.ghost_size * shrink;
    const float ramp = parameters.ghost_softness * radius + 1.0F;
    const float2 offset = (point - scale * at) * side;
    const float2 turned = metal::copysign(1.0F, scale) * offset * float2(1.0F, -1.0F);
    return metal::length(offset) <= (parameters.iris.circumradius * radius + ramp / 2.0F) / metal::min(parameters.iris.squeeze, 1.0F)
               ? float4(iris_weights(parameters.iris, parameters.fringe)(iris_outline(parameters.iris)(turned), radius, ramp).rgb * (parameters.ghost_gain / (shrink * shrink)), place)
               : float4(0.0F);
}

inline auto flare_light(const thread Flare_layer& parameters, const rasm_metal_table_texture table, const float2 point, const float2 at, const float side) -> float3 {
    const float2 offset = point - at;
    const float reach = metal::length(offset);
    const uint count = table.get_width() / 5U;
    const auto colored = [&](const uint element, const float4 share) -> float3 {
        const float4 color = metal::any(share.rgb > 0.0F) ? ramp_sample(table, element * count, count, 0.0F, share.a) : float4(0.0F);
        return metal::fmax(share.rgb, 0.0F) * (color.rgb * color.a);
    };
    const auto ghosts = [&](const thread auto& self, const uint field, const int ghost, const float3 sum) -> float3 {
        return ghost < parameters.ghost_count ? self(self, field, ghost + 1, sum + colored(4U, flare_ghost(parameters, point, at, side, ghost, field))) : sum;
    };
    const float3 lit = colored(0U, flare_hotspot(parameters, reach, side)) + colored(1U, flare_starburst(parameters, offset, reach)) + colored(2U, flare_bar(parameters, offset, side))
                       + colored(3U, flare_ring(parameters, point, at, side));
    return parameters.ghost_gain > 0.0F ? ghosts(ghosts, seeded(parameters.draws), 0, lit) : lit;
}

// --- [RAYS]

inline auto ray_marched(const thread Ray_march& parameters, const metal::texture2d<float, metal::access::read> light, const float2 source, const uint2 position) -> float3 {
    const float2 point = float2(position) + 0.5F;
    const float distance = metal::max(1.0F, metal::distance(source, point));
    const float density = 1.0F - parameters.jitter;
    const float last = density * metal::floor(metal::min(parameters.reach, distance));
    const float portion = 1.0F / last;
    const float offset = parameters.jitter == 0.0F ? 0.0F : unit_draws(hashed(int4(int2(position), 0, 0), seeded(parameters.seed))).x;
    const float2 step = (source - point) / (distance * density);
    const float2 extent = float2(light.get_width(), light.get_height());
    const auto marched = [&](const thread auto& self, const int index, const float4 sum) -> float4 {
        const float taken = float(index) + offset;
        const float2 at = point + taken * step;
        const float fade = 1.0F - taken * portion;
        return taken < last && metal::all(at >= 0.0F && at <= extent)
                   ? self(self, index + 1, sum + fade * fade * float4(bilinear(light, at, rasm_metal_wrap_mode_code_black, rasm_metal_wrap_mode_code_black).rgb, 1.0F))
                   : sum;
    };
    const float4 sum = marched(marched, 0, float4(0.0F));
    return sum.a != 0.0F ? sum.rgb / sum.a : texel(light, int2(position), rasm_metal_wrap_mode_code_black, rasm_metal_wrap_mode_code_black).rgb;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void flare_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            rasm_metal_table_texture table [[texture(1)]],
                            metal::texture2d<float, metal::access::read> visibility [[texture(2)]],
                            constant Flare_layer& parameters [[buffer(0)]],
                            constant rasm_metal_grid_origin& origin [[buffer(1)]],
                            const uint2 within [[thread_position_in_grid]],
                            const uint index [[thread_index_in_threadgroup]]) {
    const uint2 position = grid_position(within, origin);
    const float4 seen = visibility.read(uint2(0U));
    const float visible = metal::select(1.0F, seen.r, seen.a > 0.0F);
    threadgroup float3 anchored;
    const float3 source = shared(anchored, index, [&] {
        const Anchor_parameters anchor = parameters.anchor;
        return anchor_point(anchor);
    });
    const bool present = !metal::isnan(source.z);
    const float side = float(metal::min(output.get_width(), output.get_height()));
    const metal::float3x2 frame = transform(parameters.frame);
    const auto evaluated = [&] {
        const Flare_layer local = parameters;
        return visible * flare_light(local, table, frame * float3(float2(position), 1.0F), frame * float3(source.xy - 0.5F, 1.0F), side);
    };
    const float3 light = present && visible != 0.0F ? evaluated() : float3(0.0F);
    output.write(float4(light, float(present)), position);
}

[[kernel]] void flare_occlusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> depth [[texture(1)]],
                                constant Flare_occlusion& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]],
                                const uint index [[thread_index_in_threadgroup]]) {
    threadgroup float3 anchored;
    const float3 source = shared(anchored, index, [&] {
        const Anchor_parameters anchor = parameters.anchor;
        return anchor_point(anchor);
    });
    const float2 pixel = metal::floor(source.xy - parameters.radius) + float2(position);
    const bool reached = metal::distance(pixel + 0.5F, source.xy) <= parameters.radius || metal::all(pixel == metal::floor(source.xy));
    const bool inside = reached && metal::all(pixel >= 0.0F && pixel < float2(depth.get_width(), depth.get_height()));
    const bool clear = inside && !(depth.read(uint2(pixel)).r < source.z);
    output.write(float4(float(clear), 0.0F, 0.0F, float(inside)), position);
}

[[kernel]] void ray_occlusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> light [[texture(1)]],
                              metal::texture2d<float, metal::access::read> depth [[texture(2)]],
                              constant Ray_occlusion& parameters [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]],
                              const uint index [[thread_index_in_threadgroup]]) {
    threadgroup float3 anchored;
    const float3 source = shared(anchored, index, [&] {
        const Anchor_parameters anchor = parameters.anchor;
        return anchor_point(anchor);
    });
    const bool hidden = metal::all(position < uint2(depth.get_width(), depth.get_height())) && depth.read(position).r < source.z;
    output.write(metal::select(light.read(position), float4(0.0F), bool4(hidden)), position);
}

[[kernel]] void ray_march(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                          metal::texture2d<float, metal::access::read> light [[texture(1)]],
                          rasm_metal_table_texture tint [[texture(2)]],
                          constant Ray_march& parameters [[buffer(0)]],
                          constant rasm_metal_grid_origin& origin [[buffer(1)]],
                          const uint2 within [[thread_position_in_grid]],
                          const uint index [[thread_index_in_threadgroup]]) {
    const uint2 position = grid_position(within, origin);
    threadgroup float3 anchored;
    const float3 source = shared(anchored, index, [&] {
        const Anchor_parameters anchor = parameters.anchor;
        return anchor_point(anchor);
    });
    const auto traced = [&] {
        const Ray_march local = parameters;
        return float4(ray_marched(local, light, source.xy, position), 1.0F);
    };
    const float4 marched = metal::isnan(source.z) ? float4(0.0F) : traced();
    output.write(float4(parameters.gain * tint.read(uint2(0U)).rgb, 1.0F) * marched, position);
}
