#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/grid.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/simulation/fluids/combustion.h"
#include "graphics/simulation/fluids/flow.h"

#include "neighbors.h"
#include "state.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#define SIMULATION_PARTICLE_FORCES(APPLY) \
    APPLY(gravity) \
    APPLY(air) \
    APPLY(water) \
    APPLY(turbulence) \
    APPLY(attraction) \
    APPLY(flock) \
    APPLY(limit) \
    APPLY(burning) \
    APPLY(heat) \
    APPLY(move) \
    APPLY(collision) \
    APPLY(end)

#define SIMULATION_PARTICLE_FORCE_KIND(name) simulation_particle_force_##name RECORD(simulation_particle_##name),

typedef enum __attribute__((enum_extensibility(closed))) simulation_particle_force : uint32_t {
    simulation_particle_force_none,
    SIMULATION_PARTICLE_FORCES(SIMULATION_PARTICLE_FORCE_KIND)
} simulation_particle_force;

#undef SIMULATION_PARTICLE_FORCE_KIND

typedef struct SUBJECT(motion) simulation_medium {
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, INFINITY, "Mass of the air over its volume") USUAL(0.2F, 1000.0F);
    float viscosity PARAMETER(parameter_unit_pascal_second, 0.0F, INFINITY, "Dynamic viscosity of the air") USUAL(1e-5F, 1e-3F);

#ifdef __METAL_VERSION__
    auto reynolds(const float radius, const float speed) const -> float { return safe_div(2.0F * density * radius * speed, viscosity); }

    auto drag(const simulation_particle particle, const float3 flow) const -> float {
        constexpr float blunt_drag = 0.44F;
        const float speed = metal::length(flow - float3(particle.velocity));
        const float viscous = 9.0F * viscosity * (1.0F + 0.15F * metal::powr(reynolds(particle.radius, speed), 0.687F));
        const float inertial = 0.75F * blunt_drag * density * particle.radius * speed;
        return metal::max(viscous, inertial) / metal::max(2.0F * particle.density * particle.radius * particle.radius, FLT_MIN);
    }

    auto exchange(const simulation_particle particle, const float3 flow) const -> float {
        constexpr float forced = 0.6F * 0.8921F;
        return 2.0F + forced * metal::sqrt(reynolds(particle.radius, metal::length(flow - float3(particle.velocity))));
    }
#endif
} simulation_medium;

#ifdef __METAL_VERSION__

struct Particle_flight {
    simulation_particle particle;
    float3 acceleration;
    float3 gravity;
    bool pulled;
    float3 air;
    float drag;
    float warming MEANING("Kelvin a second that burning gives");
    float interval;

    auto done() const -> bool { return particle.life <= 0.0F; }

    [[gnu::always_inline]] auto ended(const bool ends = true) const -> Particle_flight {
        return with<&Particle_flight::particle>(*this, with<&simulation_particle::life>(particle, ends ? 0.0F : particle.life));
    }

    [[gnu::always_inline]] auto going(const float3 position, const float3 velocity) const -> Particle_flight {
        return with<&Particle_flight::particle>(*this, with<&simulation_particle::position, &simulation_particle::velocity>(particle, position, velocity));
    }
};

struct Particle_company {
    simulation_neighbor_grid grid;
    const device uint* starts;
    const device uint2* placed;
    const device simulation_particle* particles;
};

struct Particle_surroundings {
    Particle_company company;
    Flow flow;
    metal::texture3d<float> walls;
    float3 size;
    simulation_medium medium;
    float seconds;
    float time;
    uint seed;
    bool flat;

    auto turns(const float period) const -> float2 {
        const float whole = seconds / period;
        const float rest = metal::fma(-whole, period, seconds) / period;
        const float turn = metal::floor(whole);
        const float within = (whole - turn) + rest + time / period;
        return float2(turn + metal::floor(within), metal::fract(within));
    }
};

#define FORCE [[gnu::always_inline]] auto operator()(const thread Particle_flight& held, const thread Particle_surroundings& around) const->Particle_flight;
#else
#define FORCE
#endif

typedef struct MEANING("Pull on every particle, which also states which way is down") SUBJECT(motion) simulation_particle_gravity {
    packed_float3 acceleration PARAMETER(parameter_unit_meter_per_second_squared, -INFINITY, INFINITY, "Acceleration of a free particle") USUAL(-9.81F, 9.81F);
    FORCE
} simulation_particle_gravity;

