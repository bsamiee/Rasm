#pragma once

#include "combustion.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/followed_rows.h"
#include "matter.h"
#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/motion.h"
#include "graphics/simulation/world.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { simulation_most_sources = 1024, simulation_most_refinement = 8, simulation_most_steps = 256, simulation_most_parts = 255 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) simulation_measure : uint32_t { simulation_measure_crossed, simulation_measure_uneven } simulation_measure;

enum { simulation_measure_count = simulation_measure_uneven + 1 };

typedef struct simulation_balance {
    uint32_t swelled MEANING("Sum over the open cells of a sealed box of the share each grows by, in whole numbers, so any order of adding gives the same")[2];
    uint32_t cells MEANING("Open cells counted");
    uint32_t reserved;
} simulation_balance;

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
} simulation_fluid_source;

typedef struct simulation_fluid_feed {
    simulation_fluid_source source;
    float active MEANING("Seconds of the step in which the source gives");
    uint32_t slot MEANING("Place among the parts of the pass, counted from 1. 0 for a source that states no total");
} simulation_fluid_feed;

typedef struct simulation_fluid_part {
    uint32_t within MEANING("Sum over the open cells of the share of each that lies in a shape, in whole numbers, so any order of adding gives the same")[2];
} simulation_fluid_part;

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

typedef struct simulation_fluid_frame {
    simulation_domain domain;
    simulation_fluid_numbers numbers;
    simulation_air air;
    float time MEANING("Time fields are read at");
    float interval;
    float rebased MEANING("Kelvin the stored heat gains, where the air changed since the step before of the same frame");
    uint32_t sources MEANING("Sources bound beside the record");
    uint32_t even MEANING("1 where pressure moves hot and cold matter alike, as the transform solves it. The weight that lifts and sinks stays true");
    uint32_t sealed MEANING("1 where no side of the box lets matter out");
    uint32_t parts MEANING("Parts the step carries matter in, so none crosses more than one of its cells at once");
    uint32_t part MEANING("Part this pass carries, counted from 0");
    uint32_t turn MEANING("Number of the step, which spreads what half floats round off evenly in time");
} simulation_fluid_frame;

static_assert(sizeof(simulation_fluid_source) == 148U && alignof(simulation_fluid_source) == 4U && sizeof(simulation_fluid_feed) == 156U);
static_assert(__builtin_offsetof(simulation_fluid_source, rates) == 84U && __builtin_offsetof(simulation_fluid_source, push) == 120U && __builtin_offsetof(simulation_fluid_source, active) == 140U);
static_assert(sizeof(simulation_fluid_parameters) == 68U && alignof(simulation_fluid_parameters) == 4U && __builtin_offsetof(simulation_fluid_parameters, viscosity) == 52U);
static_assert(sizeof(simulation_fluid_frame) == 216U && alignof(simulation_fluid_frame) == 4U && __builtin_offsetof(simulation_fluid_frame, time) == 180U);
static_assert(sizeof(simulation_balance) == 16U && alignof(simulation_balance) == 4U && sizeof(simulation_fluid_part) == 8U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef enum __attribute__((enum_extensibility(closed))) simulation_solver : uint32_t { simulation_solver_automatic, simulation_solver_multigrid, simulation_solver_transform } simulation_solver;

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
    simulation_quantity_motion MEANING("Velocity at the middle of each cell, in m/s, in a flow that tracks it. simulation_fluid_motion_read gives it as a picture where the flow is one cell deep")
} simulation_quantity;

enum { simulation_quantity_count = simulation_quantity_motion + 1 };

typedef struct simulation_fluid simulation_fluid;

typedef struct SUBJECT(motion) simulation_resolution {
    float cell PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Side of a velocity cell. An axis shorter than one cell is flat");
    uint32_t refinement PARAMETER(parameter_unit_one, 1, simulation_most_refinement, "Cells of the matter along one velocity cell");
    float courant PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Most velocity cells the flow crosses in one step. The matter keeps pace at any number") USUAL(1.0F, 3.0F);
    uint32_t steps PARAMETER(parameter_unit_one, 1, simulation_most_steps, "Most steps one frame is divided into");
    uint32_t cycles PARAMETER(parameter_unit_one, 1, simulation_most_cycles, "Multigrid cycles that solve the pressure of one step") USUAL(1.0F, 4.0F);
    simulation_solver solver MEANING("Automatic takes the transform while no wall stands in the flow and all of it is about as heavy. The transform refuses a scene with walls, and moves hot and cold "
                                     "matter alike");
} simulation_resolution;

