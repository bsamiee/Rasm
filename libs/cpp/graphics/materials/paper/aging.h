#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.3F) material_paper_aging {
    packed_float3 color COLOR("Color a thick stack of white paper takes after one unit of browning, linear Rec.709");
    float yellowing PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning of the whole sheet by its own acid and lignin") USUAL(0.0F, 2.0F);
    float rim PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning added at the edges, where air and light reach first") USUAL(0.0F, 3.0F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Distance over which that fades") USUAL(0.003F, 0.04F);
    float foxing PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Mean browning in the middle of a fox mark") USUAL(0.0F, 3.0F);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between fox marks, 0 for none") USUAL(0.005F, 0.05F);
    float size PARAMETER(parameter_unit_meter, 0.00005F, 0.05F, "Diameter of the largest fox mark, halo included") USUAL(0.001F, 0.008F);
    float stain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet once wet") USUAL(0.0F, 0.4F);
    float patch PARAMETER(parameter_unit_meter, 0.001F, 5.0F, "Size of a wet patch") USUAL(0.03F, 0.3F);
    float washed PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning a patch leaves inside") USUAL(0.0F, 0.6F);
    float tide PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning of the line where a patch dried") USUAL(0.0F, 3.0F);
    float line PARAMETER(parameter_unit_meter, 0.00001F, 0.05F, "Width of that line") USUAL(0.0003F, 0.003F);
    uint32_t seed MEANING("Draw of the marks and patches");
    STAGE
} material_paper_aging;

typedef struct ROLE(wear, 0.3F) material_cockling {
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of the height the sheet dried or swelled to") USUAL(0.0001F, 0.003F);
    float length PARAMETER(parameter_unit_meter, 0.001F, 5.0F, "Length of a wave along its crest") USUAL(0.03F, 0.3F);
    float width PARAMETER(parameter_unit_meter, 0.001F, 5.0F, "Distance from wave to wave") USUAL(0.01F, 0.1F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the crests, along the grain of a machine-made sheet");
    float fluting PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Further height at an edge, which takes up damp first, over the height in the middle") USUAL(0.0F, 4.0F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance from the edge over which that fades") USUAL(0.01F, 0.1F);
    float damp PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores still holding water, which clears the sheet");
    uint32_t seed MEANING("Draw of the waves");
    STAGE
} material_cockling;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/relief.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "optics.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_paper_aging::operator()(const Surface_state held) const -> Surface_state {
    constexpr float smallest = 0.2F;
    constexpr float halo = 0.3F;
    constexpr float ragged = 0.35F;
    constexpr float scalloped = 0.5F;
    constexpr float farthest = 0x1p10F;
    const Surface_location at = held.stock;
    const float inside = metal::clamp(-held.edge.value, 0.0F, farthest);
    const Dual<2> drift = ruggedness(at, float3(8.0F * reach), metal::exp2(-brownian), branch(seed, 0U));
    const float browned = yellowing + rim * metal::exp(-inside / reach * metal::exp(ragged * drift.value));

    const auto spotted = [&] {
        const float frayed = ragged * undulation(at, float3(0.5F * size), branch(seed, 1U)).value;
        const auto marked = [&](const float sum, const Boolean_element<2> mark) {
            const float away = metal::length(mark.local.value()) * (1.0F + frayed);
            const float core = metal::exp(-0.5F * metal::pow(away / halo, 2.0F));
            return sum - metal::log(metal::max(mark.draw.w, FLT_EPSILON)) * metal::mix(metal::max(1.0F - away, 0.0F), core, 0.6F);
        };
        const auto thinned = [&](const float sum, const float drawn, const Boolean_level level) { return sum + metal::mix(level.share * halo * halo, drawn, level.seen); };
        return foxing * boolean_fold<2>(Boolean_model{.size = size, .least = smallest, .spacing = spacing, .stray = ragged}, at, branch(seed, 2U), 0.0F, marked, thinned);
    };
    const auto dried = [&] {
        const Dual<2> front = ruggedness(at, float3(patch), scalloped, branch(seed, 3U));
        const Dual<2> bank = (front + normal_quantile(metal::clamp(stain, FLT_EPSILON, 1.0F - FLT_EPSILON))) * (0.25F * patch);
        return washed * patches(front, stain).value + tide * mound(bank, 0.5F * line, at.footprint()).value;
    };
    const float dose = browned + (foxing * spacing > 0.0F ? spotted() : 0.0F) + (stain > 0.0F ? dried() : 0.0F);
    const auto aged = [&] {
        const Sheet_body body = Sheet_body::of(sheet_light(held.surface));
        const auto darkened = lit_through(held.surface, Sheet_body{body.absorption + body.scattering * kubelka_munk_ratio(float3(color)) * dose, body.scattering}.light());
        return held.with<&Surface_state::surface>(with<&metal_surface_properties::fluorescence>(darkened, held.surface.fluorescence * float4(float3(1.0F), metal::exp(-dose))));
    };
    return dose > 0.0F ? aged() : held;
}

inline auto material_cockling::operator()(const Surface_state held) const -> Surface_state {
    constexpr float water = 1.333F;
    constexpr float farthest = 0x1p10F;
    const Surface_location at = held.site;
    const float2 heading = bearing(direction);
    const Surface_location turned = metal::float3x3(float3(heading.x, -heading.y, 0.0F), float3(heading.y, heading.x, 0.0F), float3(0.0F, 0.0F, 1.0F)) * at;
    const Dual<2> swelled_edge = fluting > 0.0F ? exp(min(max(held.edge, -farthest), 0.0F) * (1.0F / reach)) * fluting + 1.0F : Dual<2>(1.0F);
    const Dual<2> waves = height > 0.0F ? undulation(turned, float3(length, width, length), seed) * swelled_edge * height : Dual<2>();
    const float filled = damp * held.pores.value;
    const auto wet = [&] {
        const Sheet_body body = Sheet_body::of(sheet_light(held.surface));
        const float remaining = metal::mix(1.0F, scattering_ratio(held.surface.ior, 1.0F, water), damp);
        return with<&metal_surface_properties::diffuse_roughness>(
            lit_through(held.surface, Sheet_body{body.absorption, body.scattering * remaining}.light()), held.surface.diffuse_roughness * (1.0F - filled));
    };
    const Differential moist(max(held.moisture.field(), damp));
    return held.with<&Surface_state::surface, &Surface_state::moisture>(filled > 0.0F ? wet() : held.surface, moist).raised(waves);
}

#endif
