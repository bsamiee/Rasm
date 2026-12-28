#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "regions.h"
#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/effects/effect.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_layer_most_tube_breaks = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(age) effect_layer_tube_break {
    packed_float2 center MEANING("Points from the corner of the layer");
    float radius PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points around it in which the gas is dark");
} effect_layer_tube_break;

typedef struct SUBJECT(light) effect_layer_tube {
    simd_float4 gas MEANING("Light of the gas where it is deepest, and its opacity there");
    simd_float4 core MEANING("Light of the hot middle, and its opacity");
    simd_float4 glass MEANING("Color of the tube, and its opacity at the rim, where it is seen without lit gas");
    packed_float3 bloom MEANING("Light around the tube, at the tube itself");
    packed_float3 wall MEANING("Light the wall behind returns, where it is brightest");
    packed_float2 bloom_reach PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Radius in points of the light around the tube, and radii over which it ends") USUAL(0.0F, 64.0F);
    packed_float2 wall_reach PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Radius in points of the light on the wall, and radii over which it ends") USUAL(0.0F, 64.0F);
    packed_float2 wall_offset MEANING("Points right and down from the tube to its light on the wall");
    float place PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Points from the outline to the middle of the tube, negative inside") USUAL(-16.0F, 16.0F);
    float width PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points across the tube") USUAL(1.0F, 24.0F);
    float core_width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of the hot middle over that of the tube");
    float falloff PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Power of the way of a ray through the gas. 0 for an even band, 1 for clear gas, more for a narrower glow") USUAL(0.0F, 4.0F);
    float power PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on all light, 0 for a tube that is off") USUAL(0.0F, 4.0F);
    float flicker PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that flickers");
    float flickers MEANING("Flickers since the start");
    float left PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bloom left around a break");
    float glare PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Opacity a unit of light takes on, as an optical depth, for a target that cannot add light. 0 where it can") USUAL(0.0F, 2.0F);
    effect_layer_outline_source source MEANING("Outline the tube follows");
    float flow PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points over which regions run together") USUAL(0.0F, 32.0F);
    uint32_t regions PARAMETER(parameter_unit_one, 0U, effect_layer_most_regions, "effect_layer_region rows after the record");
    uint32_t breaks PARAMETER(parameter_unit_one, 0U, effect_layer_most_tube_breaks, "effect_layer_tube_break rows after those");
    uint32_t seed;
    uint32_t reserved[2];
} effect_layer_tube;

static_assert(sizeof(effect_layer_tube_break) == 12U && alignof(effect_layer_tube_break) == 4U);
static_assert(sizeof(effect_layer_tube) == 160U && alignof(effect_layer_tube) == 16U && __builtin_offsetof(effect_layer_tube, place) == 96U && __builtin_offsetof(effect_layer_tube, source) == 132U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Share of its light a tube sheds at a distance in points, for a radius in points and the radii over which it ends") static inline float effect_layer_tube_glow(
    const float away, const simd_float2 reach) {
    const float squared = (away / reach.x) * (away / reach.x);
    const float end = squared / (reach.y * reach.y);
    const float open = end < 1.0F ? 1.0F - end * end : 0.0F;
    return reach.x > 0.0F && reach.y > 0.0F ? open * open / (1.0F + squared) : 0.0F;
}

#ifndef __METAL_VERSION__
static inline float effect_layer_tube_spread(const effect_layer_tube tube) {
    const float bloom = tube.bloom_reach.x * tube.bloom_reach.y;
    const float wall =
        tube.wall_reach.x * tube.wall_reach.y + (__builtin_fabsf(tube.wall_offset.x) > __builtin_fabsf(tube.wall_offset.y) ? __builtin_fabsf(tube.wall_offset.x) : __builtin_fabsf(tube.wall_offset.y));
    return tube.place + 0.5F * tube.width + (bloom > wall ? bloom : wall);
}
#else

MEANING("Mean way of the rays of a band through a round tube, over that through its middle, to the power of the falloff") static inline auto tube_path(
    const float distance, const float width, const float band, const float falloff) -> float {
    constexpr float4 nodes(-0.86113631F, -0.33998104F, 0.33998104F, 0.86113631F);
    constexpr float4 weights(0.17392742F, 0.32607258F, 0.32607258F, 0.17392742F);
    const float2 ends = metal::clamp((2.0F * distance + band * float2(-1.0F, 1.0F)) / width, -1.0F, 1.0F);
    const float4 places = 0.5F * (ends.x + ends.y) + 0.5F * (ends.y - ends.x) * nodes;
    const float4 depths = metal::powr(metal::max(1.0F - places * places, FLT_MIN), 0.5F * falloff);
    return width > 0.0F ? 0.5F * (ends.y - ends.x) * width / band * metal::dot(depths, weights) : 0.0F;
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread effect_layer_tube& tube, const Layer_site<Layer> layer) -> Lit_layer {
    const Site at = layer;
    const device effect_layer_region* const regions = at.items<effect_layer_region>();
    const auto breaks = reinterpret_cast<const device effect_layer_tube_break*>(regions + tube.regions);
    const auto outline = [&](const Site from) { return outline_contour(from, tube.source, tube.flow, regions, tube.regions); };
    const Shape_contour contour = outline(at);
    const float2 point = at.position - at.bounds.xy;
    const float distance = metal::abs(contour.distance - tube.place);
    const float band = at.pixel * metal::max(metal::length(contour.slope), 0x1p-4F);
    const float gap = fold(Steps<effect_layer_most_tube_breaks>(tube.breaks), float(INFINITY), [&](const uint index, const float nearest) {
        const effect_layer_tube_break broken = breaks[index];
        return metal::min(nearest, metal::distance(point, float2(broken.center)) - broken.radius);
    });
    const float open = tube.breaks > 0U ? shape_coverage(-gap, at.pixel) : 1.0F;
    const float gas = open * tube_path(distance, tube.width, band, tube.falloff);
    const float core = open * outline_coverage(distance, tube.width * tube.core_width, band);
    const float rim = outline_coverage(distance, tube.width, band) - tube_path(distance, tube.width, band, 1.0F);
    const auto returned = [&] { return effect_layer_tube_glow(metal::abs(outline(with<&Site::position>(at, at.position - float2(tube.wall_offset))).distance - tube.place), float2(tube.wall_reach)); };
    const float wall = tube.wall_reach.x > 0.0F ? returned() : 0.0F;
    const float bloom = metal::mix(tube.left, 1.0F, open) * effect_layer_tube_glow(metal::max(distance - 0.5F * tube.width, 0.0F), float2(tube.bloom_reach));
    const auto flickering = [&] {
        const int tick = int(metal::floor(tube.flickers));
        const auto draw = [&](const int index) { return unit_draws(int2(index, 0), tube.seed).x; };
        return metal::mix(1.0F, metal::mix(draw(tick), draw(tick + 1), smootherstep(metal::fract(tube.flickers))), tube.flicker);
    };
    const float power = tube.power * (tube.flicker > 0.0F ? flickering() : 1.0F);
    const float3 light = power * (wall * float3(tube.wall) + bloom * float3(tube.bloom) + gas * float4(tube.gas).rgb + core * float4(tube.core).rgb);
    const float hidden = metal::saturate((gas * tube.gas.a + core * tube.core.a) * metal::saturate(power));
    const float glass = (1.0F - hidden) * metal::saturate(rim) * tube.glass.a;
    const float glare = -expm1(-tube.glare * metal::max3(light.r, light.g, light.b));
    return {float4(glass * float4(tube.glass).rgb, metal::max(hidden + glass, glare)), light};
}
#endif
