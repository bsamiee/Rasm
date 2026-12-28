#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/numerics/iteration.h"
#else
#include <stddef.h>

#include "combustion.h"
#include "graphics/simulation/library.h"
#include "graphics/simulation/potentials/poisson.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { fluid_most_sources = 1024, fluid_most_obstacles = 1024, fluid_most_refinement = 8, simulation_most_steps = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct fluid_obstacle {
    simulation_shape shape;
    packed_float3 velocity PARAMETER("m/s", -__FLT_MAX__, __FLT_MAX__, "Travel of the body");
    packed_float3 spin PARAMETER("rad/s", -__FLT_MAX__, __FLT_MAX__, "Turning rate about its center");
} fluid_obstacle;

typedef struct fluid_source {
    simulation_shape shape;
    packed_float4 quantity MEANING("Each carried quantity that matter inside the source reaches");
    packed_float3 velocity PARAMETER("m/s", -__FLT_MAX__, __FLT_MAX__, "Velocity that matter inside the source reaches");
    float rate PARAMETER("1/s", 0.0F, __FLT_MAX__, "How quickly quantities reach the source") USUAL(1.0F, 200.0F);
    float push PARAMETER("1/s", 0.0F, __FLT_MAX__, "How quickly the velocity reaches the source") USUAL(0.0F, 200.0F);
    float expansion PARAMETER("1/s", 0.0F, __FLT_MAX__, "Volume the source adds per volume and second");
    packed_float2 active PARAMETER("s", 0.0F, __FLT_MAX__, "When the source starts and ends");
    float variation PARAMETER("1", 0.0F, 1.0F, "Share of the source that comes and goes in patches");
    float patch PARAMETER("m", 0.0F, __FLT_MAX__, "Size of a patch");
    float patch_life PARAMETER("s", 0.0F, __FLT_MAX__, "Time one patch lasts");
    uint32_t seed MEANING("Draw of the patches");
} fluid_source;

typedef struct fluid_parameters {
    packed_float4 lift PARAMETER("m/s2", -__FLT_MAX__, __FLT_MAX__, "Upward acceleration for one unit of each carried quantity");
    packed_float4 decay PARAMETER("1/s", 0.0F, __FLT_MAX__, "Rate at which each carried quantity fades");
    packed_float3 up MEANING("Direction against gravity, unit length");
    packed_float3 wind PARAMETER("m/s", -__FLT_MAX__, __FLT_MAX__, "Velocity of the matter outside open sides");
    float density PARAMETER("kg/m3", 0.0F, __FLT_MAX__, "Mass of the fluid at rest, which scales outside forces") USUAL(1.0F, 1000.0F);
    float viscosity PARAMETER("m2/s", 0.0F, __FLT_MAX__, "Kinematic viscosity") USUAL(1e-6F, 1e-2F);
    float diffusivity PARAMETER("m2/s", 0.0F, __FLT_MAX__, "Spread of the carried quantities") USUAL(0.0F, 1e-3F);
    float drag PARAMETER("1/s", 0.0F, __FLT_MAX__, "How quickly the fluid settles to the wind");
    float confinement PARAMETER("1/s", 0.0F, __FLT_MAX__, "Spin given back to vortices the grid blurs") USUAL(0.0F, 20.0F);
    float turbulence PARAMETER("m/s2", 0.0F, __FLT_MAX__, "Strength of eddies stirred into the fluid");
    float eddy PARAMETER("m", 0.0F, __FLT_MAX__, "Size of those eddies");
    float eddy_life PARAMETER("s", 0.0F, __FLT_MAX__, "Time one eddy lasts");
    float sharpness PARAMETER("1", 0.0F, 1.0F, "Share of the blur of each step that is measured and removed");
    uint32_t seed MEANING("Draw of the eddies");
} fluid_parameters;

typedef struct fluid_step {
    simulation_domain domain;
    fluid_parameters fluid;
    float time;
    float interval;
    uint32_t sources PARAMETER("1", 0, fluid_most_sources, "Sources bound beside the step");
    uint32_t obstacles PARAMETER("1", 0, fluid_most_obstacles, "Obstacles bound beside the step");
} fluid_step;

