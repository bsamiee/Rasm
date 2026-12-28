#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "regions.h"
#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/effects/effect.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) effect_layer_bleed {
    simd_float4 color;
    packed_float2 heading MEANING("Unit direction of the fibers of the page, right and down");
    float fiber PARAMETER(parameter_unit_drawing, 0x1p-10F, INFINITY, "Points from one fiber to the next") USUAL(0.5F, 8.0F);
    float length PARAMETER(parameter_unit_one, 1.0F, INFINITY, "Times a fiber is longer than that") USUAL(1.0F, 16.0F);
    float spread PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points the ink runs along the fibers once it is dry") USUAL(0.0F, 8.0F);
    float stroke PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points across the strokes of the shape, which decide how much ink there is to run") USUAL(0.5F, 32.0F);
    float share PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Longest run over the width of a stroke") USUAL(0.0F, 1.0F);
    float age PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the drying time that has passed. The ink runs by its square root, and pools toward the edge as it dries");
    float density PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Ink laid down");
    float response PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the page decides how much of the ink stays in a place");
    float settled PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Ink an even page keeps");
    float grain PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Ink the hollows of the page keep beyond that, and its hills lose") USUAL(0.0F, 1.0F);
    float depletion PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Ink the middle of a stroke loses to its edge") USUAL(0.0F, 1.0F);
    effect_layer_outline_source source MEANING("Outline the ink is laid in");
    float flow PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points over which regions run together") USUAL(0.0F, 32.0F);
    uint32_t regions PARAMETER(parameter_unit_one, 0U, effect_layer_most_regions, "effect_layer_region rows after the record");
    uint32_t seed;
    uint32_t reserved[3];
} effect_layer_bleed;

static_assert(sizeof(effect_layer_bleed) == 96U && alignof(effect_layer_bleed) == 16U && __builtin_offsetof(effect_layer_bleed, fiber) == 24U && __builtin_offsetof(effect_layer_bleed, source) == 68U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
static inline float effect_layer_bleed_reach(const effect_layer_bleed bleed) {
    const float most = bleed.stroke * bleed.share;
    return bleed.spread < most ? bleed.spread : most;
}
#else
template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread effect_layer_bleed& bleed, const Layer_site<Layer> layer) -> Lit_layer {
    const Site at = layer;
    const Shape_contour contour = outline_contour(at, bleed.source, bleed.flow, at.items<effect_layer_region>(), bleed.regions);
    const float width = metal::max(bleed.stroke, at.pixel);
    const float reach = metal::min(bleed.spread, width * bleed.share) * metal::sqrt(metal::saturate(bleed.age));
    const auto soaked = [&] {
        const float2 heading(bleed.heading);
        const float2 point = (at.position - at.bounds.xy) / bleed.fiber;
        const float2 along(metal::dot(point, heading) / bleed.length, heading.x * point.y - heading.y * point.x);
        const float footprint = frequency_clamp(at.pixel / bleed.fiber);
        const float run = 1.0F - metal::abs(perlin_noise<float>(along, bleed.seed)) * footprint;
        const float hollow = perlin_noise<float>(point, branch(bleed.seed, 1U)) * footprint;
        const float middle = metal::saturate(-2.0F * contour.distance / width);
        const float kept = metal::saturate(bleed.settled + bleed.grain * hollow - bleed.depletion * bleed.age * middle);
        const float steepness = metal::max(metal::length(contour.slope), 0x1p-4F);
        return premultiply(float4(bleed.color), shape_coverage(contour.distance - reach * run, at.pixel * steepness) * bleed.density * metal::mix(1.0F, kept, bleed.response));
    };
    return {contour.distance < reach + at.pixel ? soaked() : float4(0.0F), float3(0.0F)};
}
#endif
