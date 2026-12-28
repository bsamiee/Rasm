#pragma once

#include "graphics/materials/aggregates/clustering.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.3F) material_paper_aging {
    packed_float3 color COLOR("Color a thick stack of white paper takes after one unit of browning, linear Rec.709");
    float yellowing PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning of the whole sheet by its own acid and lignin") USUAL(0.0F, 2.0F);
    float rim PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning added at the edges, which soot and sour air reach first") USUAL(0.0F, 3.0F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Distance over which that fades") USUAL(0.003F, 0.04F);
    uint32_t seed MEANING("Draw of the rim");
    STAGE
} material_paper_aging;

typedef struct ROLE(wear, 0.3F) material_foxing {
    packed_float3 core COLOR("Color white paper takes at the middle of a mark after one unit, red-brown over rusted iron, linear Rec.709");
    packed_float3 halo COLOR("Color it takes around that, linear Rec.709");
    float rusting PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Mean units at that middle, 0 for the soft marks of mold alone") USUAL(0.0F, 4.0F);
    float browning PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Mean units of the halo") USUAL(0.0F, 2.0F);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between marks where their number is as stated, 0 for none") USUAL(0.005F, 0.05F);
    float size PARAMETER(parameter_unit_meter, 0.00005F, 0.05F, "Diameter of the largest mark, halo included") USUAL(0.001F, 0.008F);
    float least PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Diameter of the smallest mark over that") USUAL(0.1F, 0.6F);
    float middle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Distance over which the middle fades, as its standard deviation over the radius of the mark") USUAL(0.05F, 0.6F);
    float variation PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of both units from mark to mark") USUAL(0.0F, 0.8F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a halo strays along the fibers, over its radius") USUAL(0.1F, 0.5F);
    material_clustering clustering MEANING("Where marks crowd, as toward a damp gutter or an edge");
    uint32_t seed MEANING("Draw of the marks");
    STAGE
} material_foxing;

typedef struct ROLE(wear, 0.3F) material_cockling {
    material_roughness waves MEANING("Height the sheet dried or swelled to, its crests along the grain of a machine-made sheet");
    float fluting PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Further height at an edge, which takes up damp first, over the height in the middle") USUAL(0.0F, 4.0F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance from the edge over which that fades") USUAL(0.01F, 0.1F);
    float damp PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores still holding water");
    uint32_t seed MEANING("Draw of the waves");
    STAGE
} material_cockling;

#ifdef __METAL_VERSION__

#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto browned(const thread metal_surface_properties& surface, const Band_spectrum matter) -> metal_surface_properties {
    const metal_surface_properties darkened = shading::repigmented(surface, [&](const Pigment own) { return Pigment{own.absorption + own.scattering * matter, own.scattering}; });
    return with<&metal_surface_properties::fluorescence>(darkened, surface.fluorescence * float4(float3(1.0F), metal::exp(-matter.shorter.x)));
}

inline auto material_paper_aging::operator()(const Surface_state held) const -> Surface_state {
    constexpr float ragged = 0.35F;
    const auto creeping = [&] {
        const Dual<2> drift = rough(held.stock, 8.0F * reach, brownian, seed);
        return rim * metal::exp(metal::min(held.edge.value, 0.0F) / reach * metal::exp(ragged * drift.value));
    };
    const float dose = yellowing + (rim > 0.0F ? creeping() : 0.0F);
    return dose > 0.0F ? held.with<&Surface_state::surface>(browned(held.surface, Pigment::from(float3(color)).absorption * dose)) : held;
}

inline auto material_foxing::operator()(const Surface_state held) const -> Surface_state {
    constexpr float softest = 0.6F;
    constexpr float narrowest = 0x1p-10F;
    const Surface_location at = held.stock;
    const uint crowds = branch(seed, 0U);
    const auto spotted = [&] {
        const float frayed = raggedness * undulation(at, float3(0.5F * size), branch(seed, 1U)).value;
        const float rusted = metal::max(middle * middle, narrowest);
        const float edge = metal::exp(-0.5F / rusted);
        const auto marked = [&](const float2 sum, const Boolean_element<2> mark) {
            const float2 local = mark.local.value();
            const float away = metal::length(local) * (1.0F + frayed);
            const float2 doses = metal::exp(variation * (normal_quantile(metal::clamp(mark.draw.zw, FLT_EPSILON, 1.0F - FLT_EPSILON)) - 0.5F * variation));
            const float rust = metal::max(metal::exp(-0.5F * away * away / rusted) - edge, 0.0F) / (1.0F - edge);
            const float cloud = metal::max(1.0F - away * away, 0.0F);
            const bool grown = mark.draw.y < clustering.accepted(at.shifted(float3(local * -mark.radius, 0.0F)).widened(0.0F), 2.0F * mark.radius, crowds);
            return grown ? sum + doses * float2(rust, cloud * metal::mix(cloud, 1.0F, softest)) : sum;
        };
        const auto thinned = [&](const float2 sum, const float2 drawn, const Boolean_level level) {
            const float2 mean = level.share * float2(2.0F * rusted - edge / (1.0F - edge), (2.0F + softest) / 6.0F) * (clustering.crowd(at, crowds).content.value / clustering.ceiling());
            return sum + metal::mix(mean, drawn, level.seen);
        };
        const Boolean_model law{.size = size, .least = least, .spacing = spacing * metal::rsqrt(clustering.ceiling()), .stray = raggedness};
        const float2 doses = boolean_fold<2>(law, at, branch(seed, 2U), float2(0.0F), marked, thinned) * float2(rusting, browning);
        return browned(held.surface, Pigment::from(float3(core)).absorption * doses.x + Pigment::from(float3(halo)).absorption * doses.y);
    };
    return spacing > 0.0F && rusting + browning > 0.0F ? held.with<&Surface_state::surface>(spotted()) : held;
}

inline auto material_cockling::operator()(const Surface_state held) const -> Surface_state {
    constexpr float farthest = 0x1p10F;
    const Dual<2> swelled = fluting > 0.0F ? exp(min(max(held.edge, -farthest), 0.0F) * (1.0F / reach)) * fluting + 1.0F : Dual<2>(1.0F);
    return held.with<&Surface_state::moisture>(Differential(max(held.moisture.field(), damp))).raised(waves(held.site, seed) * swelled);
}

#endif