typedef struct SUBJECT(motion) simulation_particle_air {
    packed_float3 wind PARAMETER(parameter_unit_meter_per_second, -INFINITY, INFINITY, "Velocity of the air, over that of the fluid the particles follow") USUAL(-10.0F, 10.0F);
    float rate PARAMETER(parameter_unit_per_second,
        0.0F,
        INFINITY,
        "Share of the speed against the air lost a second, for motion by feel. 0 takes the drag of a ball of this size and density, and infinity carries a particle exactly with the air")
        USUAL(0.0F, 10.0F);
    float strength PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Drag over that of a ball, more for flakes and fibers") USUAL(1.0F, 4.0F);
    FORCE
} simulation_particle_air;

typedef struct SUBJECT(motion) simulation_particle_water {
    float level PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Height opposite the preceding gravity forces, along y in their absence");
    packed_float3 velocity PARAMETER(parameter_unit_meter_per_second, -INFINITY, INFINITY, "Motion of the water there");
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 1.0F, 20000.0F, "Mass of a cubic meter of the water");
    float viscosity PARAMETER(parameter_unit_pascal_second, 0.0F, INFINITY, "Resistance to motion through the water");
    FORCE
} simulation_particle_water;

typedef enum __attribute__((enum_extensibility(closed))) simulation_turbulence_form : uint32_t {
    simulation_turbulence_form_push MEANING("An acceleration in m/s2"),
    simulation_turbulence_form_air MEANING("A velocity of the air in m/s, which the row for the air must follow")
} simulation_turbulence_form;

typedef struct SUBJECT(motion) simulation_particle_turbulence {
    float strength PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Root mean square of the largest swirls, in the unit of its form") USUAL(0.0F, 10.0F);
    float size PARAMETER(parameter_unit_meter, 1e-6F, INFINITY, "Width of the largest swirls") USUAL(0.05F, 5.0F);
    float turnover PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time in which the largest swirls change, 0 for swirls that stand still") USUAL(0.1F, 10.0F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of each set of swirls against the one twice as wide. 0.63 is that of open air") USUAL(0.3F, 0.7F);
    uint32_t octaves PARAMETER(parameter_unit_one, 1, 8, "Sets of swirls, each half as wide as the last") USUAL(1, 5);
    uint32_t seed SEED("Another field of swirls");
    simulation_turbulence_form form;
    FORCE
} simulation_particle_turbulence;

typedef struct SUBJECT(motion) simulation_particle_attraction {
    packed_float3 center PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Place it pulls toward");
    float pull PARAMETER(parameter_unit_meter_per_second_squared, -INFINITY, INFINITY, "Acceleration toward it at its core. Below 0 it pushes away") USUAL(-20.0F, 20.0F);
    packed_float3 axis PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Direction the swirl turns about. With line it is also the line the particles are drawn to");
    float swirl PARAMETER(parameter_unit_meter_per_second_squared, -INFINITY, INFINITY, "Acceleration around that axis at the core") USUAL(-20.0F, 20.0F);
    float core PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance within which both ease to nothing at the middle") USUAL(0.01F, 1.0F);
    float falloff PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Power of distance by which both fade past the core. 0 is even, 1 a line, 2 a point") USUAL(0.0F, 2.0F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance past which nothing is felt");
    uint32_t line PARAMETER(parameter_unit_one, 0, 1, "1 for a line along the axis, 0 for a point");
    FORCE
} simulation_particle_attraction;

typedef struct SUBJECT(motion) simulation_particle_flock {
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance within which it heeds others. A field it follows can shorten it alone") USUAL(0.01F, 5.0F);
    float heeded PARAMETER(
        parameter_unit_one, 0.0F, 20.0F, "Nearest others it heeds, however far within that reach. The last counts by its share, as in 6.5. 0 for every one there, or for none where a field fades it")
        USUAL(4.0F, 10.0F);
    float separation PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Push away from each, in m2/s2, stronger the nearer it is") USUAL(0.0F, 5.0F);
    float alignment PARAMETER(parameter_unit_per_second, 0.0F, INFINITY, "Pull toward their velocity") USUAL(0.0F, 10.0F);
    float cohesion PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Pull toward their middle, in 1/s2") USUAL(0.0F, 10.0F);
    float core PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance within which the push grows no more") USUAL(0.001F, 0.1F);
    float sight PARAMETER(parameter_unit_radian, 0.0F, 3.14159265F, "Angle to each side of its way within which it sees them") USUAL(1.5F, 3.14159265F);
    uint32_t others MEANING("A bit for each source whose particles it heeds, 0 for all");
    FORCE
} simulation_particle_flock;

typedef struct SUBJECT(motion) simulation_particle_limit {
    float least PARAMETER(parameter_unit_meter_per_second, 0.0F, INFINITY, "Least speed");
    float most PARAMETER(parameter_unit_meter_per_second, 0.0F, INFINITY, "Greatest speed");
    packed_float3 normal PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Direction in which nothing moves, which keeps particles in a plane. All zeros for none");
    FORCE
} simulation_particle_limit;

