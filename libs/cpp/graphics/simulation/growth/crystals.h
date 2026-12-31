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

#include "reaction.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) simulation_crystal_parameters {
    float temperature PARAMETER(parameter_unit_kelvin, 233.15F, 273.15F, "Temperature of the air around the crystal");
    float vapor PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Excess of vapor over saturation at the temperature of the ice, as a share of saturation");
    float drive PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Vapor available at an open edge in units of the ice it can lay down");
    float noise PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Variation of the vapor over four widths of the growing edge");
    float rotation PARAMETER(parameter_unit_radian, -__FLT_MAX__, __FLT_MAX__, "Turn of the six arms in the plane");
    float supply PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "Rate at which the air replaces the vapor the ice takes up");
    float pace PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "Relaxation times of the ice front in one second");
    uint32_t seed SEED("Another pattern of side branches");
} simulation_crystal_parameters;

typedef enum __attribute__((enum_extensibility(closed))) simulation_crystal_role : uint32_t {
    simulation_crystal_role_state MEANING("Ice share, remaining vapor, first arrival and distance the front has come"),
    simulation_crystal_role_height MEANING("Thickness of ice in meters"),
    simulation_crystal_role_raised MEANING("Share of ice at the start. Without it a single seed grows at the center"),
    simulation_crystal_role_vapor MEANING("Share of supersaturation supplied at each place"),
    simulation_crystal_role_openness MEANING("Share of the sheet open to growth")
} simulation_crystal_role;

typedef struct SUBJECT(pattern) simulation_crystal_step {
    simulation_domain domain;
    uint32_t cells PARAMETER(parameter_unit_one, 1, simulation_most_side, "Cells across and down the sheet, then one")[3];
    simulation_crystal_parameters parameters;
    float time PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time at the end of the step");
    float interval PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Duration of the step");
} simulation_crystal_step;

typedef struct simulation_crystal_growth {
    simulation_crystal_step step;
    packed_float2 barriers MEANING("Supersaturation barriers at the prism face and the basal face");
} simulation_crystal_growth;

static_assert(sizeof(simulation_crystal_growth) == 108U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef struct SUBJECT(pattern) simulation_crystal_scene {
    simulation_crystal_parameters parameters;
    uint32_t passing;
    simulation_body_rows bodies;
    simulation_fields follows;
    METAL_OBJECT(MTLTexture) _Nullable raised;
    METAL_OBJECT(MTLTexture) _Nullable vapor;
} simulation_crystal_scene;

typedef struct REFERENCE simulation_crystal simulation_crystal;

#pragma clang assume_nonnull end

#endif

// --- [VALUES] --------------------------------------------------------------------------

PRESET(simulation_crystal_parameters, plate) = {.temperature = 258.15F, .vapor = 0.005F, .drive = 0.55F, .noise = 0.0F, .pace = 100.0F, .seed = 3U};
PRESET(simulation_crystal_parameters, star) = {.temperature = 258.15F, .vapor = 0.03F, .drive = 0.55F, .noise = 0.0F, .pace = 100.0F, .seed = 3U};
PRESET(simulation_crystal_parameters, fern) = {.temperature = 258.15F, .vapor = 0.14F, .drive = 0.65F, .noise = 0.035F, .pace = 100.0F, .seed = 3U};
PRESET(simulation_crystal_parameters, column) = {.temperature = 268.15F, .vapor = 0.005F, .drive = 0.55F, .noise = 0.0F, .pace = 100.0F, .seed = 3U};

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [PASS_ORDER]

[[gnu::nothrow]] MEANING("Divides a frame into steps short enough to be stable, so the same time gives the same crystal at any frame rate") size_t simulation_crystal_plan(
    const simulation_crystal_step* frame, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

// --- [SOLVER]

[[gnu::nothrow]] scheduling_status simulation_crystal_create(simulation_world* world,
    const simulation_domain* domain,
    float cell PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Side of a cell on the crystal sheet"),
    const simulation_crystal_scene* scene,
    simulation_crystal* _Nullable* _Nonnull crystal,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Holds from the next frame the world solves. What has grown stays") scheduling_status simulation_crystal_edit(
    simulation_crystal* crystal, const simulation_crystal_scene* scene, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Fills a volume with a quantity of a frame, at the slot the volume already names. The frame keeps its texture") scheduling_status simulation_crystal_field_read(
    const simulation_crystal* crystal, const simulation_frame* frame, simulation_reaction_quantity quantity, field_picture* volume, void* _Nullable* _Nullable error);

[[gnu::nothrow]] void simulation_crystal_destroy(simulation_crystal* _Nullable crystal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
