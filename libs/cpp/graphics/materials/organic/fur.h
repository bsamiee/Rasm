#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/strands.h"
#include "../textiles/yarn.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_fur_layers = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_pelage {
    material_strands hairs MEANING("Hairs of the layer, thinned over their whole length by a taper of 1");
    material_fiber fiber;
    packed_float3 root COLOR("Color of the hairs where they leave the skin, linear Rec.709");
    packed_float3 tip COLOR("Color of their ends");
    float turning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Place along a hair where one color gives way to the other");
    float softness PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Length of that change over the length of a hair");
    packed_float3 band COLOR("Color of a band across the hairs, linear Rec.709");
    float banding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of that band, 0 for none");
    float band_place PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Place of the band along a hair");
    float band_width PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Length of the band over the length of a hair");
    float shade PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of tone between hairs") USUAL(0.05F, 0.4F);
    float hollow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light lost by the hairs that lie lowest") USUAL(0.3F, 0.9F);
#ifdef __METAL_VERSION__
    auto color(const float run, const uint element) const -> float3;

    auto over(const Surface_state held, const Strand_guide lie) const -> Surface_state;
#endif
} material_pelage;

typedef struct ROLE(substance, 0.15F) material_fur {
    material_pelage layers MEANING("Undercoat, then guard hairs over it")[material_fur_layers];
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the hairs run in from root to tip");
    float lock PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Width of a lock of hairs that run together, 0 for none") USUAL(0.003F, 0.05F);
    float clinging PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far hairs draw together into the lock, over half its width");
    float flow PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a region the hairs run alike in, 0 for one direction") USUAL(0.05F, 0.5F);
    float sway PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of their direction between regions, as a slope") USUAL(0.0F, 0.6F);
    float loft PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height a lock rises above the partings beside it") USUAL(0.0005F, 0.01F);
    uint32_t seed MEANING("Draw of the locks");
    STAGE
} material_fur;

#ifdef __METAL_VERSION__

#include "../structure/relief.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_pelage::color(const float run, const uint element) const -> float3 {
    const float place = 0.5F + 0.5F * run;
    const float turned = metal::smoothstep(-0.5F, 0.5F, (place - turning) / softness);
    const float across = (place - band_place) / band_width;
    const float tone = lognormal(shade, normal_quantile(unit_draws(pcg(uint3(element, 1U, 0U))).x));
    return metal::mix(metal::mix(float3(root), float3(tip), turned), float3(band), banding * metal::exp(-across * across)) * tone;
}

inline auto material_pelage::over(const Surface_state held, const Strand_guide lie) const -> Surface_state {
    const auto grown = [&] {
        const Strand_sample found = hairs(lie);
        const float2 way = safe_normalize(found.tangent);
        const float2 leaned = metric_slope(held.stock, found.height).xy;
        const float3 normal = metal::normalize(float3(-leaned, 1.0F));
        const float lit = 1.0F - hollow * (1.0F - found.coverage() * found.order);
        const Cloth_sample hair = Cloth_sample::lying(fiber, color(found.place.x, found.element) * lit, metal::normalize(float3(way, -metal::dot(way, normal.xy) / normal.z)), normal, 0.0F, 0.5F * fiber.roundness * fiber.roundness, found.element);
        const Surface_state coated = (hair * metal::saturate(found.coverage())).bedded(held);
        return coated.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat>(roughened(coated.surface, found.spread, held.stock), held.height + found.height, held.coat + found.height);
    };
    return hairs.density > 0.0F ? grown() : held;
}

