#pragma once

#include "domain.h"
#include "graphics/shading/parameter.h"
#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#include "graphics/simulation/fluids/flow.h"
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

typedef enum simulation_wave_role : uint32_t {
    simulation_wave_role_surface MEANING("Height, then its slope along each axis"),
    simulation_wave_role_state MEANING("Height in meters and its rate in m/s, kept from one frame to the next"),
    simulation_wave_role_raised MEANING("Heights at rest the frame starts from, in place of the state before it"),
    simulation_wave_role_forcing MEANING("Acceleration of the height, in m/s2"),
    simulation_wave_role_speeds MEANING("Share of the speed at each place, from 0 to 1"),
    simulation_wave_role_openness MEANING("Share of each cell that is open, in the fourth value. Waves reflect where it is a half or less")
} simulation_wave_role;

typedef struct simulation_wave_step {
    simulation_domain domain;
    uint32_t cells PARAMETER(parameter_unit_one, 1, simulation_most_side, "Cells along each axis, 1 on an axis the waves do not run along")[3];
    float speed PARAMETER(parameter_unit_meter_per_second, 0.0F, __FLT_MAX__, "How fast a wave travels. On a drum, the root of tension over mass for each square meter");
    float damping PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "Rate at which motion dies") USUAL(0.0F, 5.0F);
    float absorption PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Width of the layer before an open side that takes in waves");
    float interval PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time the frame covers");
} simulation_wave_step;

static_assert(sizeof(wave_step) == 52U && alignof(wave_step) == 4U && __builtin_offsetof(wave_step, speed) == 36U);
static_assert(sizeof(simulation_wave_step) == 64U && alignof(simulation_wave_step) == 4U && __builtin_offsetof(simulation_wave_step, speed) == 48U);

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

// --- [PASS_ORDER]

[[gnu::nothrow]] MEANING("Divides a frame into steps its fastest wave cannot outrun, and refuses one that needs more than 4,096") size_t
    simulation_waves_plan(const simulation_wave_step* frame, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

// --- [SOLVER]

[[gnu::nothrow]] scheduling_status simulation_waves_create(
    simulation_library* library, const simulation_domain* domain, float cell, simulation_waves* _Nullable* _Nonnull waves, void* _Nullable* _Nullable error);

[[gnu::nothrow]] scheduling_status simulation_waves_advance(simulation_waves* waves,
    const wave_step* step,
    METAL_OBJECT(MTLTexture) _Nullable forcing,
    METAL_OBJECT(MTLTexture) _Nullable depth,
    const simulation_body* _Nullable obstacles,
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
