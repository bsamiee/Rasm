#pragma once

#include "../coatings/dye.h"
#include "../structure/strands.h"
#include "../weathering/handling.h"
#include "../../shading/primitives.h"
#include "../stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.05F) material_pilling {
    float spacing PARAMETER(parameter_unit_meter, 0.0005F, 1.0F, "Distance between places a pill can form") USUAL(0.002F, 0.02F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places holding one");
    float size PARAMETER(parameter_unit_meter, 0.0001F, 0.02F, "Diameter of the largest pill") USUAL(0.0005F, 0.004F);
    float height PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of a pill over its diameter") USUAL(0.2F, 0.6F);
    float fiber PARAMETER(parameter_unit_meter, 0.000001F, 0.001F, "Diameter of the fibers wound into it");
    float pale PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dye a pill lost");
    uint32_t seed MEANING("Draw of the pills");
    STAGE
} material_pilling;

typedef struct ROLE(finish, 0.5F) material_folds {
    material_strands lines MEANING("Folds pressed into the cloth");
    float wear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dye lost along a fold") USUAL(0.0F, 0.4F);
    STAGE
} material_folds;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_pilling::operator()(const Surface_state held) const -> Surface_state {
    constexpr float smallest = 0.25F;
    constexpr float ragged = 0.35F;
    const float widest = 0.5F * metal::min(size, spacing / (1.0F + ragged));
    const float strand = 3.0F * fiber;
    const Surface_location at = held.stock;
    const Dual<2> noise = gradient_noise(branch(seed, 5U))(at.point.xy / strand, at.footprint() / strand);
    const Dual<2> wound(noise.value, at.differential(float3(noise.slope / strand, 0.0F)));
    return strewn(at, spacing, Steps<1U>(), seed, held, [&](const Scattered_place place, const Surface_state below) {
        const Scattered_place turned = place.turned(math_tau * place.form.y);
        const float radius = widest * metal::mix(smallest, 1.0F, place.form.x * place.form.x);
        const float2 offset = float2(turned.along.value, turned.across.value) / radius;
        const float lump = 1.0F + ragged * gradient_noise(branch(seed, 3U))(offset + 9.0F * place.draw.xy).value;
        const Dual<2> along = turned.along * (1.0F / (radius * lump));
        const Dual<2> across = turned.across * (1.0F / (radius * lump * (1.0F - 0.4F * place.form.z)));
        const Dual<2> inside = 1.0F - along * along - across * across;
        const auto ball = [&] {
            const Dual<2> rise = sqrt(inside) * (1.0F + wound * height) * (2.0F * height * radius);
            const float cover = coverage(-inside).value;
            const float kept = metal::mix(1.0F, (1.0F - pale) * metal::exp(noise.value), cover);
            return redyed(below, [&](const float3 own) { return own * kept; }).raised(rise);
        };
        return place.draw.z < share && inside.value > 0.0F ? ball() : below;
    });
}

inline auto material_folds::operator()(const Surface_state held) const -> Surface_state {
    const Strand_sample sample = lines(straight_guide(held.stock, 0.0F));
    const Surface_state worn = redyed(held, [&](const float3 own) { return own * (1.0F - wear * metal::saturate(sample.height.value / metal::max(metal::abs(lines.depth), FLT_MIN))); });
    return worn.raised(sample.height).with<&Surface_state::surface>(roughened(worn.surface, sample.spread, held.stock));
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_pilling material_pilling_worn = {.spacing = 0.006F, .share = 0.45F, .size = 0.0022F, .height = 0.4F, .fiber = 0.00002F, .pale = 0.15F, .seed = 1U};
PRESET material_folds material_folds_crumpled = {.lines = {.length = 0.05F, .length_spread = 1.0F, .width = 0.004F, .width_spread = 1.0F, .depth = 0.0006F, .depth_spread = 1.0F, .curvature_spread = 6.0F, .orientation_spread = 3.1416F, .density = 0.35F, .density_spread = 1.0F, .taper = 1.0F, .seed = 4U}, .wear = 0.12F};
PRESET material_folds material_folds_curtain = {.lines = {.length = 3.0F, .length_spread = 0.5F, .width = 0.16F, .width_spread = 0.6F, .depth = 0.02F, .depth_spread = 0.5F, .curvature_spread = 0.05F, .orientation = 1.5708F, .orientation_spread = 0.03F, .density = 1.6F, .density_spread = 0.4F, .taper = 0.6F, .seed = 5U}};
