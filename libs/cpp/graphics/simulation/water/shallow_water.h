#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/simulation/domain.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/simulation/fields.h"
#include "graphics/simulation/world.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) simulation_shallow_role : uint32_t {
    simulation_shallow_role_state MEANING("Surface elevation relative to still water, velocities along x and z, water depth in meters. A volume one cell deep, as effect_water_role_ripples takes it"),
    simulation_shallow_role_bed MEANING("Elevation of the bed in meters relative to still water. Without it the bed is a depth below the surface"),
    simulation_shallow_role_raised MEANING("Initial surface elevation in meters, then speed along the first and second axes"),
    simulation_shallow_role_inflow MEANING("Depth added each second, negative for a drain. Next two lanes carry velocity of the source"),
    simulation_shallow_role_pressure MEANING("Pressure in Pa over the surface"),
    simulation_shallow_role_sea MEANING("Surface height and both velocities beyond the open sides"),
    simulation_shallow_role_velocity MEANING("Velocity of bodies on the low faces of each cell"),
    simulation_shallow_role_openness MEANING("Open share of each low face then of the column")
} simulation_shallow_role;

typedef struct SUBJECT(motion) simulation_shallow_water {
    float depth PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of still water, and the deepest water expected when choosing the step");
    float friction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Manning roughness in seconds per cube root meter, 0.01 for concrete and 0.035 for stones");
    float tension PARAMETER(parameter_unit_newton_per_meter, 0.0F, 1.0F, "Surface tension, 0.073 for clean water");
    float viscosity PARAMETER(parameter_unit_square_meter_per_second, 0.0F, 1.0F, "Kinematic viscosity");
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the short waves that move at their own phase speed");
    float seepage PARAMETER(parameter_unit_meter_per_second, 0.0F, __FLT_MAX__, "Rate of loss into the bed");
    float evaporation PARAMETER(parameter_unit_meter_per_second, 0.0F, __FLT_MAX__, "Rate of loss to the air");
    packed_float2 wind PARAMETER(parameter_unit_meter_per_second, -__FLT_MAX__, __FLT_MAX__, "Wind blowing along x and z") LANES("x", "z");
    uint32_t cycles PARAMETER(parameter_unit_one, 0, simulation_most_cycles, "Cycles to separate short waves from the current. 0 takes two");
} simulation_shallow_water;

typedef struct SUBJECT(motion) simulation_shallow_step {
    simulation_domain domain MEANING("First two axes along x and z of the water. One cell on the last axis");
    uint32_t cells PARAMETER(parameter_unit_one, 1, simulation_most_side, "Number of cells along each axis")[3];
    simulation_shallow_water water;
    float interval PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Seconds of flow");
} simulation_shallow_step;

static_assert(sizeof(simulation_shallow_water) == 40U && sizeof(simulation_shallow_step) == 104U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef enum __attribute__((enum_extensibility(closed))) simulation_shallow_quantity : uint32_t {
    simulation_shallow_quantity_height MEANING("Height of the surface above still water in meters"),
    simulation_shallow_quantity_velocity MEANING("Speed along the two axes in m/s"),
    simulation_shallow_quantity_depth MEANING("Depth above the bed in meters"),
    simulation_shallow_quantity_openness MEANING("Share of each column no body fills")
} simulation_shallow_quantity;

typedef struct SUBJECT(motion) simulation_shallow_scene {
    simulation_shallow_water water;
    uint32_t passing MEANING("1 for pictures their caller writes again after use");
    simulation_body_rows bodies;
    simulation_fields follows;
    METAL_OBJECT(MTLTexture) _Nullable bed MEANING("Elevation of the bed in meters relative to still water. Without it the bed is a depth below the surface");
    METAL_OBJECT(MTLTexture) _Nullable raised MEANING("Initial surface elevation in meters, then speed along the first and second axes");
    METAL_OBJECT(MTLTexture) _Nullable inflow MEANING("Depth added each second, negative for a drain. Next two lanes carry velocity of the source");
    METAL_OBJECT(MTLTexture) _Nullable pressure MEANING("Pressure in Pa over the surface");
    METAL_OBJECT(MTLTexture) _Nullable sea MEANING("Surface height and both velocities beyond the open sides");
} simulation_shallow_scene;

typedef struct REFERENCE simulation_shallow simulation_shallow;

#pragma clang assume_nonnull end

#endif

// --- [VALUES] --------------------------------------------------------------------------

PRESET(simulation_shallow_water, clean) = {.depth = 1.0F, .friction = 0.025F, .tension = 0.073F, .viscosity = 1.0e-6F, .dispersion = 1.0F, .cycles = 2U};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [PASS_ORDER]

[[gnu::nothrow]] MEANING("Advance a sheet of water in steps chosen by depth, capillarity and grid spacing") RECORD(simulation_shallow_role) size_t
    simulation_shallow_plan(const simulation_shallow_step* frame, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

// --- [SOLVER]

[[gnu::nothrow]] scheduling_status simulation_shallow_create(simulation_world* world,
    const simulation_domain* domain,
    float cell PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Side of a cell. An axis shorter than one cell is flat"),
    const simulation_shallow_scene* scene,
    simulation_shallow* _Nullable* _Nonnull water,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Holds from the next frame the world solves. Earlier frames keep their scenes") scheduling_status simulation_shallow_edit(
    simulation_shallow* water, const simulation_shallow_scene* scene, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Fills a volume with a quantity of a frame, at the slot the volume already names. The frame keeps its texture") scheduling_status simulation_shallow_field_read(
    const simulation_shallow* water, const simulation_frame* frame, simulation_shallow_quantity quantity, field_picture* volume, void* _Nullable* _Nullable error);

[[gnu::nothrow]] void simulation_shallow_destroy(simulation_shallow* _Nullable water);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