typedef struct SUBJECT(light) simulation_particle_burning {
    float ignition PARAMETER(parameter_unit_kelvin, 0.0F, 6000.0F, "Temperature from which it burns") USUAL(500.0F, 1500.0F);
    float heat PARAMETER(parameter_unit_joule_per_kilogram, 0.0F, INFINITY, "Heat a kilogram of fuel gives as it burns") USUAL(1e6F, 5e7F);
    float supply PARAMETER(parameter_unit_pascal_second,
        0.0F,
        INFINITY,
        "Fuel the oxygen around a ball burns each second for each meter of its radius, over four pi, in still air. Air that passes it brings more, so a gust brightens an ember") USUAL(1e-6F, 1e-4F);
    float fresh PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, INFINITY, "Density of the fuel") USUAL(100.0F, 8000.0F);
    float burnt PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, INFINITY, "Density of the ash or oxide it leaves, other than that of the fuel") USUAL(50.0F, 6000.0F);
    float residue PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Kilograms left of each kilogram burnt. Ash weighs little, and the oxide of a metal more than the metal") USUAL(0.01F, 1.5F);
    float capacity PARAMETER(parameter_unit_joule_per_kilogram_kelvin, 1.0F, INFINITY, "Heat that warms one kilogram by one kelvin") USUAL(400.0F, 2000.0F);
    FORCE
#ifdef __METAL_VERSION__
    auto left(const float density) const -> float { return metal::saturate(safe_div(residue * (1.0F - density / burnt), density / fresh - 1.0F + residue * (1.0F - density / burnt), 1.0F)); }

    auto mass(const float share) const -> float { return metal::mix(residue, 1.0F, share); }

    auto volume(const float share) const -> float { return share / fresh + residue * (1.0F - share) / burnt; }
#endif
} simulation_particle_burning;

typedef struct SUBJECT(light) simulation_particle_heat {
    float surroundings PARAMETER(parameter_unit_kelvin, 0.0F, 6000.0F, "Temperature it cools to") USUAL(250.0F, 320.0F);
    float capacity PARAMETER(parameter_unit_joule_per_kilogram_kelvin, 1.0F, INFINITY, "Heat that warms one kilogram by one kelvin") USUAL(400.0F, 2000.0F);
    float emissivity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the heat of a black body it radiates") USUAL(0.3F, 0.95F);
    FORCE
} simulation_particle_heat;

typedef struct SUBJECT(motion) simulation_particle_move {
    float pace PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Time that passes for it against that of the scene") USUAL(0.0F, 1.0F);
    FORCE
} simulation_particle_move;

typedef struct SUBJECT(motion) simulation_particle_collision {
    float bounce PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the speed into a surface it keeps as it leaves");
    float grip PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the speed along a surface lost at each touch");
    packed_float3 center PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Middle of a body in their way at the end of the step, beside the sides of the box and what stands in the fluid");
    packed_float3 extent PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Half the size of that body. All zeros for none");
    float radius PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Rounding of it. Half the extent on every axis gives a ball, and on two a pillar");
    packed_quaternion turn PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Rotation of it about its middle. All zeros leave it upright");
    packed_float3 velocity PARAMETER(parameter_unit_meter_per_second, -INFINITY, INFINITY, "Travel of it");
    FORCE
#ifdef __METAL_VERSION__
    auto surface(const float3 point) const -> float4 {
        const float3 local = graphics::shading::inverse_rotated(float4(turn), point - float3(center));
        const float3 beyond = metal::abs(local) - (float3(extent) - radius);
        const float3 out = metal::max(beyond, 0.0F);
        const float widest = metal::max3(beyond.x, beyond.y, beyond.z);
        const float3 toward = widest > 0.0F ? safe_normalize(out) : float3(beyond == widest);
        const float3 facing = metal::select(float3(-1.0F), float3(1.0F), local >= 0.0F);
        return float4(safe_normalize(rotated(float4(turn), toward * facing)), metal::length(out) + metal::min(widest, 0.0F) - radius);
    }
#endif
} simulation_particle_collision;

typedef struct SUBJECT(motion) simulation_particle_end {
    float when PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Ends it from one half on. A field through a step answers when, as its speed, heat or place");
    FORCE
} simulation_particle_end;