ROWS(simulation_fluid_source);

ROWS(simulation_body);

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
} simulation_fluid_scene;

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
    simulation_fluid_role_measures
    MEANING("A float for each simulation_measure, for a host that asks: most cells crossed in a second, infinite where the flow grew without bound, and how far from alike "
            "the matter weighs"),
    simulation_fluid_role_pictures MEANING("The first of the pictures and volumes that fields read, one role each")
} simulation_fluid_role;

enum { simulation_fluid_picture_limit = 48 };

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
    double time PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time at which the frame starts");
    double interval PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time it covers. 0 starts the flow, at rest and empty");
} simulation_fluid_step;

static_assert(sizeof(simulation_fluid_step) == 104U && __builtin_offsetof(simulation_fluid_step, cells) == 56U && __builtin_offsetof(simulation_fluid_step, time) == 88U);

#pragma clang assume_nonnull end

#else

struct Flow {
    Grid grid;
    metal::texture3d<float> velocity;
    metal::texture3d<float> faces;
    float3 wind;

    auto component(const float3 place, const uint axis) const -> float {
        const float3 offset = place + 0.5F * float3(axis_unit(axis));
        const float before_wall = grid.joined[axis] || grid.open_above[axis] ? 1.0F : metal::saturate(float(grid.cells[axis]) - place[axis]);
        return metal::mix(wind[axis], before_wall * velocity.sample(grid_linear, grid.coordinate(offset))[axis], grid.enclosed(place));
    }

    auto operator()(const float3 place) const -> float3 {
        return along_axes([&](const uint axis) { return component(place, axis); });
    }

    auto change(const float3 place, const uint axis) const -> float3 {
        const float3 along = float3(axis_unit(axis));
        return ((*this)(place + along) - (*this)(place - along)) / (2.0F * grid.spacing[axis]);
    }

    auto spin(const float3 place) const -> float3 {
        const float3 x = change(place, 0U);
        const float3 y = change(place, 1U);
        const float3 z = change(place, 2U);
        return {y.z - z.y, z.x - x.z, x.y - y.x};
    }

    auto strain(const float3 place) const -> float {
        const float3 x = change(place, 0U);
        const float3 y = change(place, 1U);
        const float3 z = change(place, 2U);
        const float3 stretched(x.x, y.y, z.z);
        const float3 sheared(x.y + y.x, y.z + z.y, z.x + x.z);
        return metal::sqrt(2.0F * metal::length_squared(stretched) + metal::length_squared(sheared));
    }

    auto open(const float3 place) const -> float { return metal::is_null_texture(faces) ? 1.0F : faces.sample(grid_linear, grid.coordinate(place)).w; }

    auto departed(const float3 place, const float interval) const -> float3 {
        const auto moved = [&](const float3 at, const float span) { return place - span * (*this)(at) / grid.spacing; };
        const float3 middle = moved(place, 0.5F * interval);
        const float3 origin = moved(middle, interval);
        return metal::mix(place, origin, metal::min(open(middle), open(origin)));
    }
};

struct Heaviness {
    Grid grid;
    metal::texture3d<float, metal::access::read> loads;
    bool even;

    auto surplus(const int3 cell) const -> float { return loads.read(uint3(cell)).r; }

    auto surplus(const int3 cell, const uint axis) const -> float {
        const int3 before = grid.around(cell - axis_unit(axis));
        const float own = surplus(cell);
        return grid.holds(before) ? 0.5F * (own + surplus(before)) : own;
    }

    auto yielding(const float surplus) const -> float { return even ? 1.0F : 1.0F / (1.0F + surplus); }
};

static inline auto gas_of(const simulation_fluid_frame step) -> Gas { return {step.air, simulation_fuel_lightness(step.numbers.fuel)}; }

