#pragma once

#include "../../shading/parameter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_grain {
    float size PARAMETER(parameter_unit_meter, 0.000001F, 0.1F, "Mean width of a crystal across the pole of the undeformed layers, crystals growing anew after the folds") USUAL(0.0001F, 0.003F);
    float elongation PARAMETER(parameter_unit_one, 0.05F, 50.0F, "Length of a crystal along that pole over its width");
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of tone between crystals of one mineral");
    float polish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of roughness between crystals, each taking the abrasive by the way it lies");
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Spread of height between crystals");
} material_grain;

#ifdef __METAL_VERSION__

#include "../../shading/cells.h"
#include "fractures.h"
#include "layering.h"

struct Crystal {
    float3 travel;
    float4 draw;
    float deviation;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto crystal(const material_grain grain, const Strata_point block, const uint field) -> Crystal {
    constexpr float nyquist = 2.0F;
    const float3 habit = grain.size * float3(1.0F, grain.elongation, 1.0F);
    const metal::float3x3 axes(block.along.slope, block.depth.slope, block.strike.slope);
    const metal::float2x3 steps(block.pixel[0] * axes / habit, block.pixel[1] * axes / habit);
    const float3 reach = metal::sqrt(steps[0] * steps[0] + steps[1] * steps[1]);
    const float span = metal::max(metal::max3(reach.x, reach.y, reach.z), FLT_MIN);
    const float cluster = metal::exp2(metal::max(0.0F, metal::ceil(metal::log2(nyquist * span))));
    const auto near = Cells<>{{}, 1.0F, 0.0F}(placed(block.position() / (cluster * habit)).branched(field));
    return {
        .travel = axes * (near.first.from * cluster * habit),
        .draw = unit_draws(near.first.cell, branch(field, 1U)),
        .deviation = metal::saturate(0.5F + near.wall(near.other, INFINITY).value * cluster / span) / cluster
    };
}

static inline auto grained(const material_grain grain, const Crystal lump, const material_constituent body) -> material_constituent {
    const float3 varied = lump.deviation * (2.0F * lump.draw.yzw - 1.0F);
    return with<&material_constituent::color, &material_constituent::roughness, &material_constituent::relief>(
        body, packed_float3(metal::saturate(body.color * (1.0F + grain.shade * varied.x))), metal::saturate(body.roughness + grain.polish * varied.z), body.relief + 0.5F * grain.relief * varied.y);
}

#endif
