#pragma once

#include "forces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"
#include "sources.h"
#include "state.h"
#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/lowering.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct simulation_particle_frame {
    simulation_domain domain;
    simulation_medium medium;
    uint32_t seconds MEANING("Whole seconds at which the step starts");
    float time PARAMETER(parameter_unit_second, 0.0F, 1.0F, "Time past them");
    float interval PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Length of the step");
    uint32_t capacity;
    simulation_particle_overflow overflow;
    uint32_t forces;
    uint32_t batches;
    uint32_t seed;
    uint32_t flat;
    uint32_t sources MEANING("Bytes from the first row to that of each source")[simulation_particle_source_limit];
} simulation_particle_frame;

typedef struct simulation_particle_call {
    uint32_t births MEANING("Births asked for in this step");
    uint32_t ending MEANING("Particles born before this number end");
} simulation_particle_call;

static_assert(sizeof(simulation_particle_frame) == 144U && alignof(simulation_particle_frame) == 4U && sizeof(simulation_particle_call) == 8U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef struct simulation_particle_design {
    simulation_domain domain;
    uint32_t capacity MEANING("Most particles alive at once");
    simulation_medium medium;
    simulation_particle_overflow overflow;
    uint32_t flat MEANING("1 for a system in a plane, whose swirls turn within it");
    uint32_t seed SEED("Another run of the same design");
    uint32_t reserved;
    const field_node* _Nullable fields MEANING("Fields that controls of the lists below follow, in an order where each reads those before it alone");
    size_t field_count;
    const field_node* _Nullable sources MEANING("What gives birth, each type a simulation_particle_origin");
    size_t source_count;
    const field_node* _Nullable forces MEANING("What moves and changes a particle, from the first to the last, each type a simulation_particle_force. Forces add up until a move applies them");
    size_t force_count;
} simulation_particle_design;

typedef struct simulation_particle_step {
    const simulation_particle_design* design;
    double time PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time at which the step starts");
    double interval PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Length of the step");
} simulation_particle_step;

typedef enum __attribute__((enum_extensibility(closed))) simulation_particles_role : uint32_t {
    simulation_particles_role_before MEANING("Particles before the step"),
    simulation_particles_role_order_before MEANING("Places of the living before the step"),
    simulation_particles_role_store_before MEANING("Their count and what is owed, all zeros at the start"),
    simulation_particles_role_velocity MEANING("Velocity of a fluid the particles follow"),
    simulation_particles_role_faces MEANING("Open shares of the faces and middles of its cells"),
    simulation_particles_role_walls MEANING("Velocity of what stands in it"),
    simulation_particles_role_particles MEANING("Particles after the step, in places the order lists"),
    simulation_particles_role_order MEANING("Places of the living, those born first before those born later"),
    simulation_particles_role_store MEANING("Their count, first in the buffer, the births so far and what is owed"),
    simulation_particles_role_weights MEANING("Sums over the cells of every source, kept while the sources stay as they are"),
    simulation_particles_role_pictures MEANING("The first of the pictures and volumes that fields read, one role each")
} simulation_particles_role;

enum { simulation_particles_picture_limit = 48 };

static_assert(sizeof(simulation_particle_design) == 112U && sizeof(simulation_particle_step) == 24U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("One step from the state before it to a fresh one, by which the same design gives the same bytes") size_t
    simulation_particles_plan(const simulation_particle_step* step, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif

#pragma clang assume_nonnull end

#endif
