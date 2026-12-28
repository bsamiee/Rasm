#pragma once

#include "domain.h"
#include "graphics/shading/parameter.h"
#ifndef __METAL_VERSION__
#include <stddef.h>

#include "fluids/flow.h"
#include "library.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct wave_step {
    simulation_domain domain;
    float speed PARAMETER("m/s", 0.0F, __FLT_MAX__, "How fast a wave travels. Shallow water gives the root of gravity times depth");
    float damping PARAMETER("1/s", 0.0F, __FLT_MAX__, "Rate at which motion dies") USUAL(0.0F, 5.0F);
    float shore PARAMETER("m", 0.0F, __FLT_MAX__, "Width of the band before an open side that swallows waves not leaving straight through it");
    float interval PARAMETER("s", 0.0F, __FLT_MAX__, "Time one step covers");
} wave_step;

static_assert(sizeof(wave_step) == 52U && alignof(wave_step) == 4U && __builtin_offsetof(wave_step, speed) == 36U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef struct simulation_waves simulation_waves;

#pragma clang assume_nonnull end

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

[[gnu::nothrow]] scheduling_status simulation_waves_create(
    simulation_library* library, const simulation_domain* domain, float cell, simulation_waves* _Nullable* _Nonnull waves, void* _Nullable* _Nullable error);

[[gnu::nothrow]] scheduling_status simulation_waves_advance(simulation_waves* waves,
    const wave_step* step,
    METAL_OBJECT(MTLTexture) _Nullable forcing,
    METAL_OBJECT(MTLTexture) _Nullable depth,
    const fluid_obstacle* _Nullable obstacles,
    size_t obstacle_count,
    scheduling_pace pace,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Height and spatial gradient until the next advance, null before the first successful advance") void* _Nullable simulation_waves_surface_read(const simulation_waves* waves);

[[gnu::nothrow]] MEANING("Height and rate until the next advance, null before the first successful advance") void* _Nullable simulation_waves_state_read(const simulation_waves* waves);

[[gnu::nothrow]] void simulation_waves_destroy(simulation_waves* _Nullable waves);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