typedef enum __attribute__((enum_extensibility(closed))) simulation_particle_quantity : uint32_t {
    simulation_particle_quantity_age MEANING("Seconds since birth"),
    simulation_particle_quantity_lived MEANING("Share of its life passed"),
    simulation_particle_quantity_speed MEANING("m/s"),
    simulation_particle_quantity_velocity MEANING("m/s along each axis"),
    simulation_particle_quantity_radius MEANING("m"),
    simulation_particle_quantity_density MEANING("kg/m3"),
    simulation_particle_quantity_temperature MEANING("K"),
    simulation_particle_quantity_draw MEANING("Four even draws from 0 to 1 that a particle keeps for life"),
    simulation_particle_quantity_kin MEANING("Four even draws from 0 to 1 that a particle shares with its parent and that one's other children"),
    simulation_particle_quantity_source MEANING("Place of its source in the design"),
    simulation_particle_quantity_home MEANING("m along each axis, the place of its birth. An attraction whose center follows it draws each particle back to where it came from"),
    simulation_particle_quantity_color MEANING("Color it was born with, linear and premultiplied")
} simulation_particle_quantity;

typedef struct simulation_particle_reading {
    simulation_particle_quantity quantity;
    uint32_t seed SEED("Another draw of the same particle");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} simulation_particle_reading;

static_assert(sizeof(simulation_particle_gravity) == 12U && sizeof(simulation_particle_air) == 20U && sizeof(simulation_particle_turbulence) == 28U);
static_assert(sizeof(simulation_particle_attraction) == 48U && sizeof(simulation_particle_limit) == 20U && sizeof(simulation_particle_flock) == 32U && sizeof(simulation_particle_burning) == 28U);
static_assert(sizeof(simulation_particle_heat) == 12U && sizeof(simulation_particle_collision) == 64U && sizeof(simulation_particle_reading) == 8U);

// --- [VALUES] --------------------------------------------------------------------------

enum { simulation_field_kind_particle RECORD(simulation_particle_reading) = field_kind_added };

PRESET(simulation_medium, air) = {.density = 1.204F, .viscosity = 1.82e-5F};
PRESET(simulation_medium, water) = {.density = 998.0F, .viscosity = 1.0e-3F};

PRESET(simulation_particle_gravity, earth) = {.acceleration = {0.0F, -9.80665F, 0.0F}};

PRESET(simulation_particle_air, still) = {.strength = 1.0F};
PRESET(simulation_particle_air, coarse_sand) = {.wind = {1.6F, 0.2F, 0.0F}, .rate = 9.80665F / 3.0F};
PRESET(simulation_particle_air, dust) = {.wind = {2.2F, 0.9F, 0.0F}, .rate = 9.80665F / 0.25F};

PRESET(simulation_particle_water, fresh) = {.density = 998.0F, .viscosity = 0.001F};

PRESET(simulation_particle_turbulence, breeze) = {.strength = 0.6F, .size = 0.8F, .turnover = 1.5F, .roughness = 0.63F, .octaves = 3U, .form = simulation_turbulence_form_air};
PRESET(simulation_particle_turbulence, coarse_sand) = {.strength = 0.12F, .size = 0.35F, .turnover = 1.0F, .roughness = 0.5F, .octaves = 1U, .form = simulation_turbulence_form_air};
PRESET(simulation_particle_turbulence, dust) = {.strength = 0.35F, .size = 0.3F, .turnover = 1.0F, .roughness = 0.5F, .octaves = 1U, .form = simulation_turbulence_form_air};

PRESET(simulation_particle_attraction, point) = {.pull = 9.8F, .axis = {0.0F, 0.0F, 1.0F}, .core = 0.1F, .falloff = 2.0F, .reach = INFINITY};
PRESET(simulation_particle_attraction, vortex) = {.pull = 2.0F, .axis = {0.0F, 0.0F, 1.0F}, .swirl = 8.0F, .core = 0.2F, .falloff = 1.0F, .reach = INFINITY, .line = 1U};

PRESET(simulation_particle_flock, birds) SOURCE(
    "Starlings heed their nearest 6 or 7 however far they are, so a flock that thins stays together (Ballerini 2008, doi.org/10.1073/pnas.0711437105). The reach is that of 6.5 of them at 0.003 a "
    "cubic meter, less than a tenth of the thinnest of ten filmed flocks. The pulls are estimates") = {
    .reach = 8.0F, .heeded = 6.5F, .separation = 1.0F, .alignment = 2.0F, .cohesion = 1.0F, .core = 0.05F, .sight = 2.4F
};

PRESET(simulation_particle_limit, cruising) SOURCE("Starling flocks filmed at 6.9 to 15.2 m/s (Ballerini 2008)") = {.least = 7.0F, .most = 15.0F};

PRESET(simulation_particle_burning, iron) SOURCE("Iron to FeO, its bright stage. Reaches 2,500 K in flight, where 2,506 K is measured on grains 26 to 54 um wide (Ning)") = {
    .ignition = 500.0F, .heat = 4.76e6F, .supply = 4.7e-5F, .fresh = 7870.0F, .burnt = 5750.0F, .residue = 1.286F, .capacity = 800.0F
};

