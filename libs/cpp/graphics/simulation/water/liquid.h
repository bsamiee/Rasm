#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/fluids/flow.h"

#include "poured.h"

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

typedef struct simulation_liquid_affine {
    packed_float3 slope[3];
    packed_float3 color;
} simulation_liquid_affine;

typedef struct SUBJECT(motion) simulation_liquid_frame {
    simulation_domain domain;
    uint32_t cells MEANING("Cells across each axis")[3];
    simulation_liquid_matter matter;
    packed_float3 start MEANING("Least corner of the volume poured at the beginning, in meters");
    packed_float3 span MEANING("Size of that volume, or zero to fill from sources alone");
    float interval PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Seconds to advance");
    float time PARAMETER(parameter_unit_second, -__FLT_MAX__, __FLT_MAX__, "Time at the end of this interval");
    float before PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "How long before the last step to draw the surface");
    float scale PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Points to a meter for the outline and its container");
    uint32_t seed;
    uint32_t count PARAMETER(parameter_unit_one, 1, INT32_MAX, "Capacity in parcels");
    uint32_t substeps PARAMETER(parameter_unit_one, 1, 64, "Times to move in one step");
    uint32_t cycles PARAMETER(parameter_unit_one, 1, simulation_most_cycles, "Multigrid cycles for pressure and spacing");
} simulation_liquid_frame;

static_assert(sizeof(simulation_liquid_affine) == 48U && sizeof(simulation_liquid_frame) == 168U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef enum __attribute__((enum_extensibility(closed))) simulation_liquid_role : uint32_t {
    simulation_liquid_role_grid MEANING("Velocity along each axis, then the share occupied by liquid"),
    simulation_liquid_role_distance MEANING("Signed distance in meters, negative inside"),
    simulation_liquid_role_dye MEANING("Linear color and temperature in kelvin"),
    simulation_liquid_role_particles MEANING("Parcels in cell order"),
    simulation_liquid_role_affine MEANING("Velocity gradients and color of the parcels in that order"),
    simulation_liquid_role_outline MEANING("Signed distance in points for a flat picture"),
    simulation_liquid_role_container MEANING("Signed distance in points, positive outside the container"),
    simulation_liquid_role_sea MEANING("Surface height in meters along y, then velocity along x, y and z"),
    simulation_liquid_role_velocity,
    simulation_liquid_role_openness
} simulation_liquid_role;

typedef enum __attribute__((enum_extensibility(closed))) simulation_liquid_quantity : uint32_t {
    simulation_liquid_quantity_velocity,
    simulation_liquid_quantity_share,
    simulation_liquid_quantity_distance,
    simulation_liquid_quantity_color,
    simulation_liquid_quantity_temperature
} simulation_liquid_quantity;

typedef struct SUBJECT(motion) simulation_liquid_step {
    simulation_liquid_frame frame;
    simulation_fluid_source_rows sources;
    simulation_fields follows;
} simulation_liquid_step;

typedef struct SUBJECT(motion) simulation_liquid_scene {
    simulation_liquid_matter matter;
    packed_float3 start;
    packed_float3 span;
    uint32_t seed;
    uint32_t count;
    uint32_t substeps;
    uint32_t cycles;
    uint32_t passing;
    simulation_body_rows bodies;
    simulation_fluid_source_rows sources;
    simulation_fields follows;
    METAL_OBJECT(MTLTexture) _Nullable sea;
} simulation_liquid_scene;

typedef struct REFERENCE simulation_liquid simulation_liquid;

#pragma clang assume_nonnull end

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [PASS_ORDER]

[[gnu::nothrow]] MEANING("Advance liquid parcels and their affine motion through an incompressible grid. Supply parcels to draw without advancing") RECORD(simulation_liquid_role) size_t
    simulation_liquid_plan(const simulation_liquid_step* frame, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

// --- [SOLVER]

[[gnu::nothrow]] scheduling_status simulation_liquid_create(simulation_world* world,
    const simulation_domain* domain,
    float cell PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Side of a cell. An axis shorter than one cell is flat"),
    const simulation_liquid_scene* scene,
    simulation_liquid* _Nullable* _Nonnull liquid,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Holds from the next frame the world solves. Earlier frames keep their scenes") scheduling_status simulation_liquid_edit(
    simulation_liquid* liquid, const simulation_liquid_scene* scene, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Fills a volume with a quantity of a frame, at the slot the volume already names. The frame keeps its texture") scheduling_status simulation_liquid_field_read(
    const simulation_liquid* liquid, const simulation_frame* frame, simulation_liquid_quantity quantity, field_picture* volume, void* _Nullable* _Nullable error);

[[gnu::nothrow]] void simulation_liquid_destroy(simulation_liquid* _Nullable liquid);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
