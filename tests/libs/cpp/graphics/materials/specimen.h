#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/hash.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct specimen_ground {
    simd_float4 color MEANING("Substance, linear Rec.709");
    simd_float4 metal MEANING("Reflectance of units that are metal, and the share of units that are");
    float pitch PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Side of a unit");
    float relief PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height of the swells");
    float state PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest share of pores, moisture, oxide, deposit and wear");
    float shelter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of sky the lowest places lose");
    STAGE
} specimen_ground;

// --- [PRESETS] -------------------------------------------------------------------------

PRESET specimen_ground specimen_ground_mineral = {.color = {0.42F, 0.36F, 0.3F, 1.0F}, .metal = {0.53F, 0.51F, 0.49F, 0.5F}, .pitch = 0.0625F, .relief = 0.002F, .state = 0.6F, .shelter = 0.5F};
PRESET specimen_ground specimen_ground_iron = {.color = {0.2F, 0.2F, 0.2F, 1.0F}, .metal = {0.53F, 0.51F, 0.49F, 1.0F}, .pitch = 0.03125F, .relief = 0.0005F, .state = 0.3F, .shelter = 0.2F};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

inline auto specimen_ground::operator()(const Surface_state held) const -> Surface_state {
    const float rate = 2.0F * M_PI_F / pitch;
    const auto wave = [&](const float3 axis, const float phase) {
        const float at = metal::dot(held.site.point, axis) * rate + phase;
        return along(Dual<3>(metal::sin(at), axis * rate * metal::cos(at)), held.site);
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
    next.surface.base = color;
    next.surface.conductor = float4(metal.rgb, float(unit_draws(unit, 1U).x < metal.a));
    next.surface.edge = float3(1.0F);
    next.pores = next.moisture = next.oxide = next.deposit = next.wear = state * share.value;
    next.element = hashed(unit, 0U).x;
    next.surroundings.sky = float4(0.0F, 0.0F, 1.0F, 1.0F - shelter * (1.0F - share.value));
    next.surroundings.shapes[0].convexity = float2(swell.value * relief * rate * rate);
    next.surroundings.runoff = float2(1.0F - share.value);
    next.surroundings.loose = (1.0F - share) * relief;
    next.surroundings.water = (1.0F - share) * (0.5F * relief);
    return next;
}

#endif
