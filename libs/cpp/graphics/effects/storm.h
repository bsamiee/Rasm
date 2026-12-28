#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/weather.h"

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float water_index = 1.333F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef struct effect_storm_wind {
    shading_weather_wind before MEANING("Wind of the spell before");
    shading_weather_wind wind;
    float begun MEANING("Seconds since the spell before began");
    float since MEANING("Seconds since this one began");
    float share MEANING("How far this one has come on, from 0 to 1");
#ifdef __METAL_VERSION__
    auto operator()(const float3 point) const -> float3 { return share < 1.0F ? metal::mix(before(point, begun), wind(point, since), share) : wind(point, since); }
#endif
} effect_storm_wind;

static_assert(sizeof(effect_storm_wind) == 76U && alignof(effect_storm_wind) == 4U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
