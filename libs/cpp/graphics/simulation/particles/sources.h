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

enum { simulation_source_cells = 1U << 15U };

#define SIMULATION_PARTICLE_SOURCES(APPLY) \
    APPLY(shape) \
    APPLY(grid) \
    APPLY(child)

#define SIMULATION_PARTICLE_ORIGIN(name) simulation_particle_origin_##name RECORD(simulation_particle_##name##_source),

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) simulation_particle_origin : uint32_t {
    simulation_particle_origin_none,
    SIMULATION_PARTICLE_SOURCES(SIMULATION_PARTICLE_ORIGIN)
} simulation_particle_origin;

#undef SIMULATION_PARTICLE_ORIGIN

typedef struct SUBJECT(motion) simulation_particle_emission {
    float rate PARAMETER(parameter_unit_per_second, 0.0F, INFINITY, "Births a second") USUAL(1.0F, 100000.0F);
    uint32_t burst MEANING("Births at once as it starts, and at the start of each pulse");
    float start PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time at which it starts");
    float length PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time it goes on, infinite for no end");
    float on PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Length of a pulse, 0 for no pulses") USUAL(0.05F, 5.0F);
    float off PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Pause after each pulse") USUAL(0.05F, 5.0F);
    uint32_t most MEANING("Births it ever gives, 0 for no end");
} simulation_particle_emission;

typedef struct SUBJECT(motion) simulation_particle_birth {
    float life PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Median life, infinite for particles that something else ends") USUAL(0.1F, 20.0F);
    float life_spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings within which two lives of three lie") USUAL(0.0F, 1.0F);
    float radius PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Median radius") USUAL(1e-6F, 1e-2F);
    float radius_spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings within which two radii of three lie") USUAL(0.0F, 1.5F);
    packed_float3 velocity PARAMETER(parameter_unit_meter_per_second, -INFINITY, INFINITY, "Velocity they all share");
    float scatter PARAMETER(parameter_unit_meter_per_second, 0.0F, INFINITY, "Spread of the velocity along every axis") USUAL(0.0F, 5.0F);
    packed_float3 direction PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Direction of the speed below. All zeros for straight out of the source");
    float speed PARAMETER(parameter_unit_meter_per_second, 0.0F, INFINITY, "Median speed along that direction") USUAL(0.0F, 50.0F);
    float speed_spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings within which two speeds of three lie") USUAL(0.0F, 1.0F);
    float cone PARAMETER(parameter_unit_radian, 0.0F, 3.14159265F, "Angle around the direction they fill evenly, to each side of it. Half a turn for every direction") USUAL(0.0F, 1.0F);
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 6000.0F, "Temperature") USUAL(250.0F, 2500.0F);
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, INFINITY, "Mass over volume") USUAL(1.0F, 10000.0F);
    packed_float4 color PARAMETER(parameter_unit_one,
        0.0F,
        INFINITY,
        "Color it keeps for life, linear and premultiplied, which a look can follow. Following a picture, each takes that of its place. All zeros for the color of its parent") USUAL(0.0F, 1.0F);
} simulation_particle_birth;

typedef struct simulation_source_lattice {
    uint32_t row MEANING("Bytes from the first row to that of the source");
    uint32_t first MEANING("Place of its first cell among those of every source of its kind");
    uint32_t cells MEANING("Cells along each axis of its box")[3];
#ifdef __METAL_VERSION__
    auto all() const -> uint { return cells[0] * cells[1] * cells[2]; }

    auto corner(const uint cell) const -> float3 { return float3(cell_of(cell, uint3(cells[0], cells[1], cells[2]))); }

    auto place(const simulation_shape shape, const float3 at) const -> float3 {
        const float3 within = at / float3(cells[0], cells[1], cells[2]);
        return float3(shape.center) + rotated(float4(shape.turn), (2.0F * within - 1.0F) * float3(shape.extent));
    }

    auto width(const simulation_shape shape) const -> float {
        const float3 sides = 2.0F * float3(shape.extent) / float3(cells[0], cells[1], cells[2]);
        return metal::max3(sides.x, sides.y, sides.z);
    }
#endif
} simulation_source_lattice;

typedef struct SUBJECT(motion) simulation_source_table {
    simulation_source_lattice lattice;
    uint32_t source MEANING("Place of the source in the design");
    uint32_t whole MEANING("Weight of a cell that lies inside in full");
    float time PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time the field of the shape is read at");
} simulation_source_table;

typedef struct simulation_particle_shape_source {
    simulation_shape shape;
    simulation_particle_emission emission;
    simulation_particle_birth birth;
    uint32_t even MEANING("1 spreads births evenly over the shape, 0 draws each place by chance, which clumps");
    uint32_t seed SEED("Another set of births");
} simulation_particle_shape_source;

