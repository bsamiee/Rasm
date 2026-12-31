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

typedef enum __attribute__((enum_extensibility(closed))) simulation_reaction_model : uint32_t {
    simulation_reaction_model_gray_scott MEANING("Spots that divide, worms, mazes and holes, which come to rest"),
    simulation_reaction_model_fitzhugh_nagumo MEANING("Pulses that travel as rings and spirals and leave the ground as it was")
} simulation_reaction_model;

typedef struct SUBJECT(pattern) simulation_reaction_parameters {
    simulation_reaction_model model;
    float spacing PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Distance between neighboring marks of a grown pattern, or between the arms of a spiral");
    float speed PARAMETER(
        parameter_unit_meter_per_second, 0x1p-126F, __FLT_MAX__, "Speed at which a straight front takes bare ground. One around a small start is about a fifth slower, and one along the grain faster");
    packed_float2 rates PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Feed and kill of Gray and Scott, or the threshold a pulse has to pass and how fast the ground recovers behind it")
        LANES("feed or threshold", "kill or recovery");
    float ratio PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the slower substance over that of the faster") USUAL(0.25F, 0.5F);
    packed_float2 grain PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction stripes run along, right and down. Its length is the share of the stretch it has");
    float stretch PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Spread along the grain over that across it. 1.5 already lays every stripe along it") USUAL(1.0F, 3.0F);
    float height PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Height of a full mark");
    float period PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time from one start to the next, which sends rings from it. 0 starts once");
} simulation_reaction_parameters;

typedef struct SUBJECT(pattern) simulation_reaction_step {
    simulation_domain domain;
    uint32_t cells PARAMETER(parameter_unit_one, 1, simulation_most_side, "Cells along each axis, 1 through the sheet")[3];
    simulation_reaction_parameters parameters;
    float time PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Moment the frame ends at");
    float interval PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time the frame covers");
    uint32_t begins MEANING("1 for a frame that lays the start, onto what has grown. A first frame does so by itself");
} simulation_reaction_step;

typedef struct simulation_reaction_leg {
    simulation_domain domain;
    simulation_reaction_parameters parameters;
    float unit MEANING("Meters to one unit of length of the equations");
    float interval MEANING("Units of time in one step");
    float start MEANING("Seconds at which the leg starts");
    float duration MEANING("Seconds it covers");
    uint32_t steps;
} simulation_reaction_leg;

typedef enum __attribute__((enum_extensibility(closed))) simulation_reaction_role : uint32_t {
    simulation_reaction_role_state
    MEANING("Amount that forms the marks, the substance beside it, when the front came in seconds and how far it had traveled in meters, kept from one frame to the next"),
    simulation_reaction_role_raised MEANING("Where it starts, from 0 to 1, and in a second value the ground a pulse cannot enter yet"),
    simulation_reaction_role_rates MEANING("The two rates at each place"),
    simulation_reaction_role_pace MEANING("Share of the speed at each place, from 0 to 1"),
    simulation_reaction_role_grain MEANING("The grain at each place"),
    simulation_reaction_role_openness MEANING("Share of each cell that is open, in the fourth value. Nothing passes where it is a half or less")
} simulation_reaction_role;