inline auto material_fur::operator()(const Surface_state held) const -> Surface_state {
    const Strand_guide straight = straight_guide(held.stock, direction);
    const Strand_guide swayed = flow * sway > 0.0F ? straight.steered(undulation(held.stock, float3(flow), branch(seed, 1U)) * (sway * flow / math_tau)) : straight;
    const auto locked = [&] {
        const Dual<2> strayed = undulation(held.stock, float3(4.0F * lock), branch(seed, 2U));
        const Dual<2> phase = swayed.across * (1.0F / lock) + strayed;
        const float turn = math_tau * (phase.value - metal::floor(phase.value));
        const float seen = noise_visibility(held.stock.footprint() / lock);
        const Dual<2> beside = phase.mapped(metal::sin(turn), math_tau * metal::cos(turn));
        const Dual<2> crown = phase.mapped(0.5F - 0.5F * metal::cos(turn), 0.5F * math_tau * metal::sin(turn));
        const Dual<2> rise = crown * (loft * seen) + hidden(phase, 0.125F * math_tau * math_tau * loft * loft, seen);
        return fold(Steps<material_fur_layers>(), held.raised(rise), [&](const uint index, const Surface_state before) { return layers[index].over(before, swayed.steered(beside * (clinging * lock * seen / math_tau))); });
    };
    return lock > 0.0F ? locked() : fold(Steps<material_fur_layers>(), held, [&](const uint index, const Surface_state before) { return layers[index].over(before, swayed); });
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_fiber material_fiber_hair = {.diameter = 0.00006F, .roughness = 0.3F, .ior = 1.55F, .passing = 0.0F, .disorder = 0.08F, .mottle = 0.05F, .relief = 0.3F, .clumping = 0.8F, .run = 200.0F, .roundness = 0.9F};
PRESET material_fiber material_fiber_down = {.diameter = 0.000018F, .roughness = 0.45F, .ior = 1.55F, .passing = 0.0F, .disorder = 0.4F, .mottle = 0.1F, .relief = 0.2F, .clumping = 0.7F, .run = 60.0F, .roundness = 0.6F};

PRESET material_strands material_strands_undercoat = {.length = 0.014F, .length_spread = 1.0F, .width = 0.00006F, .width_spread = 0.8F, .depth = 0.00005F, .depth_spread = 0.8F, .curvature_spread = 160.0F, .orientation_spread = 0.45F, .density = 2.2F, .density_spread = 0.8F, .taper = 0.8F, .seed = 41U};
PRESET material_strands material_strands_guard_hairs = {.length = 0.035F, .length_spread = 1.0F, .width = 0.00011F, .width_spread = 0.8F, .depth = 0.0001F, .depth_spread = 0.8F, .curvature_spread = 25.0F, .orientation_spread = 0.16F, .density = 1.5F, .density_spread = 1.2F, .taper = 1.0F, .seed = 42U};
PRESET material_strands material_strands_shearling = {.length = 0.012F, .length_spread = 1.0F, .width = 0.00009F, .width_spread = 0.8F, .depth = 0.00008F, .depth_spread = 0.8F, .curvature = 220.0F, .curvature_spread = 320.0F, .orientation_spread = 3.1416F, .density = 3.0F, .density_spread = 1.0F, .taper = 0.7F, .seed = 43U};

PRESET material_fur material_fur_red_fox = {
    .layers = {{.hairs = material_strands_undercoat, .fiber = material_fiber_down, .root = {0.16F, 0.13F, 0.11F}, .tip = {0.42F, 0.25F, 0.12F}, .turning = 0.5F, .softness = 0.6F, .shade = 0.15F, .hollow = 0.75F},
        {.hairs = material_strands_guard_hairs, .fiber = material_fiber_hair, .root = {0.30F, 0.16F, 0.07F}, .tip = {0.48F, 0.15F, 0.028F}, .turning = 0.35F, .softness = 0.5F, .band = {0.62F, 0.42F, 0.2F}, .banding = 0.35F, .band_place = 0.72F, .band_width = 0.12F, .shade = 0.22F, .hollow = 0.6F}},
    .direction = -1.5708F, .lock = 0.011F, .clinging = 0.55F, .flow = 0.16F, .sway = 0.35F, .loft = 0.0018F, .seed = 1U
};
PRESET material_fur material_fur_wolf = {
    .layers = {{.hairs = material_strands_undercoat, .fiber = material_fiber_down, .root = {0.2F, 0.18F, 0.16F}, .tip = {0.38F, 0.33F, 0.27F}, .turning = 0.5F, .softness = 0.6F, .shade = 0.15F, .hollow = 0.75F},
        {.hairs = material_strands_guard_hairs, .fiber = material_fiber_hair, .root = {0.45F, 0.4F, 0.33F}, .tip = {0.03F, 0.026F, 0.022F}, .turning = 0.82F, .softness = 0.16F, .band = {0.55F, 0.47F, 0.36F}, .banding = 0.8F, .band_place = 0.62F, .band_width = 0.14F, .shade = 0.25F, .hollow = 0.6F}},
    .direction = -1.5708F, .lock = 0.014F, .clinging = 0.6F, .flow = 0.2F, .sway = 0.3F, .loft = 0.0024F, .seed = 2U
};
PRESET material_fur material_fur_shearling = {
    .layers = {{.hairs = material_strands_shearling, .fiber = material_fiber_down, .root = {0.62F, 0.54F, 0.42F}, .tip = {0.74F, 0.67F, 0.55F}, .turning = 0.5F, .softness = 0.8F, .shade = 0.08F, .hollow = 0.55F}},
    .direction = 0.3F, .lock = 0.007F, .clinging = 0.35F, .flow = 0.05F, .sway = 0.6F, .loft = 0.0016F, .seed = 3U
};