struct Fed {
    simulation_fluid_feed feed;
    float within MEANING("Share of the place that lies in the shape, at least a cell wide");
    float share MEANING("The same at the true size of the shape");
};

struct Moment {
    simulation_fluid_frame record;
    Flow flow;

    template <typename Texture>
    [[gnu::always_inline]] static auto of(constant simulation_fluid_frame& step, const Texture cells, const metal::texture3d<float> velocity, const metal::texture3d<float> faces) -> Moment {
        return {step, {Grid::of(step.domain, cells), velocity, faces, float3(step.numbers.fluid.wind)}};
    }

    auto heaviness(const metal::texture3d<float, metal::access::read> loads) const -> Heaviness { return {flow.grid, loads, record.even != 0U}; }

    auto lift(const simulation_fluid_parameters fluid, const Heaviness heaviness, const float surplus) const -> float3 {
        return fluid.buoyancy * surplus * heaviness.yielding(surplus) * float3(fluid.gravity);
    }
};

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [PASS_ORDER]

[[gnu::nothrow]] MEANING("One frame from the state before it to a fresh one, divided as the record says, by which the same scene gives the same bytes") size_t simulation_fluid_plan(
    const simulation_fluid_step* step, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Counts the pictures and volumes the fields of a frame read, each once, 0 for a frame the plan refuses, and names the first of them. Each takes the role as far past "
                         "simulation_fluid_role_pictures as its place") size_t
simulation_fluid_pictures_read(const simulation_fluid_step* step, field_picture_slot* _Nullable slots, size_t count);

[[gnu::nothrow]] MEANING("Fills a volume with how the end of a frame states a quantity, all but its texture and slot, and answers the role of that texture") simulation_fluid_role
simulation_fluid_field_place(const simulation_fluid_step* step, simulation_quantity quantity, field_picture* volume);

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
    const simulation_fluid* fluid, const simulation_frame* frame, motion_field* motion, METAL_OBJECT(MTLTexture) _Nullable* _Nonnull picture, void* _Nullable* _Nullable error);

[[gnu::nothrow]] void simulation_fluid_destroy(simulation_fluid* _Nullable fluid);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#else

[[gnu::always_inline]] static inline auto feed_at(const device uchar* const row, const Grid grid, const float3 point, const Field_site at, const bool followed) -> Fed {
    const float width = grid.narrowest();
    const simulation_fluid_feed stated = row_record<simulation_fluid_feed>(row);
    const simulation_shape box = resolved_shape(with<&simulation_shape::field>(stated.source.shape, 0U), grid);
    const auto given = [&]() __attribute__((always_inline)) {
        const auto [feed, shaped] = followed ? row_followed(row, stated, stated.source.shape, at) : Followed_row<simulation_fluid_feed>{stated, float4(1.0F)};
        const simulation_shape shape = feed.source.shape;
        const simulation_shape held = resolved_shape(shape, grid);
        const float within = occupied(held, point, width, shaped);
        return Fed{feed, within, shape.field == 0U ? within * safe_div(shape_content(shape, grid, 0.0F), shape_content(held, grid, width)) : within};
    };
    return occupied(box, point, width) > 0.0F ? given() : Fed{stated, 0.0F, 0.0F};
}

[[gnu::always_inline]] static inline auto numbers_at(constant simulation_fluid_frame& step, const device uchar* const rows, const Grid grid, const float3 point, const bool followed)
    -> simulation_fluid_numbers {
    const simulation_fluid_numbers stated = step.numbers;
    return followed ? row_followed(rows, stated, domain_shape(step.domain), cell_site(grid, point, step.time, step.interval)).record : stated;
}

template <typename State, typename Give>
[[gnu::always_inline]] static inline auto fold_feeds(
    constant simulation_fluid_frame& step, const device uchar* const rows, const Grid grid, const float3 point, const bool followed, const State start, const Give give) -> State {
    const Field_site at = cell_site(grid, point, step.time, step.interval);
    return fold_chain<simulation_most_sources>(next_record(rows), step.sources, start, [&](const device uchar* const row, const State held) __attribute__((always_inline)) {
        const Fed fed = feed_at(row, grid, point, at, followed);
        return fed.within > 0.0F ? give(fed, held) : held;
    });
}

#endif
