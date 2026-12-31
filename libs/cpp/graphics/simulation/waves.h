#pragma once

#include "data/parameters/parameter.h"
#include "domain.h"
#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "fields.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/fields/pictures.h"
#include "world.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) simulation_wave_role : uint32_t {
    simulation_wave_role_surface MEANING("Height, then its slope along each axis"),
    simulation_wave_role_state MEANING("Height in meters and its rate in m/s, kept from one frame to the next"),
    simulation_wave_role_raised MEANING("Heights at rest the frame starts from, in place of the state before it. This, the forcing and the speeds cover the domain at any size"),
    simulation_wave_role_forcing MEANING("Acceleration of the height, in m/s2"),
    simulation_wave_role_speeds MEANING("Share of the speed at each place, from 0 to 1"),
    simulation_wave_role_openness MEANING("Share of each cell that is open, in the fourth value. Waves reflect where it is a half or less")
} simulation_wave_role;

typedef struct SUBJECT(motion) simulation_wave_step {
    simulation_domain domain;
    uint32_t cells PARAMETER(parameter_unit_one, 1, simulation_most_side, "Cells along each axis, 1 on an axis the waves do not run along")[3];
    float speed PARAMETER(parameter_unit_meter_per_second, 0.0F, __FLT_MAX__, "How fast a wave travels. On a drum, the root of tension over mass for each square meter");
    float damping PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "Rate at which motion dies") USUAL(0.0F, 5.0F);
    float absorption PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Width of the layer before an open side that takes in waves");
    float interval PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time the frame covers");
} simulation_wave_step;

static_assert(sizeof(simulation_wave_step) == 76U && alignof(simulation_wave_step) == 4U && __builtin_offsetof(simulation_wave_step, speed) == 60U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef enum __attribute__((enum_extensibility(closed))) simulation_wave_quantity : uint32_t {
    simulation_wave_quantity_height MEANING("Height in meters"),
    simulation_wave_quantity_rate MEANING("How fast the height grows, in m/s"),
    simulation_wave_quantity_slope MEANING("Slope along each axis, in a texture whose first lane is the height"),
    simulation_wave_quantity_openness MEANING("Share of each cell no body fills, in a scene with bodies")
} simulation_wave_quantity;

enum { simulation_wave_quantity_count = simulation_wave_quantity_openness + 1 };

typedef struct SUBJECT(motion) simulation_wave_scene {
    float speed PARAMETER(parameter_unit_meter_per_second, 0.0F, __FLT_MAX__, "How fast a wave travels. On a drum, the root of tension over mass for each square meter");
    float damping PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "Rate at which motion dies") USUAL(0.0F, 5.0F);
    float absorption PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Width of the layer before an open side that takes in waves");
    uint32_t passing MEANING("1 where a texture named here is written again after the frame it served. Its frames are then solved once, and a time that needs them again is refused");
    simulation_body_rows bodies MEANING("What stands in the waves and reflects them, simulation_most_bodies at most");
    simulation_fields follows MEANING("Fields that shapes and numbers of the bodies follow");
    METAL_OBJECT(MTLTexture) _Nullable forcing MEANING("Volume texture of the acceleration of the height, in m/s2");
    METAL_OBJECT(MTLTexture) _Nullable speeds MEANING("Volume texture of the share of the speed at each place, from 0 to 1");
    METAL_OBJECT(MTLTexture) _Nullable raised MEANING("Volume texture of the heights the surface takes, at rest, as this scene begins. Null to go on from where it is");
} simulation_wave_scene;

typedef struct REFERENCE simulation_waves simulation_waves;

#pragma clang assume_nonnull end

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [PASS_ORDER]

[[gnu::nothrow]] MEANING("Divides a frame into steps its fastest wave cannot outrun, and refuses one that needs more than 4,096") RECORD(simulation_wave_role) size_t
    simulation_waves_plan(const simulation_wave_step* frame, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

// --- [SOLVER]

[[gnu::nothrow]] scheduling_status simulation_waves_create(simulation_world* world,
    const simulation_domain* domain,
    float cell PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Side of a cell. An axis shorter than one cell is flat"),
    const simulation_wave_scene* scene,
    simulation_waves* _Nullable* _Nonnull waves,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Holds from the next frame the world solves. Earlier ones keep the scenes they ran with, and heights another edit at the same frame raised stay") scheduling_status
simulation_waves_edit(simulation_waves* waves, const simulation_wave_scene* scene, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Fills a volume with a quantity of a frame, at the slot the volume already names. The frame keeps its texture") scheduling_status simulation_waves_field_read(
    const simulation_waves* waves, const simulation_frame* frame, simulation_wave_quantity quantity, field_picture* volume, void* _Nullable* _Nullable error);

[[gnu::nothrow]] void simulation_waves_destroy(simulation_waves* _Nullable waves);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
