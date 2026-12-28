#pragma once

#include "graphics/effects/environment/water.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifndef __METAL_VERSION__
#include "graphics/simulation/library.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { ocean_radix = 16, ocean_longest_side = 1024 };

typedef enum ocean_constant : uint32_t { ocean_constant_side } ocean_constant;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ocean_sea {
    packed_float3 sizes PARAMETER("m", 0.0F, __FLT_MAX__, "Side of the square each band repeats over, from ripples to swell");
    packed_float2 wind PARAMETER("m/s", -100.0F, 100.0F, "Wind 10 m above the water");
    float fetch PARAMETER("m", 1.0F, __FLT_MAX__, "Distance over which the wind has blown") USUAL(1e3F, 1e6F);
    float depth PARAMETER("m", 0.01F, __FLT_MAX__, "Depth of the water");
    float minimum_wind_speed PARAMETER("m/s", 0.01F, 100.0F, "Least wind the waves answer to");
    float peak_enhancement PARAMETER("1", 1.0F, 20.0F, "How much a young sea gathers at its main wavelength") USUAL(1.0F, 7.0F);
    float directional_spread PARAMETER("1", 0.0F, 1000.0F, "Power of the cosine that narrows waves to the wind. 0 sends them everywhere") USUAL(0.0F, 30.0F);
    float isotropic_share PARAMETER("1", 0.0F, 1.0F, "Share of the waves that runs in every direction");
    uint32_t seed MEANING("Draw of the waves");
} ocean_sea;

typedef struct ocean_motion {
    packed_float3 sizes PARAMETER("m", 0.0F, __FLT_MAX__, "Sides the spectrum was drawn for");
    packed_float2 time PARAMETER("s", -__FLT_MAX__, __FLT_MAX__, "Time, and the part of it the first value rounds away");
    float choppiness PARAMETER("1", 0.0F, 2.0F, "How far water moves toward the crests") USUAL(0.0F, 1.2F);
} ocean_motion;

typedef struct ocean_crests {
    packed_float3 sizes PARAMETER("m", 0.0F, __FLT_MAX__, "Sides the spectrum was drawn for");
    packed_float2 displacement PARAMETER("m", -__FLT_MAX__, __FLT_MAX__, "Way the foam drifted since the last frame");
    packed_float2 breaking PARAMETER("1", 0.0F, 10.0F, "Squeeze of the surface at which foam starts and is full");
    float retention PARAMETER("1", 0.0F, 1.0F, "Share of the last foam that is left");
} ocean_crests;

static_assert(sizeof(ocean_sea) == 48U && alignof(ocean_sea) == 4U && __builtin_offsetof(ocean_sea, fetch) == 20U);
static_assert(sizeof(ocean_motion) == 24U && sizeof(ocean_crests) == 32U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef struct simulation_ocean simulation_ocean;

typedef struct simulation_foam {
    packed_float2 breaking PARAMETER("1", 0.0F, 10.0F, "Squeeze of the surface at which foam starts and is full");
    packed_float2 drift PARAMETER("m/s", -100.0F, 100.0F, "Way foam travels over the water");
    float half_life PARAMETER("s", 0.0F, __FLT_MAX__, "Time in which half the foam is gone. 0 keeps it on breaking crests alone");
} simulation_foam;

#pragma clang assume_nonnull end

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

[[gnu::nothrow]] simulation_status simulation_ocean_create(
    simulation_library* library, const ocean_sea* sea, uint32_t side, simulation_ocean* _Nullable* _Nonnull ocean, const simulation_error* _Nullable* _Nullable error);

[[gnu::nothrow]] simulation_status simulation_ocean_advance(
    simulation_ocean* ocean, double time, float choppiness, const simulation_foam* _Nullable foam, const simulation_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("The ocean_maps layers that render_ocean draws until the next advance, null before the first successful advance") void* _Nullable simulation_ocean_waves_read(
    const simulation_ocean* ocean);

[[gnu::nothrow]] MEANING("Bands from the first successful advance until destruction, otherwise null. The first texel holds slope variance") void* _Nullable simulation_ocean_spectrum_read(
    const simulation_ocean* ocean);

[[gnu::nothrow]] MEANING("Array texture of foam, null after an advance without foam") void* _Nullable simulation_ocean_foam_read(const simulation_ocean* ocean);

[[gnu::nothrow]] void simulation_ocean_destroy(simulation_ocean* _Nullable ocean);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
