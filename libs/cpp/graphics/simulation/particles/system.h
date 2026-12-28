#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"
#ifndef __METAL_VERSION__
#include "graphics/simulation/fluids/flow.h"
#include "graphics/simulation/library.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct particle {
    packed_float3 position PARAMETER("m", -__FLT_MAX__, __FLT_MAX__, "Place in the domain");
    float age PARAMETER("s", 0.0F, __FLT_MAX__, "Time since birth");
    packed_float3 velocity PARAMETER("m/s", -__FLT_MAX__, __FLT_MAX__, "Velocity");
    float life PARAMETER("s", 0.0F, __FLT_MAX__, "Age at which it ends. 0 marks an empty slot");
    float diameter PARAMETER("m", 0.0F, __FLT_MAX__, "Diameter of the grain");
    float temperature PARAMETER("K", 0.0F, 6000.0F, "Temperature of the grain");
    uint32_t seed;
    uint32_t reserved;
} particle;

typedef struct particle_path {
    packed_float3 period MEANING("Length of the repeating domain on each axis, zero at a wall or open boundary");
    float interval PARAMETER("s", 0.0F, __FLT_MAX__, "Time between the two recorded positions");
} particle_path;

typedef struct particle_material {
    float density PARAMETER("kg/m3", 0.0F, 20000.0F, "Mass of the grain per volume") USUAL(20.0F, 8000.0F);
    float heat_capacity PARAMETER("J/(kg.K)", 1.0F, 10000.0F, "Heat that warms one kilogram by one kelvin") USUAL(400.0F, 2000.0F);
    float emissivity PARAMETER("1", 0.0F, 1.0F, "Share of blackbody heat the grain radiates");
    float bounce PARAMETER("1", 0.0F, 1.0F, "Share of the speed into a wall a grain keeps when it leaves");
    float grip PARAMETER("1", 0.0F, 1.0F, "Share of the speed along a wall lost at each touch");
} particle_material;

typedef struct particle_birth {
    float life PARAMETER("s", 0.0F, __FLT_MAX__, "Median life");
    float life_spread PARAMETER("1", 0.0F, 3.0F, "Natural logarithm of the spread of lives");
    float diameter PARAMETER("m", 0.0F, 1.0F, "Median diameter") USUAL(1e-6F, 1e-2F);
    float diameter_spread PARAMETER("1", 0.0F, 3.0F, "Natural logarithm of the spread of diameters");
    float temperature PARAMETER("K", 0.0F, 6000.0F, "Temperature at birth");
    float scatter PARAMETER("m/s", 0.0F, __FLT_MAX__, "Spread of the velocity at birth in every direction");
} particle_birth;

typedef struct particle_step {
    simulation_domain domain;
    particle_material material;
    particle_birth birth;
    packed_float3 gravity PARAMETER("m/s2", -__FLT_MAX__, __FLT_MAX__, "Acceleration of a free grain");
    packed_float3 wind PARAMETER("m/s", -__FLT_MAX__, __FLT_MAX__, "Velocity of the air where no fluid is solved");
    float air_density PARAMETER("kg/m3", 0.0F, __FLT_MAX__, "Mass of the air per volume");
    float air_viscosity PARAMETER("Pa.s", 0.0F, __FLT_MAX__, "Dynamic viscosity of the air") USUAL(1e-5F, 1e-3F);
    float air_temperature PARAMETER("K", 0.0F, 6000.0F, "Temperature grains cool to");
    float time;
    float interval;
    uint32_t capacity;
    uint32_t first;
    uint32_t born;
    uint32_t seed;
} particle_step;

static_assert(sizeof(particle) == 48U && alignof(particle) == 4U && __builtin_offsetof(particle, diameter) == 32U);
static_assert(sizeof(particle_path) == 16U && alignof(particle_path) == 4U);
static_assert(sizeof(particle_material) == 20U && sizeof(particle_birth) == 24U);
static_assert(sizeof(particle_step) == 140U && alignof(particle_step) == 4U && __builtin_offsetof(particle_step, gravity) == 80U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef struct simulation_particles simulation_particles;

#pragma clang assume_nonnull end

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

[[gnu::nothrow]] scheduling_status simulation_particles_create(simulation_library* library, uint32_t capacity, simulation_particles* _Nullable* _Nonnull particles, void* _Nullable* _Nullable error);

[[gnu::nothrow]] scheduling_status simulation_particles_advance(simulation_particles* particles,
    const particle_step* step,
    const simulation_fluid_source* source,
    float births,
    const simulation_fluid* _Nullable air,
    const simulation_frame* _Nullable frame MEANING("Frame of the fluid that carries them"),
    scheduling_pace pace,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Particle slots until the next advance, null before the first successful advance") void* _Nullable simulation_particles_buffer_read(const simulation_particles* particles);

[[gnu::nothrow]] MEANING("Indices of live particles until the next advance, null before the first successful advance") void* _Nullable simulation_particles_alive_read(
    const simulation_particles* particles);

[[gnu::nothrow]] uint32_t simulation_particles_count_read(const simulation_particles* particles);

[[gnu::nothrow]] void simulation_particles_destroy(simulation_particles* _Nullable particles);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