PRESET(simulation_particle_burning, char) SOURCE(
    "Heat fitted, below that of carbon burnt whole as part of it leaves as CO, to smoldering maple rods 6.4 mm wide at 1,191 K in wind of 1 m/s and 1,228 K in 2 m/s") = {
    .ignition = 700.0F, .heat = 2.2e7F, .supply = 4.7e-6F, .fresh = 300.0F, .burnt = 200.0F, .residue = 0.03F, .capacity = 1500.0F
};

PRESET(simulation_particle_heat, iron) = {.surroundings = 293.0F, .capacity = 800.0F, .emissivity = 0.7F};
PRESET(simulation_particle_heat, char) = {.surroundings = 293.0F, .capacity = 1500.0F, .emissivity = 0.9F};

PRESET(simulation_particle_move, plain) = {.pace = 1.0F};

PRESET(simulation_particle_collision, ground) = {.bounce = 0.3F, .grip = 0.2F};

PRESET(simulation_particle_end, always) = {.when = 1.0F};

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READINGS]

template <typename Read>
[[gnu::always_inline]] inline auto simulation_particle_reading::operator()(const Field_site, const Read read) const -> Field_sample {
    const simulation_particle particle = read.host.particle;
    const auto found = [&]() -> float4 {
        switch (quantity) {
        case simulation_particle_quantity_age:
            return float4(particle.age);
        case simulation_particle_quantity_lived:
            return float4(metal::saturate(particle.age / metal::max(particle.life, FLT_MIN)));
        case simulation_particle_quantity_speed:
            return float4(metal::length(float3(particle.velocity)));
        case simulation_particle_quantity_velocity:
            return float4(float3(particle.velocity), 0.0F);
        case simulation_particle_quantity_radius:
            return float4(particle.radius);
        case simulation_particle_quantity_density:
            return float4(particle.density);
        case simulation_particle_quantity_temperature:
            return float4(particle.temperature);
        case simulation_particle_quantity_draw:
            return unit_draws(pcg(uint4(particle.number, seed, 0U, 0U)));
        case simulation_particle_quantity_kin:
            return unit_draws(pcg(uint4(particle.kin, seed, 1U, 0U)));
        case simulation_particle_quantity_source:
            return float4(float(particle.source));
        case simulation_particle_quantity_home:
            return float4(float3(read.host.home.place), 0.0F);
        case simulation_particle_quantity_color:
            return float4(read.host.home.color);
        }
    };
    return Field_sample(found());
}

// --- [FORCES]

inline auto simulation_particle_gravity::operator()(const thread Particle_flight& held, const thread Particle_surroundings&) const -> Particle_flight {
    const float3 pull = float3(acceleration);
    return with<&Particle_flight::acceleration, &Particle_flight::gravity, &Particle_flight::pulled>(held, held.acceleration + pull, held.gravity + pull, true);
}

inline auto simulation_particle_air::operator()(const thread Particle_flight& held, const thread Particle_surroundings& around) const -> Particle_flight {
    const Flow flow = around.flow;
    const float3 solved = metal::is_null_texture(flow.velocity) ? float3(0.0F) : flow(flow.grid.place(float3(held.particle.position)));
    const float3 air = held.air + solved + float3(wind);
    return with<&Particle_flight::air, &Particle_flight::drag>(held, air, held.drag + (rate > 0.0F ? rate : strength * around.medium.drag(held.particle, air)));
}

inline auto simulation_particle_water::operator()(const thread Particle_flight& held, const thread Particle_surroundings&) const -> Particle_flight {
    const float radius = metal::max(held.particle.radius, FLT_EPSILON);
    const float3 gravity = held.pulled ? held.gravity : float3(simulation_particle_gravity_earth.acceleration);
    const float3 up = metal::any(gravity != 0.0F) ? -safe_normalize(gravity) : float3(0.0F, 1.0F, 0.0F);
    const float depth = level - metal::dot(float3(held.particle.position), up);
    const float wet = metal::smoothstep(-radius, radius, depth);
    const float3 flow(velocity);
    const simulation_medium water{density, viscosity};
    const float carried = metal::max(held.particle.density, 0.5F * density);
    const float follow = metal::saturate(1.0F - metal::abs(depth) / radius) / metal::max(held.interval, FLT_EPSILON);
    return wet > 0.0F ? with<&Particle_flight::air, &Particle_flight::drag, &Particle_flight::acceleration>(held,
                            metal::mix(held.air, flow, wet),
                            metal::mix(held.drag, water.drag(with<&simulation_particle::density>(held.particle, carried), flow), wet) + follow,
                            held.acceleration - gravity * (wet * density / carried) + up * (follow * follow * depth))
                      : held;
}

