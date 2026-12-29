#pragma once

#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.25F) specimen_ground {
    packed_float3 color COLOR("Substance, linear Rec.709");
    packed_float3 metal COLOR("Reflectance of units that are metal, linear Rec.709");
    float metal_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of units that are metal");
    float pitch PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Side of a unit");
    float relief PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height of the swells");
    float state PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest share of pores, moisture, oxide, deposit and wear");
    float abrasion PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth removed at the crests");
    float shelter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of sky the lowest places lose");
    STAGE
} specimen_ground;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

[[gnu::always_inline]] inline auto specimen_ground::operator()(const Surface_state held) const -> Surface_state {
    const float rate = 2.0F * M_PI_F / pitch;
    const auto wave = [&](const float3 axis, const float phase) {
        const Dual<2> angle(metal::dot(held.site.point, axis) * rate + phase, held.site.differential(axis) * rate);
        const float2 turn = bearing(angle.value);
        return angle.mapped(turn.y, turn.x, -turn.y);
    };
    const Dual<2> swell = wave(float3(1.0F, 0.0F, 0.0F), 0.3F) * wave(float3(0.0F, 1.0F, 0.0F), 0.9F);
    const Dual<2> share = swell * 0.5F + 0.5F;
    const float2 cell = held.site.point.xy / pitch;
    const float2 inside = metal::abs(metal::fract(cell) - 0.5F);
    const bool across = inside.x > inside.y;
    const float2 side = across ? float2(metal::sign(metal::fract(cell.x) - 0.5F), 0.0F) : float2(0.0F, metal::sign(metal::fract(cell.y) - 0.5F));
    const int2 unit = int2(metal::floor(cell));
    Surface_state next = held.raised(swell * relief);
    next.edge = {(metal::max(inside.x, inside.y) - 0.5F) * pitch, held.site.differential(float3(side, 0.0F))};
    next.surface.base = float4(float3(color), 1.0F);
    next.surface.conductor = float4(float3(metal), float(unit_draws(unit, 1U).x < metal_share));
    next.surface.edge = float3(1.0F);
    next.pores = state * share;
    next.moisture = next.pores;
    next.oxide = next.deposit = next.wear = next.pores.value;
    next.element = hashed(unit, as_type<uint>(pitch)).x;
    next.surroundings.sky = float3(0.0F, 0.0F, 1.0F);
    next.surroundings.visibility = 1.0F - shelter * (1.0F - share);
    next.surroundings.shapes[0].convexity = float2(swell.value * relief * rate * rate);
    next.surroundings.runoff = {{1.0F - share, 1.0F - share}};
    next.surroundings.loose = (1.0F - share) * relief;
    next.surroundings.worn = share * abrasion;
    next.surroundings.water = (1.0F - share) * (0.5F * relief);
    return next;
}

#endif