static_assert(sizeof(fluid_obstacle) == 80U && alignof(fluid_obstacle) == 8U);
static_assert(sizeof(fluid_source) == 120U && alignof(fluid_source) == 8U && __builtin_offsetof(fluid_source, rate) == 84U);
static_assert(sizeof(fluid_parameters) == 96U && alignof(fluid_parameters) == 4U && __builtin_offsetof(fluid_parameters, density) == 56U);
static_assert(sizeof(fluid_step) == 148U && alignof(fluid_step) == 4U && __builtin_offsetof(fluid_step, time) == 132U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef enum simulation_solver : uint32_t { simulation_solver_automatic, simulation_solver_multigrid, simulation_solver_transform } simulation_solver;

typedef enum simulation_field : uint32_t { simulation_field_velocity, simulation_field_pressure, simulation_field_quantity, simulation_field_reaction, simulation_field_openness } simulation_field;

typedef struct simulation_fluid simulation_fluid;

typedef struct simulation_resolution {
    float cell PARAMETER("m", 0.0F, __FLT_MAX__, "Side of a velocity cell. An axis shorter than one cell is flat");
    uint32_t refinement PARAMETER("1", 1, fluid_most_refinement, "Cells of the carried quantities along one velocity cell");
    float frame PARAMETER("s", 0.0F, __FLT_MAX__, "Time between two states a caller can ask for");
    float courant PARAMETER("1", 0.1F, 10.0F, "Most cells matter crosses in one step") USUAL(1.0F, 3.0F);
    uint32_t steps PARAMETER("1", 1, simulation_most_steps, "Most steps one frame is divided into");
    uint32_t cycles PARAMETER("1", 1, simulation_most_cycles, "Multigrid cycles that solve the pressure of one step") USUAL(1.0F, 4.0F);
    simulation_solver solver MEANING("Automatic takes the transform where nothing stands in the flow. The transform refuses a scene with obstacles");
    uint32_t reserved;
    uint64_t history MEANING("Bytes kept for states along the way, which make earlier times quick to reach");
} simulation_resolution;

typedef struct simulation_air {
    float temperature PARAMETER("K", 1.0F, 1000.0F, "Temperature of the air");
    float density PARAMETER("kg/m3", 0.0F, 100.0F, "Density of the air");
    float oxygen PARAMETER("1", 0.0F, 1.0F, "Mass share of oxygen in the air");
} simulation_air;

typedef struct simulation_scene {
    fluid_parameters fluid;
    simulation_air air;
    uint32_t reserved;
    const fluid_source* _Nullable sources MEANING("What feeds the flow. The field of a stored shape holds the address of its texture object");
    size_t source_count PARAMETER("1", 0, fluid_most_sources, "Sources given");
    const fluid_obstacle* _Nullable obstacles MEANING("What stands in the flow, with fields as in sources");
    size_t obstacle_count PARAMETER("1", 0, fluid_most_obstacles, "Obstacles given");
    const combustion_fuel* _Nullable fuel MEANING("What burns where the carried quantities hold fuel, null for a flow that only carries");
    void* _Nullable force MEANING("Volume texture of force in N/m3 over the domain");
} simulation_scene;

#pragma clang assume_nonnull end

#else

struct Flow {
    Grid grid;
    Grid_field velocity;
    Grid_field faces;
    float3 wind;

    auto component(const float3 place, const uint axis) const -> float {
        const float3 offset = place + 0.5F * float3(axis_unit(axis));
        const float before_wall = grid.joined[axis] || grid.open_above[axis] ? 1.0F : metal::saturate(float(grid.cells[axis]) - place[axis]);
        return metal::mix(wind[axis], before_wall * velocity.sample(grid_linear, grid.coordinate(offset))[axis], grid.enclosed(place));
    }

    auto operator()(const float3 place) const -> float3 {
        return along_axes([&](const uint axis) { return component(place, axis); });
    }

    auto open(const float3 place) const -> float { return metal::is_null_texture(faces) ? 1.0F : faces.sample(grid_linear, grid.coordinate(place)).w; }

    auto departed(const float3 place, const float interval) const -> float3 {
        const auto moved = [&](const float3 at, const float span) { return place - span * (*this)(at) / grid.spacing; };
        const float3 middle = moved(place, 0.5F * interval);
        const float3 origin = moved(middle, interval);
        return metal::mix(place, origin, metal::min(open(middle), open(origin)));
    }
};

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

[[gnu::nothrow]] simulation_status simulation_fluid_create(simulation_library* library,
    const simulation_domain* domain,
    const simulation_resolution* resolution,
    const simulation_scene* scene,
    simulation_fluid* _Nullable* _Nonnull fluid,
    const simulation_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Holds from the time the fluid stands at. Earlier times keep the scenes they ran with") simulation_status
    simulation_fluid_change(simulation_fluid* fluid, const simulation_scene* scene, const simulation_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Reaches the frame nearest to a time, earlier or later") simulation_status
    simulation_fluid_advance(simulation_fluid* fluid, double time, const simulation_error* _Nullable* _Nullable error);

[[gnu::nothrow]] double simulation_fluid_time_read(const simulation_fluid* fluid);

[[gnu::nothrow]] MEANING("Volume texture that holds until the next call on the fluid, null before the first state and for openness where nothing stands") void* _Nullable simulation_fluid_field_read(
    const simulation_fluid* fluid, simulation_field field);

[[gnu::nothrow]] void simulation_fluid_destroy(simulation_fluid* _Nullable fluid);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#else

template <typename Read>
[[gnu::always_inline]] static inline auto limited(const Grid grid, const float3 place, const Read read) {

    struct Range {
        decltype(read(int3(0))) low;
        decltype(read(int3(0))) high;

        auto clamped(const decltype(read(int3(0))) value) const -> decltype(read(int3(0))) { return metal::clamp(value, low, high); }
    };

    const int3 first = int3(metal::floor(place - 0.5F));
    return fold(Steps<8U>(grid.cells.z > 1 ? 8U : 4U), Range{decltype(read(int3(0)))(INFINITY), decltype(read(int3(0)))(-INFINITY)}, [&](const uint corner, const Range held) {
        const decltype(read(int3(0))) value = read(metal::clamp(grid.wrapped(first + int3(cell_of(corner, uint3(2U)))), 0, grid.cells - 1));
        return Range{metal::min(held.low, value), metal::max(held.high, value)};
    });
}

[[gnu::always_inline]] static inline auto active_time(const fluid_source source, const float time, const float interval) -> float {
    return metal::max(metal::min(source.active.y - time, interval) - metal::max(source.active.x - time, 0.0F), 0.0F);
}

[[gnu::always_inline]] static inline auto supplied(const fluid_source source, const float3 point, const float width, const float time, const float active) -> float {
    const float share = active > 0.0F ? occupied(source.shape, point, width) : 0.0F;
    const auto patchy = [&] { return metal::saturate(1.0F - source.variation * (0.5F - gradient_noise(float4(point / source.patch, time / source.patch_life), source.seed))); };
    return share > 0.0F && source.variation > 0.0F ? share * patchy() : share;
}

#endif