inline auto simulation_particle_turbulence::operator()(const thread Particle_flight& held, const thread Particle_surroundings& around) const -> Particle_flight {
    const float even = around.flat ? metal::rsqrt(2.0F * gradient_steepness) : metal::rsqrt(6.0F) / gradient_steepness;
    const float3 at(held.particle.position);

    struct Swirls {
        float3 found;
        float width;
        float level;
    };

    const auto added = [&](const uint octave, const Swirls sum) {
        const float2 turned = turnover > 0.0F ? around.turns(turnover * metal::powr(sum.width / size, 2.0F / 3.0F)) : float2(0.0F);
        const float turn = turned.x;
        const float share = metal::smoothstep(0.0F, 1.0F, turned.y);
        const auto slope = [&](const uint layer) {
            const uint field = branch(seed, 2U * octave + layer);
            const auto stage = [&](const float moment) { return gradient_noise<float4>(at / sum.width, branch(field, uint(int(moment)))).xyz; };
            return metal::mix(stage(turn), stage(turn + 1.0F), share) / metal::sqrt(share * share + (1.0F - share) * (1.0F - share));
        };
        const float3 other = around.flat ? float3(0.0F, 0.0F, 1.0F) : slope(1U);
        return Swirls{sum.found + sum.level * metal::cross(slope(0U), other), 0.5F * sum.width, sum.level * roughness};
    };
    const float3 swirl = strength * even * fold(Steps<8U>(octaves), Swirls{float3(0.0F), size, 1.0F}, added).found;
    return form == simulation_turbulence_form_push ? with<&Particle_flight::acceleration>(held, held.acceleration + swirl) : with<&Particle_flight::air>(held, held.air + swirl);
}

inline auto simulation_particle_attraction::operator()(const thread Particle_flight& held, const thread Particle_surroundings&) const -> Particle_flight {
    const float3 about = safe_normalize(float3(axis));
    const float3 whole = float3(center) - float3(held.particle.position);
    const float3 offset = line != 0U ? whole - metal::dot(whole, about) * about : whole;
    const float distance = metal::length(offset);
    const float eased = metal::min(safe_div(distance, core, 1.0F), 1.0F) * metal::powr(safe_div(core, metal::max(distance, core), 1.0F), falloff);
    const float3 toward = safe_normalize(offset);
    const float3 push = eased * (pull * toward + swirl * safe_normalize(metal::cross(toward, about)));
    return distance < reach ? with<&Particle_flight::acceleration>(held, held.acceleration + push) : held;
}

inline auto simulation_particle_flock::operator()(const thread Particle_flight& held, const thread Particle_surroundings& around) const -> Particle_flight {
    const Particle_company company = around.company;
    const float3 here(held.particle.position);
    const float3 velocity(held.particle.velocity);
    const float3 way = safe_normalize(velocity);
    const float seen = metal::cos(sight);

    struct Heeded {
        float3 push;
        float count;
    };

    const auto apart = [&](const uint index) {
        const simulation_particle other = company.particles[company.placed[index].y];
        const float3 toward = float3(other.position) - here;
        const float squared = metal::length_squared(toward);
        const bool known = !other.ended() && squared > 0.0F && squared < reach * reach && (others == 0U || (others >> other.source & 1U) != 0U);
        const bool visible = metal::all(way == 0.0F) || metal::dot(way, toward) >= seen * metal::sqrt(squared);
        return known && visible ? squared : INFINITY;
    };
    const auto heed = [&](const uint index, const float share, const Heeded sum) {
        const simulation_particle other = company.particles[company.placed[index].y];
        const float3 toward = float3(other.position) - here;
        const float3 pull = alignment * (float3(other.velocity) - velocity) + (cohesion - separation / metal::max(metal::length_squared(toward), core * core)) * toward;
        return Heeded{sum.push + share * pull, sum.count + share};
    };
    const Neighbor_cells cells{company.grid};
    const uint draw = pcg(uint3(held.particle.number, as_type<uint>(held.particle.age), around.seed)).x;
    const Heeded alone{float3(0.0F), 0.0F};
    const auto nearest = [&]() __attribute__((always_inline)) {
        constexpr uint most = 20U;
        const auto found = cells.nearest<most>(company.starts, here, reach, uint(metal::clamp(metal::ceil(heeded), 1.0F, float(most))), draw, apart);
        return fold(Steps<most>(found.count), alone, [&](const uint rank, const Heeded sum) { return heed(found.places[rank], metal::min(heeded - float(rank), 1.0F), sum); });
    };
    const auto every = [&] {
        return cells.sampled(company.starts, here, draw, alone, [&](const uint index, const float share, const Heeded sum) { return metal::isfinite(apart(index)) ? heed(index, share, sum) : sum; });
    };
    const Heeded total = heeded > 0.0F || cells.grid.reach < reach ? nearest() : every();
    return with<&Particle_flight::acceleration>(held, held.acceleration + total.push / metal::max(total.count, 1.0F));
}