static_assert(sizeof(simulation_reaction_parameters) == 44U && alignof(simulation_reaction_parameters) == 4U && __builtin_offsetof(simulation_reaction_parameters, grain) == 24U);
static_assert(sizeof(simulation_reaction_leg) == sizeof(simulation_domain) + 64U && __builtin_offsetof(simulation_reaction_leg, unit) == sizeof(simulation_domain) + 44U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef enum __attribute__((enum_extensibility(closed))) simulation_reaction_quantity : uint32_t {
    simulation_reaction_quantity_amount MEANING("What forms the marks, from 0 to 1"),
    simulation_reaction_quantity_second MEANING("What the marks live on, or what quiets a pulse"),
    simulation_reaction_quantity_height MEANING("Height of the marks in meters"),
    simulation_reaction_quantity_arrival MEANING("When the front came, in seconds. The present time where it has not"),
    simulation_reaction_quantity_age MEANING("Seconds since the front came. 0 where it has not"),
    simulation_reaction_quantity_distance MEANING("How far the front had traveled from its start, in meters. Negative where it has not come")
} simulation_reaction_quantity;

enum { simulation_reaction_quantity_count = simulation_reaction_quantity_distance + 1 };

typedef struct SUBJECT(pattern) simulation_reaction_scene {
    simulation_reaction_parameters parameters;
    uint32_t passing MEANING("1 where a texture named here is written again after the frame it served. Its frames are then solved once, and a time that needs them again is refused");
    simulation_body_rows bodies MEANING("What the pattern cannot enter, simulation_most_bodies at most");
    simulation_fields follows MEANING("Fields that shapes and numbers of the bodies follow");
    METAL_OBJECT(MTLTexture) _Nullable raised MEANING("Volume texture of where it starts, once it is first named and again after each period. It adds to what has grown");
    METAL_OBJECT(MTLTexture) _Nullable rates MEANING("Volume texture of the two rates, in place of those of the parameters");
    METAL_OBJECT(MTLTexture) _Nullable pace MEANING("Volume texture of the share of the speed at each place, from 0 to 1");
    METAL_OBJECT(MTLTexture) _Nullable grain MEANING("Volume texture of the grain, in place of that of the parameters");
} simulation_reaction_scene;

typedef struct REFERENCE simulation_reaction simulation_reaction;

#pragma clang assume_nonnull end

#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { simulation_reaction_constant_model = 0, simulation_reaction_tile = 16, simulation_reaction_rings = 4, simulation_reaction_padded = 24 };

PRESET(simulation_reaction_parameters, maze) = {
    .model = simulation_reaction_model_gray_scott, .spacing = 0.05F, .speed = 0.05F, .rates = {0.033F, 0.0588F}, .ratio = 0.35F, .stretch = 1.0F, .height = 0.002F
};

PRESET(simulation_reaction_parameters, stripes) = {
    .model = simulation_reaction_model_gray_scott, .spacing = 0.05F, .speed = 0.05F, .rates = {0.033F, 0.0588F}, .ratio = 0.35F, .grain = {1.0F, 0.0F}, .stretch = 2.0F, .height = 0.002F
};

PRESET(simulation_reaction_parameters, spots) = {
    .model = simulation_reaction_model_gray_scott, .spacing = 0.05F, .speed = 0.05F, .rates = {0.033F, 0.0635F}, .ratio = 0.35F, .stretch = 1.0F, .height = 0.002F
};

PRESET(simulation_reaction_parameters, worms) = {
    .model = simulation_reaction_model_gray_scott, .spacing = 0.05F, .speed = 0.05F, .rates = {0.05F, 0.0645F}, .ratio = 0.35F, .stretch = 1.0F, .height = 0.002F
};

PRESET(simulation_reaction_parameters, holes) = {
    .model = simulation_reaction_model_gray_scott, .spacing = 0.05F, .speed = 0.05F, .rates = {0.04F, 0.0572F}, .ratio = 0.35F, .stretch = 1.0F, .height = 0.002F
};

PRESET(simulation_reaction_parameters, rings) = {
    .model = simulation_reaction_model_fitzhugh_nagumo, .spacing = 0.25F, .speed = 0.2F, .rates = {0.1F, 0.004F}, .stretch = 1.0F, .height = 0.002F, .period = 1.25F
};

PRESET(simulation_reaction_parameters, spiral) = {.model = simulation_reaction_model_fitzhugh_nagumo, .spacing = 0.25F, .speed = 0.2F, .rates = {0.1F, 0.004F}, .stretch = 1.0F, .height = 0.002F};

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [PASS_ORDER]

[[gnu::nothrow]] MEANING("Largest cell side in meters that resolves the requested pattern spacing") double simulation_reaction_maximum_cell(const simulation_reaction_parameters* parameters);

[[gnu::nothrow]] MEANING("Divides a frame into steps short enough to be stable, so the same time gives the same pattern at any frame rate") size_t simulation_reaction_plan(
    const simulation_reaction_step* frame, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

// --- [SOLVER]

[[gnu::nothrow]] scheduling_status simulation_reaction_create(simulation_world* world,
    const simulation_domain* domain,
    float cell PARAMETER(
        parameter_unit_meter, 0.0F, __FLT_MAX__, "Side of a cell. Marks that rest take about nine to a spacing and pulses forty. A coarser grid is refused with the least spacing it holds"),
    const simulation_reaction_scene* scene,
    simulation_reaction* _Nullable* _Nonnull reaction,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Holds from the next frame the world solves. What has grown stays") scheduling_status simulation_reaction_edit(
    simulation_reaction* reaction, const simulation_reaction_scene* scene, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Fills a volume with a quantity of a frame, at the slot the volume already names. The frame keeps its texture") scheduling_status simulation_reaction_field_read(
    const simulation_reaction* reaction, const simulation_frame* frame, simulation_reaction_quantity quantity, field_picture* volume, void* _Nullable* _Nullable error);

[[gnu::nothrow]] void simulation_reaction_destroy(simulation_reaction* _Nullable reaction);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
