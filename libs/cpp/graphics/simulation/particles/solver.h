#pragma once

#include "data/parameters/parameter.h"
#include "graphics/simulation/domain.h"

#include "forces.h"
#include "neighbors.h"
#include "sources.h"
#include "state.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifndef __METAL_VERSION__

enum { simulation_particles_picture_limit = 48 };

#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct simulation_instant {
    float seconds MEANING("Whole seconds at the nearest representable value");
    float rest PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time relative to those seconds");
#ifdef __METAL_VERSION__
    auto since(const float moment) const -> float { return moment - seconds; }

    auto follows(const float moment) const -> bool { return since(moment) < rest; }
#endif
} simulation_instant;

typedef struct simulation_particle_frame {
    simulation_domain domain;
    simulation_medium medium;
    simulation_instant start;
    simulation_instant until MEANING("Start of the next step, so that a moment lies in one of the two");
    float interval PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Length of the step");
    uint32_t capacity;
    simulation_particle_overflow overflow;
    uint32_t forces;
    uint32_t batches;
    uint32_t seed;
    uint32_t flat;
    uint32_t offspring MEANING("A bit for each source whose births are children of other particles");
    uint32_t grids MEANING("A bit for each source that gives one birth a cell");
    uint32_t cells MEANING("Cells of all of those");
    simulation_neighbor_grid company MEANING("Cells the living are sorted into where they flock");
    simulation_source_lattice sources[simulation_particle_source_limit];
} simulation_particle_frame;

static_assert(sizeof(simulation_particle_frame) == 464U && alignof(simulation_particle_frame) == 4U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef struct REFERENCE simulation_fluid simulation_fluid;

typedef struct simulation_particle_design {
    simulation_medium medium;
    simulation_particle_overflow overflow;
    uint32_t flat MEANING("1 for a system in the plane across its third axis, whose births fan out and whose swirls turn within it");
    uint32_t seed SEED("Another run of the same design");
    uint32_t passing MEANING("1 where a texture named here is written again after the frame it served. Its frames are then solved once, and a time that needs them again is refused");
    const field_node* _Nullable fields MEANING("Fields that controls of the lists below follow, in an order where each reads those before it alone");
    size_t field_count;
    const field_node* _Nullable sources RECORD(simulation_particle_origin) MEANING("What gives birth");
    size_t source_count;
    const field_node* _Nullable forces RECORD(simulation_particle_force) MEANING("What moves and changes a particle, from the first to the last. Forces add up until a move applies them");
    size_t force_count;
    const simulation_fluid* _Nullable fluid MEANING("Fluid of the same world, made before, whose air carries the particles and whose bodies stop them");
} simulation_particle_design;

typedef struct simulation_particle_step {
    const simulation_particle_design* design;
    simulation_domain domain;
    uint32_t capacity MEANING("Most particles alive at once, with those that end in a step");
    uint32_t reserved;
    double time PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time at which the step starts");
    double interval PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Length of the step");
} simulation_particle_step;

typedef enum __attribute__((enum_extensibility(closed))) simulation_particles_role : uint32_t {
    simulation_particles_role_before MEANING("Particles before the step"),
    simulation_particles_role_order_before MEANING("Their places before the step"),
    simulation_particles_role_store_before MEANING("Their count and what is owed. Without it the system starts empty"),
    simulation_particles_role_homes_before MEANING("Where they were born, and in which color"),
    simulation_particles_role_velocity MEANING("Velocity of a fluid the particles follow"),
    simulation_particles_role_faces MEANING("Open shares of the faces and middles of its cells"),
    simulation_particles_role_walls MEANING("Velocity of what stands in it"),
    simulation_particles_role_particles MEANING("Particles after the step, in places the order lists"),
    simulation_particles_role_homes MEANING("A simulation_particle_home for each of them, in the same places"),
    simulation_particles_role_order MEANING("Places of the living and of those that ended in the step, those born first before those born later"),
    simulation_particles_role_store MEANING("Their count, first in the buffer, the births so far and what is owed"),
    simulation_particles_role_weights MEANING("Sums over the cells of every shape that gives birth, kept while the shapes stay as they are"),
    simulation_particles_role_moments MEANING("Times at which the cells of every grid give birth, kept while the grids stay as they are"),
    simulation_particles_role_pictures MEANING("The first of the pictures and volumes that fields read, one role each however many fields read it")
} simulation_particles_role;

static_assert(sizeof(simulation_particle_design) == 80U && sizeof(simulation_particle_step) == 80U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("One step from the state before it to a fresh one, by which the same design gives the same bytes") size_t simulation_particles_plan(
    const simulation_particle_step* step, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Counts the pictures and volumes a step reads, 0 for one the plan refuses, and names the first of them. Each takes the role as far past simulation_particles_role_pictures as "
                         "its place") size_t
simulation_particles_pictures_read(const simulation_particle_step* step, field_picture_slot* _Nullable slots, size_t count);

[[gnu::nothrow]] MEANING("The type of simulation_particle_reading, for a graph whose fields read a particle") const field_type* simulation_particle_reading_type(void);

#ifdef __cplusplus
}
#endif

#pragma clang assume_nonnull end

#endif
