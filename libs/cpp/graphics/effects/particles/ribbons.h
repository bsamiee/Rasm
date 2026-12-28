#pragma once

#include "graphics/shading/fields/control.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/value_scale.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_ribbon_lanes = 32U, effect_ribbon_segments = effect_ribbon_lanes - 3U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_ribbon_station {
    packed_float3 place MEANING("Place in the box of the flow");
    float gain MEANING("Strength from the element it started at, below 0 where nothing leads here from the station before, 0 for none");
    packed_float3 side MEANING("Unit side of the band in depth, carried along the way without a twist of its own");
    float width MEANING("Factor on the width, from the size of that element");
    float speed MEANING("Length of the way in a second");
    float left MEANING("Share of its life still ahead");
} effect_ribbon_station;

typedef struct effect_ribbon_flight {
    packed_float3 corner MEANING("Least corner of the box the flow fills. A flat box counts in shorter sides of the picture and has no depth");
    packed_float3 size;
    packed_float2 ending MEANING("Shares of a life that pass in a second, for the longest life and for the shortest. 0 for ribbons that last until they leave the box");
    float swirls PARAMETER(parameter_unit_one, 0x1p-10F, INFINITY, "Width of the swirls ribbons follow where no flow is given, in shorter sides");
    float speed PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Factor on the speed of the flow") USUAL(0.1F, 10.0F);
    float interval PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Length of the step");
    uint32_t stations MEANING("Places each ribbon keeps");
    uint32_t count MEANING("Ribbons");
    uint32_t seed SEED("Other places and lives");
} effect_ribbon_flight;

typedef struct effect_ribbon_look {
    shading_value_scale speeds MEANING("Scale of the speeds, whose shares the colors stand at");
    field_blend blend MEANING("How those colors run into each other");
    uint32_t knots MEANING("Colors by speed, in a buffer of their own, which those from root to tip then tint. 0 for these alone");
    packed_float4 root MEANING("Straight color where a ribbon grows");
    packed_float4 tip MEANING("Straight color at its old end");
    packed_float2 extent MEANING("Pixels of the picture");
    float scale MEANING("Pixels one length of a flat box takes");
    float width MEANING("Half the width where a ribbon grows, in pixels, or in lengths of the box where the look says so");
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the width a ribbon loses to its old end, and with it of its strength");
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the half width over which its edge fades");
    float fading PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Exponent on the share of the life still ahead. 0 keeps the strength to the end") USUAL(0.0F, 4.0F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Way from the step before the last to the last at which it is drawn");
    uint32_t in_box MEANING("1 for a width in lengths of the box");
} effect_ribbon_look;

static_assert(sizeof(effect_ribbon_station) == 40U && alignof(effect_ribbon_station) == 4U && __builtin_offsetof(effect_ribbon_station, speed) == 32U);
static_assert(sizeof(effect_ribbon_flight) == 56U && alignof(effect_ribbon_flight) == 4U && __builtin_offsetof(effect_ribbon_flight, swirls) == 32U);
static_assert(sizeof(effect_ribbon_look) == 112U && alignof(effect_ribbon_look) == 4U && __builtin_offsetof(effect_ribbon_look, extent) == 76U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

MEANING("Velocity of swirls that neither gather nor spread, about 1 at its strongest") static inline auto effect_swirls(const float2 place, const float width, const uint seed) -> float2 {
    return perlin_noise<float4>(place / width, seed).yx * float2(1.0F, -1.0F);
}

#endif
