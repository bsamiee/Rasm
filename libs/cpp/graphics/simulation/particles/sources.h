#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"
#include "state.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { simulation_source_side = 32, simulation_source_cells = simulation_source_side * simulation_source_side * simulation_source_side };

#define SIMULATION_PARTICLE_SOURCES(APPLY) APPLY(shape)

#define SIMULATION_PARTICLE_ORIGIN(name) simulation_particle_origin_##name,

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) simulation_particle_origin : uint32_t {
    simulation_particle_origin_none,
    SIMULATION_PARTICLE_SOURCES(SIMULATION_PARTICLE_ORIGIN)
} simulation_particle_origin;

#undef SIMULATION_PARTICLE_ORIGIN

typedef struct simulation_particle_emission {
    float rate PARAMETER(parameter_unit_per_second, 0.0F, INFINITY, "Births a second") USUAL(1.0F, 100000.0F);
    uint32_t burst MEANING("Births at once as it starts, and at the start of each pulse");
    float start PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time at which it starts");
    float length PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time it goes on, infinite for no end");
    float on PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Length of a pulse, 0 for no pulses") USUAL(0.05F, 5.0F);
    float off PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Pause after each pulse") USUAL(0.05F, 5.0F);
    uint32_t most MEANING("Births it ever gives, 0 for no end");
} simulation_particle_emission;

typedef struct simulation_particle_birth {
    float life PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Median life, infinite for particles that something else ends") USUAL(0.1F, 20.0F);
    float life_spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings within which two lives of three lie") USUAL(0.0F, 1.0F);
    float radius PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Median radius") USUAL(1e-6F, 1e-2F);
    float radius_spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings within which two radii of three lie") USUAL(0.0F, 1.5F);
    packed_float3 velocity PARAMETER(parameter_unit_meter_per_second, -INFINITY, INFINITY, "Velocity they all share");
    float scatter PARAMETER(parameter_unit_meter_per_second, 0.0F, INFINITY, "Spread of the velocity along every axis") USUAL(0.0F, 5.0F);
    packed_float3 direction MEANING("Direction of the speed below. All zeros for straight out of the source");
    float speed PARAMETER(parameter_unit_meter_per_second, 0.0F, INFINITY, "Median speed along that direction") USUAL(0.0F, 50.0F);
    float speed_spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings within which two speeds of three lie") USUAL(0.0F, 1.0F);
    float cone PARAMETER(parameter_unit_radian, 0.0F, 3.14159265F, "Angle around the direction they fill evenly, half a turn for every direction") USUAL(0.0F, 1.0F);
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 6000.0F, "Temperature") USUAL(250.0F, 2500.0F);
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, INFINITY, "Mass over volume") USUAL(1.0F, 10000.0F);
} simulation_particle_birth;

typedef struct simulation_source_table {
    uint32_t first MEANING("Place of the first cell of this source among those of all");
    uint32_t whole MEANING("Weight of a cell that lies inside in full");
} simulation_source_table;

typedef struct simulation_particle_shape_source {
    simulation_shape shape;
    simulation_particle_emission emission;
    simulation_particle_birth birth;
    uint32_t even MEANING("1 spreads births evenly over the shape, 0 draws each place by chance, which clumps");
    uint32_t seed SEED("Another set of births");
} simulation_particle_shape_source;

static_assert(sizeof(simulation_particle_emission) == 28U && sizeof(simulation_particle_birth) == 64U && sizeof(simulation_particle_shape_source) == 160U);

// --- [PRESETS]

PRESET simulation_particle_birth simulation_particle_birth_spark = {
    .life = 2.0F, .radius = 2.5e-5F, .radius_spread = 0.8F, .speed = 30.0F, .speed_spread = 0.2F, .cone = 0.25F, .temperature = 500.0F, .density = 7870.0F
};

PRESET simulation_particle_birth simulation_particle_birth_ember = {.life = INFINITY, .radius = 5.0e-4F, .radius_spread = 0.7F, .scatter = 0.3F, .temperature = 1200.0F, .density = 299.0F};

PRESET simulation_particle_birth simulation_particle_birth_dust = {
    .life = 12.0F, .life_spread = 0.5F, .radius = 1.0e-5F, .radius_spread = 0.8F, .scatter = 0.02F, .temperature = 293.0F, .density = 1500.0F
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

struct Particle_origin {
    float3 position;
    float3 outward;
};

static inline auto source_cell(const simulation_shape shape, const float3 within) -> float3 { return float3(shape.center) + rotated(shape.turn, (2.0F * within - 1.0F) * float3(shape.extent)); }

static inline auto source_width(const simulation_shape shape) -> float { return 2.0F * metal::max3(shape.extent.x, shape.extent.y, shape.extent.z) / float(simulation_source_side); }

struct Particle_births {
    simulation_particle_birth birth;
    uint number;

    auto halvings(const float spread, const float draw) const -> float { return metal::exp2(spread * draw); }

    auto born(const Particle_origin origin, const uint source) const -> simulation_particle {
        const float4 sizes = normal_draws(int4(1, 0, 0, 0), number);
        const float4 push = normal_draws(int4(2, 0, 0, 0), number);
        const float4 aim = unit_draws(int4(3, 0, 0, 0), number);
        const float3 stated(birth.direction);
        const float3 axis = metal::any(stated != 0.0F) ? stated : origin.outward;
        const float3 heading = shading::cone_sample(shading::basis(axis), metal::mix(1.0F, metal::cos(birth.cone), aim.x), aim.y);
        const float3 velocity = float3(birth.velocity) + birth.scatter * push.xyz + birth.speed * halvings(birth.speed_spread, sizes.z) * heading;
        return {
            .position = origin.position,
            .radius = birth.radius * halvings(birth.radius_spread, sizes.y),
            .velocity = velocity,
            .age = 0.0F,
            .before = origin.position,
            .life = birth.life * halvings(birth.life_spread, sizes.x),
            .density = birth.density,
            .temperature = birth.temperature,
            .number = number,
            .source = source
        };
    }
};

inline auto shape_origin(const device simulation_particle_shape_source& source, const device uint* const sums, const uint first, const uint rank, const uint number) -> Particle_origin {
    constexpr uint attempts = 8U;
    constexpr uint golden = 2654435769U;
    const uint last = first + uint(simulation_source_cells);
    const uint field = branch(source.seed, number);
    const uint chance = pcg(uint3(field, 4U, 0U)).x;
    const uint share = sums[first] + metal::mulhi(source.even != 0U ? rank * golden : chance, sums[last] - sums[first]);
    const uint cell = partition_point(first, last, [&](const uint at) { return sums[at + 1U] <= share; }) - first;
    const float3 corner(cell_of(cell, uint3(simulation_source_side)));
    const float width = metal::max(1e-3F * source_width(source.shape), FLT_MIN);

    struct Trial {
        float3 place;
        float held;
        bool taken;
    };

    const Trial trial = fold(
        Steps<attempts>(),
        Trial{source_cell(source.shape, (corner + 0.5F) / float(simulation_source_side)), -1.0F, false},
        [&](const uint attempt, const Trial best) {
            const float4 draw = unit_draws(int4(5, int(attempt), 0, 0), field);
            const float3 place = source_cell(source.shape, (corner + draw.xyz) / float(simulation_source_side));
            const float inside = occupied(source.shape, place, width);
            return inside > draw.w ? Trial{place, 1.0F, true} : inside > best.held ? Trial{place, inside, false} : best;
        },
        [](const Trial best) { return !best.taken; });
    return {trial.place, safe_normalize(trial.place - float3(source.shape.center))};
}

#endif
