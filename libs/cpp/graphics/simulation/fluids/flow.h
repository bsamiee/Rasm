#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/effects/volumes/steam.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/fields.h"

#include "combustion.h"
#include "matter.h"
#include "mixture.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/textures.h"
#else
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/weather.h"
#include "graphics/simulation/world.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { simulation_most_sources = 1024, simulation_most_refinement = 8, simulation_most_steps = 256, simulation_most_parts = 255, simulation_air_steps = 32, simulation_block_side = 32 };

#ifndef __METAL_VERSION__
enum { simulation_fluid_picture_limit = 48 };
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) simulation_measure : uint32_t { simulation_measure_crossed, simulation_measure_uneven } simulation_measure;

enum { simulation_measure_count = simulation_measure_uneven + 1 };

typedef struct SUBJECT(motion) simulation_mouth {
    float rim PARAMETER(parameter_unit_meter,
        0.0F,
        __FLT_MAX__,
        "Width in from its outline over which the velocity rises from nothing to the one stated, as walls hold a stream back. Half the width of the mouth gives the parabola of a slow "
        "stream through a pipe, and 0 one velocity all across") USUAL(0.0F, 0.1F);
    float unsteadiness PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Deviation of the velocity over the one stated, in eddies the stream carries out. 0.05 for a pipe and 0.2 and more past a grille or a bend") USUAL(0.0F, 0.3F);
    float eddy PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Distance along the stream from one such eddy to the next. 0 for the width of the mouth") USUAL(0.0F, 0.5F);
    uint32_t seed SEED("Draw of the eddies");
} simulation_mouth;

typedef struct SUBJECT(motion) simulation_fluid_source {
    simulation_shape shape;
    simulation_matter matter MEANING("What the source gives");
    simulation_matter_rates rates MEANING("How quickly it gives each. A rate of 0 leaves that part of the matter as it is, so a heater warms smoke without thinning it");
    simulation_supply supply;
    packed_float3 velocity PARAMETER(parameter_unit_meter_per_second, -__FLT_MAX__, __FLT_MAX__, "Velocity that matter inside the source reaches");
    float push PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "How quickly the velocity reaches the source") USUAL(0.0F, 200.0F);
    packed_float3 force PARAMETER(parameter_unit_newton_per_cubic_meter, -__FLT_MAX__, __FLT_MAX__, "Force on what lies inside");
    float expansion PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "Volume the source adds per volume and second");
    packed_float2 active PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "When the source starts and ends") LANES("start", "end");
    simulation_mouth mouth MEANING("How the velocity differs over the shape and in time. All zeros push all of it alike");
    float fraction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of volume occupied by the second fluid at the source");
    float replacement PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "Rate at which the source takes the mixture to that share");
} simulation_fluid_source;

typedef struct SUBJECT(motion) simulation_fluid_parameters {
    packed_float3 gravity PARAMETER(parameter_unit_meter_per_second_squared, -__FLT_MAX__, __FLT_MAX__, "Acceleration of a free fall, 9.81 downward on the ground");
    float buoyancy PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "How strongly weight lifts hot matter and sinks laden matter. 1 for its true weight") USUAL(0.0F, 2.0F);
    packed_float3 wind PARAMETER(parameter_unit_meter_per_second, -__FLT_MAX__, __FLT_MAX__, "Velocity of the matter outside open sides");
    float drag PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "How quickly the fluid settles to the wind");
    simulation_matter_rates fading MEANING("How quickly heat, fuel, smoke and burned gas are lost, and smoke goes back to its own color");
    float viscosity PARAMETER(parameter_unit_square_meter_per_second, 0.0F, __FLT_MAX__, "Kinematic viscosity") USUAL(1e-6F, 1e-2F);
    float diffusivity PARAMETER(parameter_unit_square_meter_per_second, 0.0F, __FLT_MAX__, "Spread of heat, gas and smoke") USUAL(0.0F, 1e-3F);
    float confinement PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "Spin given back to vortices the grid blurs") USUAL(0.0F, 20.0F);
    float sharpness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the blur of each step that is measured and removed");
} simulation_fluid_parameters;

