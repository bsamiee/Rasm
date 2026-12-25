#pragma once

#include "../stage.h"
#include "../../shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) material_dye {
    simd_float4 color COLOR("Color a white surface takes in a full bath, linear Rec.709");
    float depth PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Dye taken up against a full bath") USUAL(0.1F, 2.0F);
    float absorption PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far uptake follows open pores, level at 0 and in proportion to them at 1") USUAL(0.0F, 0.8F);
    float mottling PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of uptake over the surface") USUAL(0.0F, 0.3F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places of strong and weak uptake") USUAL(0.02F, 0.5F);
    uint32_t seed MEANING("Draw of the bath");
    STAGE
} material_dye;

typedef struct ROLE(wear, 0.3F) material_fading {
    simd_float4 undyed COLOR("Color of the fiber without its dye, linear Rec.709");
    float exposure PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Light and washing taken, in lifetimes of the dye") USUAL(0.0F, 2.0F);
    float rubbing PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Further loss on the crowns of yarns, in the same lifetimes") USUAL(0.0F, 2.0F);
    float crest PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of a crest rubbed as hard as an edge, rounder ones wearing less") USUAL(0.00005F, 0.002F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of exposure over the cloth") USUAL(0.0F, 0.6F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places of strong and weak exposure") USUAL(0.02F, 0.5F);
    uint32_t seed MEANING("Draw of the exposure");
    STAGE
} material_fading;

typedef struct ROLE(wear, 0.3F) material_stain {
    simd_float4 color COLOR("Color the liquid leaves on white cloth, linear Rec.709");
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

#include "../weathering/handling.h"
#include "../../shading/gradient_noise.h"
#include "../../shading/strewing.h"
#include "../../shading/pigment.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Absorption>
static inline auto redyed(const Surface_state held, const Absorption absorption) -> Surface_state {
    const auto seen = [&](const float3 color) { return deep_reflectance(metal::max(absorption(absorption_ratio(color)), 0.0F), float3(1.0F)); };
    auto surface = held.surface;
    surface.base.rgb = seen(held.surface.base.rgb);
    surface.subsurface.rgb = seen(held.surface.subsurface.rgb);
    surface.fuzz.rgb = seen(held.surface.fuzz.rgb);
    return held.with<&Surface_state::surface>(surface);
}

inline auto material_dye::operator()(const Surface_state held) const -> Surface_state {
    const float taken = depth * metal::mix(1.0F, 2.0F * held.pores, absorption) * uneven(held.stock.point, reach, 0.5F, mottling, held.stock.footprint(), seed);
    const float3 bath = taken * absorption_ratio(color.rgb);
    return depth > 0.0F ? redyed(held, [&](const float3 own) { return own + bath; }) : held;
}

inline auto material_fading::operator()(const Surface_state held) const -> Surface_state {
    const float crown = metal::saturate(held.shape(crest).convexity.x * crest);
    const float dose = uneven(held.stock.point, reach, 0.5F, unevenness, held.stock.footprint(), seed) * (exposure * held.surroundings.sky.w + rubbing * crown);
    const float3 bare = absorption_ratio(undyed.rgb);
    return redyed(held, [&](const float3 own) { return bare + (own - bare) * metal::exp(-dose); });
}

inline auto material_stain::operator()(const Surface_state held) const -> Surface_state {
    constexpr float smallest = 0.3F;
    constexpr float broad = 0.7F;
    constexpr float fine = 0.15F;
    const auto spilled = [&](const float sum, const Strewn<2> spill) {
        const float2 offset = spill.local.value();
        const float stray = gradient_noise(branch(seed, 1U))(offset / broad + 7.0F * spill.draw.yz).value + 0.4F * gradient_noise(branch(seed, 2U))(offset / fine).value;
        const float inside = spill.radius * (1.0F + raggedness * stray - metal::length(offset));
        const float edge = metal::max(fine * rim, held.stock.footprint());
        return sum + metal::smoothstep(-edge, edge, inside) * (strength + tide * metal::exp(-metal::max(inside, 0.0F) / rim));
    };
    const float left = strewn<2>(Strewing{.size = 2.0F * size, .least = smallest, .spacing = spacing, .stray = raggedness}, held.stock, seed, 0.0F, spilled, [&](const float before, const float drawn, const Strewn_level level) {
        return before + metal::mix(level.share * strength, drawn, level.seen);
    });
    return redyed(held, [&](const float3 own) { return own + left * absorption_ratio(color.rgb); });
}

#endif
