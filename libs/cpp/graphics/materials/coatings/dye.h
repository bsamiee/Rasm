#pragma once

#include "../stage.h"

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
    float relief PARAMETER(parameter_unit_meter, 0.000001F, 0.1F, "Height over which rubbing fades out below the crowns") USUAL(0.00005F, 0.002F);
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

#include "../../shading/procedural.h"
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
    constexpr float finer = 2.7F;
    const auto swing = [&] {
        const float2 point = held.stock.point.xy / reach;
        const float width = held.stock.footprint() / reach;
        const auto octave = [&](const float scale, const uint index) { return gradient_noise(branch(seed, index))(point * scale, width * scale).value; };
        return metal::exp(deviation / noise_deviation * (octave(1.0F, 0U) + 0.5F * octave(finer, 1U)));
    };
    return deviation > 0.0F ? swing() : 1.0F;
}

inline auto material_dye::operator()(const Surface_state held) const -> Surface_state {
    const float taken = depth * metal::mix(1.0F, 2.0F * held.pores, absorption) * uneven(held, mottling, reach, seed);
    const float3 bath = taken * absorption_ratio(color.rgb);
    return depth > 0.0F ? redyed(held, [&](const float3 own) { return own + bath; }) : held;
}

inline auto material_fading::operator()(const Surface_state held) const -> Surface_state {
    const float crown = metal::exp(metal::min(held.coat.value / relief, 0.0F));
    const float dose = uneven(held, unevenness, reach, seed) * (exposure * held.surroundings.sky.w + rubbing * crown);
    const float3 bare = absorption_ratio(undyed.rgb);
    return redyed(held, [&](const float3 own) { return bare + (own - bare) * metal::exp(-dose); });
}

inline auto material_stain::operator()(const Surface_state held) const -> Surface_state {
    const float2 place = held.stock.point.xy / spacing;
    const float2 first = metal::floor(place - 0.5F);
    const auto spilled = [&](const uint index, const float sum) {
        const float2 cell = first + float2(index & 1U, index >> 1U);
        const float4 draw = unit_draws(pcg(uint4(as_type<uint2>(int2(cell)), seed, 1U)));
        const float radius = size * metal::mix(0.3F, 1.0F, draw.z * draw.z);
        const float2 offset = (place - cell - draw.xy) * spacing;
        const float stray = gradient_noise(branch(seed, 1U))(offset / (0.7F * radius) + 7.0F * draw.xy).value + 0.4F * gradient_noise(branch(seed, 2U))(offset / (0.15F * radius)).value;
        const float inside = radius * (1.0F + raggedness * stray) - metal::length(offset);
        const float edge = metal::max(0.15F * rim, held.stock.footprint());
        return sum + metal::smoothstep(-edge, edge, inside) * (strength + tide * metal::exp(-metal::max(inside, 0.0F) / rim));
    };
    const float3 left = fold(Steps<4U>(), 0.0F, spilled) * absorption_ratio(color.rgb);
    return redyed(held, [&](const float3 own) { return own + left; });
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_dye material_dye_indigo = {.color = {0.016F, 0.026F, 0.075F, 1.0F}, .depth = 0.6F, .mottling = 0.15F, .reach = 0.2F, .seed = 1U};
PRESET material_dye material_dye_madder = {.color = {0.35F, 0.03F, 0.018F, 1.0F}, .depth = 0.8F, .mottling = 0.12F, .reach = 0.25F, .seed = 2U};
PRESET material_dye material_dye_weld = {.color = {0.72F, 0.47F, 0.03F, 1.0F}, .depth = 0.8F, .mottling = 0.12F, .reach = 0.25F, .seed = 3U};
PRESET material_dye material_dye_walnut = {.color = {0.075F, 0.030F, 0.011F, 1.0F}, .depth = 0.45F, .absorption = 0.7F, .mottling = 0.2F, .reach = 0.12F, .seed = 4U};
PRESET material_fading material_fading_washed = {.undyed = {0.62F, 0.60F, 0.54F, 1.0F}, .exposure = 0.7F, .rubbing = 1.4F, .relief = 0.00012F, .unevenness = 0.3F, .reach = 0.05F, .seed = 1U};
PRESET material_fading material_fading_sunlit = {.undyed = {0.62F, 0.58F, 0.48F, 1.0F}, .exposure = 1.5F, .rubbing = 0.1F, .relief = 0.0002F, .unevenness = 0.35F, .reach = 0.6F, .seed = 2U};
PRESET material_stain material_stain_coffee = {.color = {0.34F, 0.17F, 0.06F, 1.0F}, .spacing = 0.12F, .size = 0.035F, .strength = 0.25F, .tide = 0.7F, .rim = 0.0012F, .raggedness = 0.18F, .seed = 6U};