typedef struct simulation_fluid_numbers {
    simulation_fluid_parameters fluid;
    simulation_fuel fuel;
} simulation_fluid_numbers;

typedef struct simulation_air_column {
    packed_float4 steps
        MEANING("Velocity of the air outside along the axes of the scene, then how many kelvin it holds above the air at rest once brought down to the ground, at even steps up the box")
        [simulation_air_steps + 1];
    packed_float4 climb MEANING("Steps a meter along each axis climbs, then the step at the origin of the scene");
} simulation_air_column;

static_assert(sizeof(simulation_mouth) == 16U && sizeof(simulation_fluid_source) == 172U && alignof(simulation_fluid_source) == 4U);
static_assert(__builtin_offsetof(simulation_fluid_source, rates) == 84U && __builtin_offsetof(simulation_fluid_source, push) == 120U && __builtin_offsetof(simulation_fluid_source, active) == 140U);
static_assert(sizeof(simulation_fluid_parameters) == 68U && alignof(simulation_fluid_parameters) == 4U && __builtin_offsetof(simulation_fluid_parameters, viscosity) == 52U);
static_assert(sizeof(simulation_air_column) == 544U && alignof(simulation_air_column) == 4U && __builtin_offsetof(simulation_air_column, climb) == 528U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef enum __attribute__((enum_extensibility(closed))) simulation_solver : uint32_t {
    simulation_solver_automatic MEANING("The transform where no wall stands in the flow and all of it is about as heavy, multigrid elsewhere"),
    simulation_solver_multigrid MEANING("Cycles over ever coarser grids, for any walls and any mix of heavy and light matter"),
    simulation_solver_transform MEANING("Exact, for a box without walls. It moves hot and cold matter alike")
} simulation_solver;

typedef enum __attribute__((enum_extensibility(closed))) simulation_quantity : uint32_t {
    simulation_quantity_velocity MEANING("Three lanes in m/s, each on the lower face of a cell along its axis"),
    simulation_quantity_pressure MEANING("Pressure above that of the matter at rest, in Pa"),
    simulation_quantity_temperature MEANING("Temperature in K"),
    simulation_quantity_fuel MEANING("Mass share of the gas that can still burn"),
    simulation_quantity_smoke MEANING("Mass of smoke, dust or dye per volume, in kg/m3"),
    simulation_quantity_products MEANING("Mass share of the gas that has burned"),
    simulation_quantity_burning MEANING("Fuel burned per volume and second, in kg/(m3 s), in a flow whose fuel burns or that tracks it"),
    simulation_quantity_heat MEANING("Heat that burning gives, in W/m3, in a flow whose fuel burns or that tracks it"),
    simulation_quantity_color MEANING("Color of the smoke, in a flow that has dyed or tracked it"),
    simulation_quantity_age MEANING("Mean time since the smoke was given, in s, in a flow that has tracked it"),
    simulation_quantity_openness MEANING("Share of each cell no wall fills, in a flow that has held bodies"),
    simulation_quantity_vorticity MEANING("Twice the rate at which the flow turns about each axis, then its length, in 1/s, in a flow that tracks it"),
    simulation_quantity_divergence MEANING("Volume that leaves each volume in a second, in 1/s, in a flow that tracks it"),
    simulation_quantity_motion MEANING("Velocity at the middle of each cell, in m/s, in a flow that tracks it"),
    simulation_quantity_origin MEANING("Displacement in meters since the smoke was given or its history was renewed. Subtract it from the point to find the parcel origin"),
    simulation_quantity_alternate MEANING("The same displacement renewed half a period later. Tracking either keeps both"),
    simulation_quantity_mixture MEANING("Share of the second fluid, from zero to one"),
    simulation_quantity_skin MEANING("Signed distance in meters near the interface, positive in the second fluid")
} simulation_quantity;

enum { simulation_quantity_count = simulation_quantity_skin + 1 };

typedef enum __attribute__((enum_extensibility(closed))) simulation_scheme : uint32_t {
    simulation_scheme_projection MEANING("Move the velocity and project it once per step"),
    simulation_scheme_reflection MEANING("Reflect the velocity about its projection halfway through the step, then project again at the end to retain small eddies")
} simulation_scheme;

typedef struct SUBJECT(motion) simulation_resolution {
    float cell PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Side of a velocity cell. An axis shorter than one cell is flat");
    uint32_t refinement PARAMETER(parameter_unit_one, 1, simulation_most_refinement, "Cells of the matter along one velocity cell");
    float courant PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Most velocity cells the flow crosses in one step. The matter keeps pace at any number") USUAL(1.0F, 3.0F);
    uint32_t steps PARAMETER(parameter_unit_one, 1, simulation_most_steps, "Most steps one frame is divided into");
    uint32_t cycles PARAMETER(parameter_unit_one, 1, simulation_most_cycles, "Multigrid cycles that solve the pressure of one step") USUAL(1.0F, 4.0F);
    simulation_solver solver MEANING("Automatic takes the transform while no wall stands in the flow and all of it is about as heavy. The transform refuses a scene with walls, and moves hot and cold "
                                     "matter alike");
    simulation_scheme scheme;
    float sleep PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Relative heat, matter fraction or motion in cells per frame that keeps a block awake. Zero keeps the full box");
} simulation_resolution;

ROWS(shading_weather_level);
ROWS(simulation_fluid_source);

typedef struct SUBJECT(motion) simulation_fluid_scene {
    simulation_fluid_parameters fluid;
    simulation_fuel fuel MEANING("What burns where the matter holds fuel. At a rate of 0 the flow only carries it, and its weight still lifts or sinks what it fills");
    simulation_air air MEANING("What fills the box at rest, and stands outside its open sides");
    uint32_t tracked MEANING("Quantities kept though nothing in the scene asks for them, a bit for each. Color and age begin with the smoke as it then stands, white and new. What a flow has once "
                             "kept it carries on");
    uint32_t passing MEANING("1 where a texture named here is written again after the frame it served. Its frames are then solved once, and a time that needs them again is refused");
    simulation_fluid_source_rows sources MEANING("What feeds the flow, simulation_most_sources at most");
    simulation_body_rows bodies MEANING("What stands in the flow, simulation_most_bodies at most");
    simulation_fields follows MEANING("What the scene follows. A number of a source, a body, the fluid or its fuel can follow a picture, a stroke, a noise or a result of another solver from place to "
                                      "place and in time. Those of "
                                      "the air, the wind, the diffusivity, the sharpness and the weight of the fuel hold for the whole box, and follow time alone");
    shading_weather_level_rows levels
        MEANING("Air whose warmth and wind change with height, as a balloon or a forecast gives it, up against gravity. The flow starts in it, it comes in at open sides, and matter rises only while "
                "lighter than what stands at its height. Its wind adds to that of the fluid. Every temperature of the flow is then the one matter has once brought down to the ground, as a gas cools "
                "by 9.8 K for each kilometer it rises on Earth. No rows leave the air alike at every height");
    float elevation PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Height of the lowest point of the box over the first of those levels") USUAL(0.0F, 1000.0F);
    float renewal PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time between fresh origins of a parcel, staggered by half this time. 0 takes one second");
    effect_steam vapor MEANING("Condensation of moist gas marked by the smoke. Its latent heat gives lift while drops remain. Zero temperature leaves the gas dry");
    simulation_mixture mixture MEANING("Fluids that fill the box together");
} simulation_fluid_scene;

#pragma clang assume_nonnull end

#endif

typedef enum __attribute__((enum_extensibility(closed))) simulation_fluid_role : uint32_t {
    simulation_fluid_role_velocity MEANING("Velocity in m/s, each lane on the lower face of a cell along its axis. Every role down to the measures is kept from one frame to the next"),
    simulation_fluid_role_pressure MEANING("Pressure in its own scale, from which the next frame starts"),
    simulation_fluid_role_matter MEANING("Kelvin above the air, share of fuel, smoke in kg/m3 and share of burned gas"),
    simulation_fluid_role_air MEANING("Temperature in K that the heat of the matter is counted from, in one cell"),
    simulation_fluid_role_color MEANING("Color of the smoke times the smoke, which stands in the fourth lane, where a source dyes or the scene tracks it"),
    simulation_fluid_role_age MEANING("Age of the smoke in seconds times the smoke, which stands in the second lane, where the scene tracks it"),
    simulation_fluid_role_faces MEANING("Open share of the lower faces of a cell, then of the cell, where bodies stand"),
    simulation_fluid_role_walls MEANING("Velocity of what stands on those faces, then how strongly a screen resists, where bodies stand"),
    simulation_fluid_role_burning MEANING("Share each cell grew by, and the fuel that burned in kg/(m3 s), where a fuel burns or the scene tracks it or its heat"),
    simulation_fluid_role_motion MEANING("Velocity at the middle of each cell, then the volume that leaves it in a second, where the scene tracks either"),
    simulation_fluid_role_picture MEANING("The same velocity as a picture, its first row at the top of the box, where that flow is one cell deep"),
    simulation_fluid_role_vorticity MEANING("Twice the rate at which the flow turns about each axis, then its length, where the scene tracks it"),
    simulation_fluid_role_origin MEANING("Displacement times smoke in the first three lanes, smoke in the fourth"),
    simulation_fluid_role_alternate MEANING("Displacement renewed half a period later, weighted in the same way"),
    simulation_fluid_role_mixture MEANING("Volume fraction of the second fluid and signed distance near the interface"),
    simulation_fluid_role_measures
    MEANING("A float for each simulation_measure, for a host that asks: most cells crossed in a second, infinite where the flow grew without bound, and how far from alike "
            "the matter weighs. With sleeping enabled one uint32_t follows per block, x fastest, nonzero for a block to keep awake"),
    simulation_fluid_role_pictures MEANING("The first of the pictures and volumes that fields read, one role each")
} simulation_fluid_role;

typedef struct simulation_fluid_blend {
    simulation_domain domain;
    uint32_t cells[3];
    uint32_t refinement;
    simulation_fluid_role role;
    float interval MEANING("Seconds between the two states");
    float share MEANING("Share of the interval already passed");
    float rate MEANING("Seconds of the flow in a second of the shot");
    float rebased MEANING("Temperature of the earlier air above the later one, in K");
    float pressure MEANING("Earlier pressure scale over the later one");
} simulation_fluid_blend;

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef enum __attribute__((enum_extensibility(closed))) simulation_blend_role : uint32_t {
    simulation_blend_role_result,
    simulation_blend_role_picture,
    simulation_blend_role_before,
    simulation_blend_role_after,
    simulation_blend_role_forward,
    simulation_blend_role_backward,
    simulation_blend_role_earlier_faces,
    simulation_blend_role_later_faces
} simulation_blend_role;

typedef struct simulation_play_key {
    double shot MEANING("Seconds in the shot, in increasing order");
    double run MEANING("Seconds in the flow. Decreasing values reverse the motion");
} simulation_play_key;

ROWS(simulation_play_key);

typedef struct simulation_play {
    simulation_play_key_rows keys MEANING("Straight spans between keys, holding at either end. No keys play the flow at its own speed");
    uint32_t loop MEANING("Repeat the span from first key to last");
} simulation_play;

typedef struct simulation_play_time {
    double time;
    double rate;
} simulation_play_time;

typedef struct simulation_fluid_step {
    const simulation_fluid_scene* scene;
    simulation_domain domain;
    uint32_t cells PARAMETER(parameter_unit_one, 1, simulation_most_side, "Velocity cells along each axis, as simulation_domain_cells_read gives them. 1 on an axis the flow does not run along")[3];
    uint32_t refinement PARAMETER(parameter_unit_one, 1, simulation_most_refinement, "Cells of the matter along one velocity cell");
    uint32_t steps PARAMETER(parameter_unit_one, 1, simulation_most_steps, "Steps the frame is divided into. A step is sharp while the flow crosses one to three velocity cells in it") USUAL(1, 8);
    uint32_t parts PARAMETER(
        parameter_unit_one, 1, simulation_most_parts, "Parts each step carries the matter in, so none crosses more than one of its own cells at once. An even number takes one more") USUAL(1, 9);
    uint32_t cycles PARAMETER(parameter_unit_one, 1, simulation_most_cycles, "Multigrid cycles that solve the pressure of one step") USUAL(1, 4);
    uint32_t even
        MEANING("1 solves the pressure exactly by a transform, which moves hot and cold matter alike and takes no walls. It suits ink, dye and thin smoke. 0 takes multigrid, for every scene");
    simulation_scheme scheme;
    double time PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time at which the frame starts");
    double interval PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time it covers. 0 starts the flow, at rest and empty");
    float sleep PARAMETER(parameter_unit_one, 0.0F, 1.0F, "As on the resolution. A transform always solves the whole box");
    const uint32_t* _Nullable awake MEANING("One word per block from the measures of the frame before, x fastest. A missing reading after the first step wakes the whole box");
} simulation_fluid_step;

static_assert(sizeof(simulation_fluid_step) == 128U && __builtin_offsetof(simulation_fluid_step, cells) == 56U && __builtin_offsetof(simulation_fluid_step, time) == 96U);

typedef struct REFERENCE simulation_fluid simulation_fluid;

#pragma clang assume_nonnull end

#else

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant simulation_air_column simulation_air_still{};

// --- [TYPES] ---------------------------------------------------------------------------

struct Flow {
    Grid grid;
    metal::texture3d<float> velocity;
    metal::texture3d<float> faces;
    const constant simulation_air_column* column;

    auto outside(const float3 place) const -> float4;

    auto component(const float3 place, const uint axis) const -> float {
        const float3 offset = place + 0.5F * float3(axis_unit(axis));
        const float before_wall = grid.joined[axis] || grid.open_above[axis] ? 1.0F : metal::saturate(float(grid.cells[axis]) - place[axis]);
        const float held = before_wall * velocity.sample(tile_linear, grid.coordinate(offset))[axis];
        const float within = grid.enclosed(place);
        return within < 1.0F ? metal::mix(outside(place)[axis], held, within) : held;
    }

    auto operator()(const float3 place) const -> float3 {
        return along_axes([&](const uint axis) { return component(place, axis); });
    }

    auto changes(const float3 place) const -> metal::float3x3 {
        const auto along = [&](const uint axis) {
            const float3 step = float3(axis_unit(axis));
            return ((*this)(place + step) - (*this)(place - step)) / (2.0F * grid.spacing[axis]);
        };
        return metal::float3x3(along(0U), along(1U), along(2U));
    }

    auto spin(const float3 place) const -> float3 {
        const metal::float3x3 change = changes(place);
        return {change[1].z - change[2].y, change[2].x - change[0].z, change[0].y - change[1].x};
    }

    auto strain(const float3 place) const -> float {
        const metal::float3x3 change = changes(place);
        const metal::float3x3 turned = metal::transpose(change);
        return metal::sqrt(0.5F * (metal::length_squared(change[0] + turned[0]) + metal::length_squared(change[1] + turned[1]) + metal::length_squared(change[2] + turned[2])));
    }

    auto open(const float3 place) const -> float { return metal::is_null_texture(faces) ? 1.0F : faces.sample(tile_linear, grid.coordinate(place)).w; }

    auto departed(const float3 place, const float interval) const -> float3 {
        const auto moved = [&](const float3 at, const float span) { return place - span * (*this)(at) / grid.spacing; };
        const float3 middle = moved(place, 0.5F * interval);
        const float3 origin = moved(middle, interval);
        return metal::mix(place, origin, metal::min(open(middle), open(origin)));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto aloft(const constant simulation_air_column& column, const float3 point) -> float4 {
    const float4 climb(column.climb);
    const float step = metal::clamp(metal::dot(climb.xyz, point) + climb.w, 0.0F, float(simulation_air_steps));
    const uint below = metal::min(uint(step), uint(simulation_air_steps) - 1U);
    return metal::mix(float4(column.steps[below]), float4(column.steps[below + 1U]), step - float(below));
}

inline auto Flow::outside(const float3 place) const -> float4 { return aloft(*column, grid.point(place)); }

#endif

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PASS_ORDER]

[[gnu::nothrow]] MEANING("One frame from the state before it to a fresh one, divided as the record says, by which the same scene gives the same bytes") size_t simulation_fluid_plan(
    const simulation_fluid_step* step, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Counts the pictures and volumes the fields of a frame read, each once, 0 for a frame the plan refuses, and names the first of them. Each takes the role as far past "
                         "simulation_fluid_role_pictures as its place") size_t
simulation_fluid_pictures_read(const simulation_fluid_step* step, field_picture_slot* _Nullable slots, size_t count);

[[gnu::nothrow]] MEANING("Fills a volume with how the end of a frame states a quantity, all but its texture and slot, and answers the role of that texture") simulation_fluid_role
simulation_fluid_field_place(const simulation_fluid_step* step, simulation_quantity quantity, field_picture* volume);

// --- [PLAYBACK]

[[gnu::nothrow]] MEANING("Time and local speed of the flow at a second of the shot") simulation_play_time simulation_play_at(const simulation_play* play, double shot);

[[gnu::nothrow]]
MEANING("Carry a volume from either end of the interval along the velocity of that end. Forward and backward take staggered velocity, before and after take the quantity to carry") RECORD(
    simulation_blend_role) size_t
    simulation_fluid_blend_plan(const simulation_fluid_blend* blend, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("A frame of this flow alone at the requested time between two held frames. Neither the stored states nor the clock advance") scheduling_status simulation_fluid_play(
    const simulation_fluid* fluid,
    const simulation_frame* before,
    const simulation_frame* after,
    const simulation_play* play,
    double shot,
    simulation_frame* _Nullable* _Nonnull frame,
    void* _Nullable* _Nullable error);

// --- [SOLVER]

[[gnu::nothrow]] scheduling_status simulation_fluid_create(simulation_world* world,
    const simulation_domain* domain,
    const simulation_resolution* resolution,
    const simulation_fluid_scene* scene,
    simulation_fluid* _Nullable* _Nonnull fluid,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Holds from the next frame the world solves. Earlier ones keep the scenes they ran with") scheduling_status simulation_fluid_edit(
    simulation_fluid* fluid, const simulation_fluid_scene* scene, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Fills a volume with a quantity of a frame, at the slot the volume already names. The frame keeps its texture") scheduling_status simulation_fluid_field_read(
    const simulation_fluid* fluid, const simulation_frame* frame, simulation_quantity quantity, field_picture* volume, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Gives the motion of a flow one cell deep as a picture, its first row at the top of the box, and how a reader takes it. The frame keeps the texture") scheduling_status
simulation_fluid_motion_read(
    const simulation_fluid* fluid, const simulation_frame* frame, shading_motion_field* motion, METAL_OBJECT(MTLTexture) _Nullable* _Nonnull picture, void* _Nullable* _Nullable error);

[[gnu::nothrow]] void simulation_fluid_destroy(simulation_fluid* _Nullable fluid);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
