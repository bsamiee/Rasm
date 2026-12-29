#pragma once

#include <stdint.h>

#include "data/parameters/parameter.h"
#include "graphics/scheduling/queue.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/world.h"
#include "solver.h"
#include "state.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct REFERENCE simulation_particles simulation_particles;

typedef struct simulation_particle_buffers {
    METAL_OBJECT(MTLBuffer) particles RECORD(simulation_particle) MEANING("One at each place the order lists");
    METAL_OBJECT(MTLBuffer) homes RECORD(simulation_particle_home) MEANING("One at each of those places, with its color and where it was born");
    METAL_OBJECT(MTLBuffer) order RECORD(uint32_t) MEANING("Places of the living and of those that ended in the last step, those born first before those born later");
    METAL_OBJECT(MTLBuffer) store RECORD(simulation_particle_store) MEANING("One, whose first number counts the places in the order");
    double time PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time they stand at");
} simulation_particle_buffers;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Makes a system in a world. One that follows a fluid takes the box of that fluid. Its capacity holds the living and those that end in a step") scheduling_status
simulation_particles_create(simulation_world* world,
    const simulation_domain* domain,
    uint32_t capacity,
    const simulation_particle_design* design,
    simulation_particles* _Nullable* _Nonnull particles,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Holds from the next frame the world solves, and the living go on under it") scheduling_status simulation_particles_edit(
    simulation_particles* particles, const simulation_particle_design* design, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Gives the buffers of a frame, which the frame keeps") scheduling_status simulation_particles_buffers_read(
    const simulation_particles* particles, const simulation_frame* frame, simulation_particle_buffers* buffers, void* _Nullable* _Nullable error);

[[gnu::nothrow]] void simulation_particles_destroy(simulation_particles* _Nullable particles);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