typedef struct SUBJECT(motion) simulation_particle_grid_source {
    simulation_shape shape MEANING("Box divided into cells, and what lies in it. Each cell gives one birth from its middle, where the shape is");
    float width PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Width of a cell, which the box is divided evenly near") USUAL(1e-3F, 0.05F);
    float moment PARAMETER(parameter_unit_second,
        0.0F,
        INFINITY,
        "Time at which a cell gives its birth, infinite for never. Following a picture of arrival, a distance or a noise, pieces come loose as it "
        "passes") USUAL(0.0F, 10.0F);
    uint32_t seed SEED("Another set of births, and other cells where the shape covers them in part");
    simulation_particle_birth birth;
} simulation_particle_grid_source;

typedef enum __attribute__((enum_extensibility(closed))) simulation_particle_occasion : uint32_t {
    simulation_particle_occasion_death MEANING("As it ends, by its age or by a force. One that leaves the box gives none"),
    simulation_particle_occasion_flight MEANING("Again and again as it lives")
} simulation_particle_occasion;

typedef struct SUBJECT(motion) simulation_particle_child_source {
    uint32_t parents MEANING("A bit for each source whose particles give birth, by its place in the design. Children can have children");
    simulation_particle_occasion occasion;
    uint32_t count PARAMETER(parameter_unit_one, 0, 65535, "Children at each occasion") USUAL(1, 200);
    float every PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time between two occasions in flight") USUAL(0.01F, 1.0F);
    float inherited PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of the velocity of the parent they start with") USUAL(0.0F, 1.0F);
    uint32_t seed SEED("Another set of births");
    simulation_particle_birth birth;
} simulation_particle_child_source;

static_assert(sizeof(simulation_particle_child_source) == 104U && sizeof(simulation_particle_grid_source) == 148U && sizeof(simulation_source_table) == 32U);
static_assert(sizeof(simulation_particle_emission) == 28U && sizeof(simulation_particle_birth) == 80U && sizeof(simulation_particle_shape_source) == 172U);

// --- [PRESETS]

PRESET simulation_particle_emission simulation_particle_emission_steady = {.rate = 200.0F, .length = INFINITY};

PRESET simulation_particle_emission simulation_particle_emission_puff = {.burst = 400U, .length = INFINITY};

PRESET simulation_particle_emission simulation_particle_emission_pulsed = {.rate = 400.0F, .length = INFINITY, .on = 0.2F, .off = 0.8F};

PRESET simulation_particle_birth simulation_particle_birth_spark SOURCE(
    "Iron without carbon, which burns out and never bursts. Radius 50 +- 20 um at the 34 m/s of an angle grinder's disk (Guillen 2019)") = {
    .life = 2.0F, .radius = 5.0e-5F, .radius_spread = 0.6F, .speed = 34.0F, .speed_spread = 0.2F, .cone = 0.25F, .temperature = 500.0F, .density = 7870.0F
};

PRESET simulation_particle_birth simulation_particle_birth_steel_spark SOURCE(
    "Spark of mild steel, which bursts at an even chance a meter, 1/e left after 24 to 33 cm (Guillen 2019). Half have burst after 20 cm, which they fly in 6.4 ms") = {
    .life = 6.4e-3F, .life_spread = 1.7F, .radius = 5.0e-5F, .radius_spread = 0.6F, .speed = 34.0F, .speed_spread = 0.2F, .cone = 0.25F, .temperature = 500.0F, .density = 7870.0F
};

PRESET simulation_particle_birth simulation_particle_birth_ember = {.life = INFINITY, .radius = 5.0e-4F, .radius_spread = 0.7F, .scatter = 0.3F, .temperature = 1200.0F, .density = 299.0F};

PRESET simulation_particle_birth simulation_particle_birth_dust = {
    .life = 12.0F, .life_spread = 0.5F, .radius = 1.0e-5F, .radius_spread = 0.8F, .scatter = 0.02F, .temperature = 293.0F, .density = 1500.0F
};

PRESET simulation_particle_child_source simulation_particle_child_source_steel_burst SOURCE(
    "Star at the end of a spark, whose drops keep its velocity on the whole. A tenth as wide as the spark (Kimura and Inoue 2022), thrown at the 4 to 14 m/s that the tension of liquid iron gives. "
    "6 to 10 rays of 10 to 30 mm in a photograph of the U.S. Air Force (8748261672)") = {
    .parents = 1U,
    .occasion = simulation_particle_occasion_death,
    .count = 8U,
    .inherited = 1.0F,
    .birth = {.life = 0.02F, .radius = 6.0e-6F, .radius_spread = 0.5F, .speed = 9.0F, .speed_spread = 0.5F, .cone = 3.14159265F, .temperature = 2000.0F, .density = 7870.0F}
};

PRESET simulation_particle_grid_source simulation_particle_grid_source_coarse_sand = {.width = 2.2e-3F, .birth = {.life = INFINITY, .radius = 1.1e-3F, .temperature = 293.0F, .density = 2650.0F}};

PRESET simulation_particle_grid_source simulation_particle_grid_source_dust = {.width = 1.7e-3F, .birth = {.life = INFINITY, .radius = 0.85e-3F, .temperature = 293.0F, .density = 2650.0F}};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

