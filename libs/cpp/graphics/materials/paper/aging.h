#pragma once

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.3F) SUBJECT(age) material_foxing {
    packed_float3 core COLOR("Color white paper takes at the middle of a mark after one unit, red-brown over rusted iron, linear Rec.709");
    packed_float3 halo COLOR("Color it takes around that, linear Rec.709");
    float rusting PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Mean units at that middle, 0 for the soft marks of mold alone") USUAL(0.0F, 4.0F);
    float browning PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Mean units of the halo") USUAL(0.0F, 2.0F);
    float edge_reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of the band of damp along a sheet edge where the full stain develops, 0 for even staining");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between marks where their number is as stated, 0 for none") USUAL(0.005F, 0.05F);
    float size PARAMETER(parameter_unit_meter, 0.00005F, 0.05F, "Diameter of the largest mark, halo included") USUAL(0.001F, 0.008F);
    float least PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Diameter of the smallest mark over that") USUAL(0.1F, 0.6F);
    float middle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Distance over which the middle fades, as its standard deviation over the radius of the mark") USUAL(0.05F, 0.6F);
    float variation PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of both units from mark to mark") USUAL(0.0F, 0.8F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a halo strays along the fibers, over its radius") USUAL(0.1F, 0.5F);
    material_clustering clustering MEANING("Where marks crowd, as toward a damp gutter or an edge. Two kinds of one seed crowd in the same places, as specks inside a blot");
    uint32_t seed SEED("Draw of the marks");
    STAGE
} material_foxing;

typedef struct ROLE(wear, 0.3F) SUBJECT(age) material_cockling {
    material_roughness waves MEANING("Height the sheet dried or swelled to, its crests along the grain of a machine-made sheet");
    float fluting PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Further height at an edge, which takes up damp first, over the height in the middle") USUAL(0.0F, 4.0F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance from the edge over which that fades") USUAL(0.01F, 0.1F);
    float damp PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores still holding water");
    uint32_t seed SEED("Draw of the waves");
    STAGE
} material_cockling;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_foxing::operator()(const Surface_state held) const -> Surface_state {
    constexpr float border = 0.5F;
    constexpr float filled = 0.575F;
    constexpr float narrowest = 0x1p-10F;
    const Surface_location at = held.stock;
    const uint crowds = branch(seed, 0U);
    const auto spotted = [&]() __attribute__((always_inline)) {
        const float frayed = raggedness * undulation(at, float3(0.5F * size), branch(seed, 1U)).value;
        const float rusted = metal::max(middle * middle, narrowest);
        const float edge = metal::exp(-0.5F / rusted);
        const auto marked = [&](const float2 sum, const Boolean_element<2>& mark) {
            const float2 local = mark.local.value();
            const float away = metal::length(local) * (1.0F + frayed);
            const float2 doses = metal::exp(variation * (normal_quantile(metal::clamp(mark.draw.zw, FLT_EPSILON, 1.0F - FLT_EPSILON)) - 0.5F * variation));
            const float rust = metal::max(metal::exp(-0.5F * away * away / rusted) - edge, 0.0F) / (1.0F - edge);
            const bool grown = mark.draw.y < clustering.accepted(at.shifted(float3(local * -mark.radius, 0.0F)).widened(0.0F), 2.0F * mark.radius, crowds);
            return grown ? sum + doses * float2(rust, metal::smoothstep(0.0F, border, 1.0F - away)) : sum;
        };
        const float ceiling = clustering.ceiling();
        const float kept = clustering.crowd(at, crowds).content.value / ceiling;
        const Boolean_model law{.size = size, .least = least, .spacing = spacing * metal::rsqrt(ceiling), .stray = raggedness, .kept = kept};
        const auto thinned = [&](const float2 sum, const float2 drawn, const Boolean_level level) {
            const float2 mean = level.share * float2(2.0F * rusted - edge / (1.0F - edge), filled) * law.kept;
            return sum + metal::mix(mean, drawn, level.seen);
        };
        const float damp = edge_reach > 0.0F ? bordering(held, -min(held.edge, 0.0F), edge_reach).value : 1.0F;
        const float2 doses = boolean_fold<2>(law, at, branch(seed, 2U), float2(0.0F), marked, thinned) * float2(rusting, browning) * damp;
        const Band_spectrum matter = Pigment::from(float3(core)).absorption * doses.x + Pigment::from(float3(halo)).absorption * doses.y;
        return redyed(held, [&](const Band_spectrum own) { return own + matter; });
    };
    return spacing > 0.0F && rusting + browning > 0.0F ? spotted() : held;
}

[[gnu::always_inline]] inline auto material_cockling::operator()(const Surface_state held) const -> Surface_state {
    const Dual<2> swelled = bordering(held, -min(held.edge, 0.0F), reach) * fluting + 1.0F;
    return held.with<&Surface_state::moisture>(Differential(max(held.moisture.field(), damp))).raised(waves(held.site, seed) * swelled);
}

#endif
