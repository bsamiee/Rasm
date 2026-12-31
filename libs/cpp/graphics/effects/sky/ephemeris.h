#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#include "air.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

#ifndef __METAL_VERSION__
#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_sky_place {
    double time MEANING("Seconds since the start of 1970 in universal time, leap seconds left out");
    float latitude PARAMETER(parameter_unit_radian, -1.5707964F, 1.5707964F, "North of the equator above 0");
    float longitude PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "East of Greenwich above 0");
    float elevation PARAMETER(parameter_unit_meter, -500.0F, 10000.0F, "Height of the ground above sea level");
    float north PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Way north lies in the scene, turned from -z toward x") USUAL(-3.1415927F, 3.1415927F);
    float pressure PARAMETER(parameter_unit_pascal, 0.0F, 110000.0F, "Pressure of the air there, which lifts what stands near the horizon. 0 for none") USUAL(60000.0F, 103000.0F);
    float temperature PARAMETER(parameter_unit_kelvin, 150.0F, 350.0F, "Temperature of that air") USUAL(250.0F, 315.0F);
    float delay PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time the turning Earth has fallen behind even time. 69.2 since 2017, 10600 in the year 0") USUAL(0.0F, 100.0F);
    float haze PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Optical depth of aerosols at 500 nm. 0 follows the place and month") USUAL(0.0F, 1.0F);
} effect_sky_place;

typedef struct effect_sky_bodies {
    effect_sky_body sun;
    effect_sky_body moon;
    float phase PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Angle at the moon between the sun and the eye, 0 when it is full");
    packed_float3x3 stars MEANING("Turn of a direction from the equator and equinox of 2000 into the scene");
} effect_sky_bodies;

static_assert(sizeof(effect_sky_place) == 40U && alignof(effect_sky_place) == 8U && sizeof(effect_sky_bodies) == 2U * sizeof(effect_sky_body) + 40U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Sun, moon and stars as they stand over a place at a time, within 0.02 degrees from 1900 to 2100, with y up") effect_sky_bodies effect_sky_bodies_read(
    const effect_sky_place* place);

#pragma clang assume_nonnull end

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