inline auto simulation_particle_limit::operator()(const thread Particle_flight& held, const thread Particle_surroundings&) const -> Particle_flight {
    const float3 across = safe_normalize(float3(normal));
    const float3 velocity = float3(held.particle.velocity) - metal::dot(float3(held.particle.velocity), across) * across;
    const float speed = metal::length(velocity);
    return held.going(float3(held.particle.position), velocity * safe_div(metal::clamp(speed, least, most), speed));
}

inline auto simulation_particle_burning::operator()(const thread Particle_flight& held, const thread Particle_surroundings& around) const -> Particle_flight {
    const simulation_particle grain = held.particle;
    const float share = left(grain.density);
    const float whole = safe_div(grain.density * grain.radius * grain.radius * grain.radius, mass(share));
    const float rate = 1.5F * supply * around.medium.exchange(grain, held.air) * grain.radius / metal::max(whole, FLT_MIN);
    const float lost = grain.temperature >= ignition ? metal::min(share, rate * held.interval) : 0.0F;
    const auto ash = [&] {
        const float remaining = share - lost;
        const float space = volume(remaining);
        return with<&simulation_particle::density, &simulation_particle::radius>(grain, safe_div(mass(remaining), space), metal::powr(whole * space, 1.0F / 3.0F));
    };
    return lost > 0.0F ? with<&Particle_flight::particle, &Particle_flight::warming>(held, ash(), held.warming + safe_div(heat * lost, mass(share) * capacity * held.interval)) : held;
}

inline auto simulation_particle_heat::operator()(const thread Particle_flight& held, const thread Particle_surroundings& around) const -> Particle_flight {
    constexpr float air_heat_capacity = 1005.0F;
    constexpr float conductance_power = 0.8F;
    constexpr float prandtl = 0.71F;
    constexpr uint parts = 4U;
    const simulation_particle grain = held.particle;
    const float inertia = grain.density * grain.radius * capacity;
    const float conductance = around.medium.viscosity * air_heat_capacity / prandtl;
    const float cooling = 1.5F * around.medium.exchange(grain, held.air) * conductance / metal::max(inertia * grain.radius, FLT_MIN);
    const float glow = 9.0F * stefan_boltzmann * emissivity / metal::max(inertia, FLT_MIN);
    const float interval = held.interval / float(parts);
    const auto passed = [&](const uint, const float hot) {
        const float film = metal::powr(0.5F + 0.5F * safe_div(hot, surroundings, 1.0F), conductance_power);
        const float passing = film * cooling * interval;
        const float kept = metal::exp(-passing);
        return radiated(metal::mix(surroundings, hot, kept) + held.warming * interval * exprel(-passing, kept), glow * interval, surroundings);
    };
    return with<&Particle_flight::particle, &Particle_flight::warming>(held, with<&simulation_particle::temperature>(grain, fold(Steps<parts>(), grain.temperature, passed)), 0.0F);
}

inline auto simulation_particle_move::operator()(const thread Particle_flight& held, const thread Particle_surroundings&) const -> Particle_flight {
    constexpr float shallowest = 0.05F;
    const float interval = held.interval * pace;
    const float depth = interval > 0.0F ? held.drag * interval : 0.0F;
    const float decay = metal::exp(-depth);
    const float mean = exprel(-depth, decay);
    const float series = metal::fma(depth, metal::fma(depth, metal::fma(depth, -1.0F / 120.0F, 1.0F / 24.0F), -1.0F / 6.0F), 0.5F);
    const float carried = depth < shallowest ? depth * series : 1.0F - mean;
    const float fallen = depth < shallowest ? series : carried / depth;
    const float3 velocity(held.particle.velocity);
    const float3 impulse = held.acceleration * interval;
    const float3 position = metal::fma(velocity * mean + held.air * carried + impulse * fallen, interval, float3(held.particle.position));
    return with<&Particle_flight::acceleration, &Particle_flight::air, &Particle_flight::drag>(
        held.going(position, velocity * decay + held.air * -expm1(-depth, decay) + impulse * mean), float3(0.0F), float3(0.0F), 0.0F);
}