struct Particle_origin {
    float3 position;
    float3 outward;
    float3 carried;
    float4 color;
    uint kin;

    static auto within(const simulation_shape shape, const float3 position, const uint field) -> Particle_origin {
        return {position, safe_normalize(position - float3(shape.center)), float3(0.0F), float4(0.0F), field & 0xFFFFU};
    }
};

struct Particle_births {
    simulation_particle_birth birth;
    uint number;
    bool flat;

    auto halvings(const float spread, const float draw) const -> float { return metal::exp2(spread * draw); }

    auto heading(const float3 axis, const float2 aim) const -> float3 {
        const float2 middle = metal::any(axis.xy != 0.0F) ? safe_normalize(axis.xy) : float2(1.0F, 0.0F);
        return flat ? float3(rotation(bearing(birth.cone * (2.0F * aim.x - 1.0F))) * middle, 0.0F) : shading::cone_sample(shading::basis(axis), metal::mix(1.0F, metal::cos(birth.cone), aim.x), aim.y);
    }

    auto home(const Particle_origin origin) const -> simulation_particle_home {
        const float4 own(birth.color);
        return {packed_float3(origin.position), packed_float4(metal::any(own != 0.0F) ? own : origin.color)};
    }

    auto born(const Particle_origin origin, const uint source) const -> simulation_particle {
        const float4 sizes = normal_draws(int4(1, 0, 0, 0), number);
        const float4 push = normal_draws(int4(2, 0, 0, 0), number);
        const float4 aim = unit_draws(int4(3, 0, 0, 0), number);
        const float3 stated(birth.direction);
        const float3 axis = metal::any(stated != 0.0F) ? stated : origin.outward;
        const float3 scattered(push.xy, flat ? 0.0F : push.z);
        const float3 velocity = origin.carried + float3(birth.velocity) + birth.scatter * scattered + birth.speed * halvings(birth.speed_spread, sizes.z) * heading(axis, aim.xy);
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
            .source = ushort(source),
            .kin = ushort(origin.kin)
        };
    }
};

template <typename Inside>
[[gnu::always_inline]] static inline auto shape_origin(
    const simulation_particle_shape_source source, const simulation_source_lattice lattice, const device uint* const sums, const uint rank, const uint number, const Inside inside) -> Particle_origin {
    constexpr uint attempts = 8U;
    constexpr uint golden = 2654435769U;
    const uint first = lattice.first;
    const uint last = first + lattice.all();
    const uint field = branch(source.seed, number);
    const uint share = sums[first] + metal::mulhi(source.even != 0U ? rank * golden : pcg(uint3(field, 4U, 0U)).x, sums[last] - sums[first]);
    const uint cell = partition_point(first, last, [&](const uint at) { return sums[at + 1U] <= share; }) - first;
    const float3 corner = lattice.corner(cell);

    struct Trial {
        float3 place;
        float held;
        bool taken;
    };

    const Trial trial = fold(
        Steps<attempts>(),
        Trial{lattice.place(source.shape, corner + 0.5F), -1.0F, false},
        [&](const uint attempt, const Trial best) {
            const float4 draw = unit_draws(int4(5, int(attempt), 0, 0), field);
            const float3 place = lattice.place(source.shape, corner + draw.xyz);
            const float found = inside(place);
            return found > draw.w ? Trial{place, 1.0F, true} : found > best.held ? Trial{place, found, false} : best;
        },
        [](const Trial best) { return !best.taken; });
    return Particle_origin::within(source.shape, present(trial.place, sums[last] > sums[first]), field);
}

struct Occasions {
    simulation_particle parent MEANING("After the step, or where it ended within it");
    simulation_particle_child_source source;
    float interval;

    auto heeds() const -> bool { return parent.life >= 0.0F && (source.parents >> parent.source & 1U) != 0U; }

    auto turns(const float age) const -> float {
        constexpr float early = 0x1p-10F;
        return metal::floor(age / source.every + early);
    }

    auto count() const -> uint {
        const float passed = turns(metal::min(parent.age, parent.life)) - turns(parent.began(interval));
        const uint times = source.occasion == simulation_particle_occasion_death ? uint(parent.ended()) : source.every > 0.0F ? uint(metal::clamp(passed, 0.0F, 65535.0F)) : 0U;
        return heeds() ? times * source.count : 0U;
    }

    auto moment(const uint child) const -> float {
        const float began = parent.began(interval);
        const float turn = (turns(began) + 1.0F + float(child / metal::max(source.count, 1U))) * source.every - began;
        return source.occasion == simulation_particle_occasion_death ? parent.flown(interval) : metal::clamp(turn, 0.0F, parent.flown(interval));
    }

    auto origin(const float at, const float3 way, const float4 color) const -> Particle_origin {
        const float3 velocity(parent.velocity);
        const float left = 1.0F - safe_div(at, parent.flown(interval), 1.0F);
        return {float3(parent.position) - left * way, safe_normalize(velocity), source.inherited * velocity, color, parent.kin};
    }
};

#endif
