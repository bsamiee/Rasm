#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) material_dye {
    packed_float3 color COLOR("Color a white surface takes in a full bath, linear Rec.709");
    float depth PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Dye taken up against a full bath") USUAL(0.1F, 2.0F);
    float absorption PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far uptake follows open pores, level at 0 and in proportion to them at 1") USUAL(0.0F, 0.8F);
    float mottling PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of uptake over the surface") USUAL(0.0F, 0.3F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places of strong and weak uptake") USUAL(0.02F, 0.5F);
    uint32_t seed MEANING("Draw of the bath");
    STAGE
} material_dye;

typedef struct ROLE(wear, 0.3F) material_fading {
    packed_float3 undyed COLOR("Color of the fiber without its dye, linear Rec.709");
    float exposure PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Light and washing taken, in lifetimes of the dye") USUAL(0.0F, 2.0F);
    float rubbing PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Further loss on the crowns of yarns, in the same lifetimes") USUAL(0.0F, 2.0F);
    float crest PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of a crest rubbed as hard as an edge, rounder ones wearing less") USUAL(0.00005F, 0.002F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of exposure over the cloth") USUAL(0.0F, 0.6F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places of strong and weak exposure") USUAL(0.02F, 0.5F);
    uint32_t seed MEANING("Draw of the exposure");
    STAGE
} material_fading;

typedef struct ROLE(wear, 0.3F) material_stain {
    packed_float3 color COLOR("Color the liquid leaves on white cloth, linear Rec.709");
    float spacing PARAMETER(parameter_unit_meter, 0.005F, 10.0F, "Distance between spills") USUAL(0.05F, 1.0F);
    float size PARAMETER(parameter_unit_meter, 0.001F, 2.0F, "Radius of the largest spill") USUAL(0.01F, 0.1F);
    float strength PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Matter left inside a spill against a full stain") USUAL(0.05F, 1.0F);
    float tide PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Matter drying carried to the edge") USUAL(0.0F, 2.0F);
    float rim PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Width of that edge") USUAL(0.0005F, 0.004F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the edge strays, over the radius") USUAL(0.05F, 0.4F);
    uint32_t seed MEANING("Draw of the spills");
    STAGE
} material_stain;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/relief.h"
#include "graphics/materials/weathering/handling.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Absorption>
static inline auto redyed(const Surface_state held, const Absorption absorption) -> Surface_state {
    const auto toned = [&](const float4 color) { return float4(Pigment{absorption(Pigment::from(color.rgb).absorption), 1.0F}.opaque().color(), color.a); };
    return held.with<&Surface_state::surface>(with<&metal_surface_properties::base, &metal_surface_properties::subsurface, &metal_surface_properties::fuzz>(
        held.surface, toned(held.surface.base), toned(held.surface.subsurface), toned(held.surface.fuzz)));
}

inline auto material_dye::operator()(const Surface_state held) const -> Surface_state {
    const float taken = depth * metal::mix(1.0F, 2.0F * held.pores.value, absorption) * uneven(held.stock.point, reach, brownian, mottling, held.stock.footprint(), seed);
    const Band_spectrum bath = Pigment::from(float3(color)).absorption * taken;
    return depth > 0.0F ? redyed(held, [&](const Band_spectrum own) { return own + bath; }) : held;
}

inline auto material_fading::operator()(const Surface_state held) const -> Surface_state {
    const float crown = metal::saturate(held.shape(crest).convexity.x * crest);
    const float dose = uneven(held.stock.point, reach, brownian, unevenness, held.stock.footprint(), seed) * (exposure * held.surroundings.visibility.value + rubbing * crown);
    const Band_spectrum bare = Pigment::from(float3(undyed)).absorption;
    return redyed(held, [&](const Band_spectrum own) { return mix(bare, own, metal::exp(-dose)); });
}

inline auto material_stain::operator()(const Surface_state held) const -> Surface_state {
    constexpr float smallest = 0.3F;
    constexpr float sharpness = 0.15F;
    const float stray = raggedness > 0.0F ? raggedness * ruggedness(held.stock, size, metal::exp2(-brownian), branch(seed, 1U)).value : 0.0F;
    const float edge = metal::max(sharpness * rim, held.stock.footprint());
    const auto spilled = [&](const float sum, const Boolean_element<2> spill) {
        const float inside = spill.radius * (1.0F + stray - metal::length(spill.local.value()));
        return sum + metal::smoothstep(-edge, edge, inside) * (strength + tide * metal::exp(-metal::max(inside, 0.0F) / rim));
    };
    const float left = boolean_fold<2>(Boolean_model{.size = 2.0F * size, .least = smallest, .spacing = spacing, .stray = raggedness},
        held.stock,
        seed,
        0.0F,
        spilled,
        [&](const float before, const float drawn, const Boolean_level level) { return before + metal::mix(level.share * strength, drawn, level.seen); });
    const Band_spectrum matter = Pigment::from(float3(color)).absorption * left;
    return left > 0.0F ? redyed(held, [&](const Band_spectrum own) { return own + matter; }) : held;
}

#endif
