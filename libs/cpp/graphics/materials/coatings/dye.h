#pragma once

#include "../stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_dye {
    simd_float4 color MEANING("Color a white surface takes in a full bath, linear Rec.709");
    float depth PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Dye taken up against a full bath") USUAL(0.1F, 2.0F);
    float absorption PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far uptake follows open pores, level at 0 and in proportion to them at 1") USUAL(0.0F, 0.8F);
    float mottling PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of uptake over the surface") USUAL(0.0F, 0.3F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places of strong and weak uptake") USUAL(0.02F, 0.5F);
    uint32_t seed MEANING("Draw of the bath");
    STAGE
} material_dye;

#ifdef __METAL_VERSION__

#include "../../shading/gradient_noise.h"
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

static inline auto uneven(const Surface_state held, const float deviation, const float reach, const uint seed) -> float {
    constexpr float unit = 3.0F;
    constexpr float finer = 2.7F;
    const auto swing = [&] {
        const float2 point = held.stock.point.xy / reach;
        const float width = held.stock.footprint() / reach;
        const auto octave = [&](const float scale, const uint index) { return noise_visibility(width * scale) * gradient_noise(point * scale, branch(seed, index)); };
        return metal::exp(unit * deviation * (octave(1.0F, 0U) + 0.5F * octave(finer, 1U)));
    };
    return deviation > 0.0F ? swing() : 1.0F;
}

inline auto material_dye::operator()(const Surface_state held) const -> Surface_state {
    const float taken = depth * metal::mix(1.0F, 2.0F * held.pores, absorption) * uneven(held, mottling, reach, seed);
    const float3 bath = taken * absorption_ratio(color.rgb);
    return depth > 0.0F ? redyed(held, [&](const float3 own) { return own + bath; }) : held;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_dye material_dye_indigo = {.color = {0.016F, 0.026F, 0.075F, 1.0F}, .depth = 0.6F, .mottling = 0.15F, .reach = 0.2F, .seed = 1U};
PRESET material_dye material_dye_madder = {.color = {0.35F, 0.03F, 0.018F, 1.0F}, .depth = 0.8F, .mottling = 0.12F, .reach = 0.25F, .seed = 2U};
PRESET material_dye material_dye_weld = {.color = {0.72F, 0.47F, 0.03F, 1.0F}, .depth = 0.8F, .mottling = 0.12F, .reach = 0.25F, .seed = 3U};
PRESET material_dye material_dye_walnut = {.color = {0.075F, 0.030F, 0.011F, 1.0F}, .depth = 0.45F, .absorption = 0.7F, .mottling = 0.2F, .reach = 0.12F, .seed = 4U};
