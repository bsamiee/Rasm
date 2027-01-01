#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum {
    simulation_particle_capacity_limit = 1U << 26U,
    simulation_particle_source_limit = 16,
    simulation_particle_batch_limit = 64,
    simulation_particle_row_limit = 64,
    simulation_particle_record_bytes = 192
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct simulation_particle {
    packed_float3 position PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Place in the scene");
    float radius PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Radius of a ball of its volume");
    packed_float3 velocity PARAMETER(parameter_unit_meter_per_second, -INFINITY, INFINITY, "Velocity");
    float age PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time since its birth");
    packed_float3 before PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Place at the frame before, or at its birth since then");
    float life PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Age at which it ends");
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, INFINITY, "Its mass over its volume");
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, INFINITY, "Temperature");
    uint32_t number
        MEANING("Births before its own. A cell of a grid gives its place in the grid, counted down from the last number, however time is cut. Every draw a particle makes starts from this");
    uint16_t source MEANING("Place of its source in the design");
    uint16_t kin MEANING("Draw it shares with the particle that gave birth to it, and so with that one's other children");
#ifdef __METAL_VERSION__
    auto ended() const -> bool { return age >= life; }

    auto began(const float interval) const -> float { return metal::max(age - interval, 0.0F); }

    auto flown(const float interval) const -> float { return metal::max(metal::min(age, life) - began(interval), 0.0F); }
#endif
} simulation_particle;

typedef struct simulation_particle_home {
    packed_float3 place PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Place of its birth in the scene");
    packed_float4 color MEANING("Color it was born with, linear and premultiplied, as a picture under it or its parent gave it");
} simulation_particle_home;

typedef enum __attribute__((enum_extensibility(closed))) simulation_particle_overflow : uint32_t {
    simulation_particle_overflow_wait MEANING("Births wait until others have ended. Children and the cells of a grid have none to wait for and are dropped"),
    simulation_particle_overflow_drop MEANING("Births without room never happen"),
    simulation_particle_overflow_oldest MEANING("The oldest end to make room, no more of them than the births lack")
} simulation_particle_overflow;

typedef struct simulation_particle_store {
    uint32_t living MEANING("Particles whose places the order lists: the living, and those that ended since the state before, which a picture shows for the part of its exposure they lived");
    uint32_t number MEANING("Births so far");
    uint32_t waiting MEANING("Births each source still owes")[simulation_particle_source_limit];
} simulation_particle_store;

typedef struct simulation_particle_batch {
    uint32_t source;
    uint32_t count;
    uint32_t rank MEANING("Births of its source before the first of these");
    float first PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time into the step of the first");
    float spacing PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time from one to the next");
} simulation_particle_batch;

typedef struct simulation_particle_births {
    uint32_t places MEANING("Threads to order the previous particles and place new births together");
    uint32_t entries MEANING("Batches, with the cells of grids as one");
    uint32_t living MEANING("Particles before this step");
    uint32_t survivors;
    uint32_t number;
    uint32_t evicted MEANING("Oldest survivors that end to make room");
    uint32_t starts MEANING("Births before those of each batch, before the cells of grids, and all of them")[simulation_particle_source_limit + simulation_particle_batch_limit + 2];
    simulation_particle_batch batches
        MEANING("Births that waited, then those of this step. The cells of grids come after them, without a batch")[simulation_particle_source_limit + simulation_particle_batch_limit];
} simulation_particle_births;

typedef struct simulation_particle_brood {
    uint32_t count MEANING("Children there is room for");
    uint32_t elders MEANING("Particles before them in the order");
} simulation_particle_brood;

static_assert(sizeof(simulation_particle) == 64U && alignof(simulation_particle) == 4U && __builtin_offsetof(simulation_particle, density) == 48U);
static_assert(sizeof(simulation_particle_store) == 72U && sizeof(simulation_particle_batch) == 20U);
static_assert(sizeof(simulation_particle_home) == 28U && alignof(simulation_particle_home) == 4U);
static_assert(sizeof(simulation_particle_births) == 1952U && alignof(simulation_particle_births) == 4U);