inline auto simulation_particle_collision::operator()(const thread Particle_flight& held, const thread Particle_surroundings& around) const -> Particle_flight {
    constexpr uint cells_crossed = 16U;
    constexpr uint marches = 16U;
    const Flow flow = around.flow;
    const Grid sides = flow.grid;
    const float3 start(held.particle.before);
    const float grain = held.particle.radius;

    struct Path {
        float3 position;
        float3 velocity;
    };

    const Path straight{float3(held.particle.position), float3(held.particle.velocity)};
    const auto rebounded = [&](const float3 arriving, const float3 wall, const float3 normal) {
        const float3 relative = arriving - wall;
        const float speed = metal::dot(relative, normal);
        return speed < 0.0F ? wall + (relative - speed * normal) * (1.0F - grip) - bounce * speed * normal : arriving;
    };
    const auto enclosed = [&] {
        const float3 position = straight.position;
        const float3 crossed = metal::abs(position - start) / sides.spacing;
        const uint parts = metal::max(Steps<cells_crossed>(metal::ceil(metal::max3(crossed.x, crossed.y, crossed.z))).count, 1U);
        const auto along = [&](const float part) { return metal::mix(start, position, part / float(parts)); };
        const auto openness = [&](const uint part) { return flow.open(sides.place(along(float(part)))); };
        const uint part = fold(Steps<cells_crossed>(parts), 0U, [](const uint index, const uint) { return index + 1U; }, [&](const uint passed) { return passed == 0U || openness(passed) >= 0.5F; });
        const float open = openness(part);
        const auto struck = [&] {
            const float before = openness(part - 1U);
            const float met = float(part - 1U) + metal::saturate(safe_div(metal::max(before - 0.5F, 0.0F), before - open));
            const float3 contact = along(met);
            const float3 place = sides.place(contact);
            const float3 slope = volume_slope(sides.spacing, [&](const int3 beside) { return flow.open(place + float3(beside)); });
            const float3 normal = safe_normalize(metal::any(slope != 0.0F) ? slope : start - position);
            const float3 wall = metal::is_null_texture(around.walls) ? float3(0.0F) : Flow{sides, around.walls, flow.faces, &simulation_air_still}(place);
            const float3 left = rebounded(straight.velocity, wall, normal);
            const float lift = grain + metal::max(0.5F - before, 0.0F) * sides.narrowest();
            return Path{contact + lift * normal + (1.0F - met / float(parts)) * held.interval * left, left};
        };
        return open < 0.5F ? struck() : straight;
    };
    const auto blocked = [&](const Path flown) {
        const float3 wall(velocity);
        const float3 from = start + held.interval * wall;
        const float3 way = flown.position - from;
        const float whole = metal::length(way);
        const auto apart = [&](const float share) { return surface(from + share * way).w - grain; };
        const float met = fold(
            Steps<marches>(),
            0.0F,
            [&](const uint, const float share) { return share + metal::max(safe_div(apart(share), whole, 1.0F), 0x1p-10F); },
            [&](const float share) { return share < 1.0F && apart(share) > 0.0F; });
        const float share = metal::min(met, 1.0F);
        const float3 contact = from + share * way;
        const float4 near = surface(contact);
        const auto touched = [&] {
            const float3 left = rebounded(flown.velocity, wall, near.xyz);
            const float3 slid = contact + (1.0F - share) * held.interval * (left - wall);
            const float4 beside = surface(slid);
            return Path{slid + metal::max(grain - beside.w, 0.0F) * beside.xyz, left};
        };
        return share < 1.0F || near.w <= grain ? touched() : flown;
    };
    const auto confined = [&](const Path flown) {
        const float3 margin = metal::min(0.5F * around.size, grain);
        const float3 lower = metal::select(margin, float3(-INFINITY), sides.open_below | sides.joined);
        const float3 upper = metal::select(around.size - margin, float3(INFINITY), sides.open_above | sides.joined);
        const float3 at = flown.position - sides.origin;
        const float3 speed = flown.velocity;
        const float3 contact = metal::clamp(at, lower, upper);
        const bool3 hit = ((at <= lower) & (speed < 0.0F)) | ((at >= upper) & (speed > 0.0F));
        const float3 landed = metal::clamp(contact + metal::select(float3(0.0F), bounce * (contact - at), hit), lower, upper);
        const float glide = metal::any(hit) ? 1.0F - grip : 1.0F;
        return Path{sides.origin + landed, speed * metal::select(float3(glide), float3(-bounce), hit)};
    };
    const Path flown = metal::is_null_texture(flow.faces) ? straight : enclosed();
    const Path kept = confined(metal::any(float3(extent) != 0.0F) ? blocked(flown) : flown);
    return held.going(kept.position, kept.velocity);
}

inline auto simulation_particle_end::operator()(const thread Particle_flight& held, const thread Particle_surroundings&) const -> Particle_flight { return held.ended(when >= 0.5F); }

#endif
