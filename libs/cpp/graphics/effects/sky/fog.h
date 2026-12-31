#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/patterns/density.h"

#include "air.h"

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_sky_most_fogs = 8, effect_sky_most_fog_samples = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) effect_sky_fog {
    imaging_density_transfer paint MEANING("How thickness turns to color, and the glow around the sun. An extinction below 0 and a full share of the light behind lay it over a picture like a veil. "
                                           "The plan names its two textures");
#ifdef __METAL_VERSION__
    const device void* fields;
#else
    const void* _Nullable fields
        MEANING("Chain of what the extinction follows, as field_graph_lower writes it for this record, so fog lies in banks, clearings and billows. Its places are meters from the origin of the fog, "
                "y up, and shares of the picture drawn, whole or a piece, for a field of the frame. Null for even fog");
#endif
    packed_float3 travel MEANING("Meters from the ground under the eye to the origin of the fog, which wind and a moving camera change");
    packed_float3 toward MEANING("Unit direction toward the light it glows around, y up");
    float extinction PARAMETER(parameter_unit_per_meter, 0.0F, __FLT_MAX__, "Light lost along a meter where it is densest. 3.912 over the distance at which a dark hill fades") USUAL(1.0e-4F, 0.05F);
    float height PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Height above that ground up to which it is full, or the middle of a layer. Infinite for even fog");
    float thickness PARAMETER(parameter_unit_meter, 0.1F, INFINITY, "Rise over which it thins") USUAL(5.0F, 2000.0F);
    effect_sky_profile profile;
    float start PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from the eye at which it begins");
    float cutoff PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from the eye beyond which there is none, 0 for no end");
    uint32_t samples PARAMETER(parameter_unit_one, 1, effect_sky_most_fog_samples, "Places along a ray where the fields are read") USUAL(6, 16) SUBJECT(quality);
    uint32_t colors MEANING("Number of its colors by thickness among the textures the caller gives, counted from 1");
    uint32_t glow MEANING("Number of its light by thickness there, 0 to keep the color");
    uint32_t pictures MEANING("Number of the first picture its fields read there. The others follow it");
    float time SUPPLIED("Time of the scene");
    uint32_t reserved;
} effect_sky_fog;

static_assert(sizeof(effect_sky_fog) == 152U && alignof(effect_sky_fog) == 8U && __builtin_offsetof(effect_sky_fog, fields) == 72U && __builtin_offsetof(effect_sky_fog, extinction) == 104U);
