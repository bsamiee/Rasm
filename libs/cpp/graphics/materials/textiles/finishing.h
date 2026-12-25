#pragma once

#include "../coatings/dye.h"
#include "../structure/strands.h"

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
    const float2 place = held.stock.point.xy / spacing;
    const float2 first = metal::floor(place - 0.5F);
    const auto wound = [&](const uint index, const Surface_state below) {
        const float2 cell = first + float2(index & 1U, index >> 1U);
        const float4 draw = unit_draws(pcg(uint4(as_type<uint2>(int2(cell)), seed, 1U)));
        const float4 form = unit_draws(pcg(uint4(as_type<uint2>(int2(cell)), seed, 2U)));
        const float radius = 0.5F * size * metal::mix(0.25F, 1.0F, form.x * form.x);
        const float2 offset = rotation(math_tau * form.y) * ((place - cell - draw.xy) * spacing) / float2(1.0F, 0.6F + 0.4F * form.z);
        const float lump = 1.0F + 0.35F * gradient_noise(branch(seed, 3U))(offset / radius + 9.0F * draw.xy).value;
        const float t = metal::length(offset) / (radius * lump);
        const auto ball = [&] {
            const float dome = metal::sqrt(1.0F - 0.96F * t * t);
            const float2 slope = -2.0F * height * offset / (radius * dome);
            const Dual<3> noise = gradient_noise(branch(seed, 5U))(float3(offset, radius * dome) / (3.0F * fiber), held.stock.footprint() / (3.0F * fiber));
            const float cover = metal::smoothstep(1.0F, 0.8F, t);
            const float kept = metal::mix(1.0F, (1.0F - pale) * metal::exp(noise.value), cover);
            const Surface_state pill = redyed(below, [&](const float3 own) { return own * kept; });
            return pill.raised(Dual<2>(cover * 2.0F * height * radius * dome, cover * held.stock.differential(float3(slope + 0.5F * noise.slope.xy, 0.0F))));
        };
        return draw.z < share && t < 1.0F ? ball() : below;
    };
    return fold(Steps<4U>(), held, wound);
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
PRESET material_folds material_folds_curtain = {.lines = {.length = 3.0F, .length_spread = 0.5F, .width = 0.16F, .width_spread = 0.6F, .depth = 0.035F, .depth_spread = 0.5F, .curvature_spread = 0.05F, .orientation = 1.5708F, .orientation_spread = 0.03F, .density = 1.6F, .density_spread = 0.4F, .taper = 0.6F, .seed = 5U}};
