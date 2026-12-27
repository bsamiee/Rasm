#pragma once

#include <stddef.h>

#include "graphics/effects/environment/fire.h"
#include "graphics/effects/environment/volumes.h"
#include "graphics/effects/simulation/atmosphere.h"
#include "graphics/effects/simulation/combustion.h"
#include "graphics/effects/simulation/compositing.h"
#include "graphics/effects/simulation/domain.h"
#include "graphics/effects/simulation/fluids.h"
#include "graphics/effects/simulation/neighbor_grid.h"
#include "graphics/effects/simulation/ocean.h"
#include "graphics/effects/simulation/particles.h"
#include "graphics/effects/simulation/potential.h"
#include "graphics/effects/simulation/waves.h"
#include "graphics/pacing/pace.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/transport.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [VALUES] --------------------------------------------------------------------------

enum { simulation_most_side = 2048, simulation_most_steps = 256, simulation_most_cycles = 32, simulation_most_light_cells = 48 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum simulation_status : uint32_t {
    simulation_status_done,
    simulation_status_failed,
    simulation_status_invalid,
    simulation_status_missing,
    simulation_status_unsupported,
    simulation_status_out_of_memory,
    simulation_status_endless,
    simulation_status_diverged
} simulation_status;

typedef enum simulation_solver : uint32_t { simulation_solver_automatic, simulation_solver_multigrid, simulation_solver_transform } simulation_solver;

typedef enum simulation_field : uint32_t { simulation_field_velocity, simulation_field_pressure, simulation_field_quantity, simulation_field_reaction, simulation_field_openness } simulation_field;

typedef struct simulation_usage {
    double longest MEANING("Seconds the longest command held the GPU");
    double seconds MEANING("Seconds all commands held it");
    uint64_t peak MEANING("Most bytes one command kept in GPU memory");
} simulation_usage;

typedef struct simulation_error simulation_error;

typedef struct simulation_library simulation_library;

typedef struct simulation_shaders {
    const char* _Nullable path MEANING("File of a compiled shader library, null to read bytes");
    const void* _Nullable bytes MEANING("Compiled shader library in memory, read before the call returns");
    size_t size;
} simulation_shaders;

typedef struct simulation_fluid simulation_fluid;

typedef struct simulation_waves simulation_waves;

typedef struct simulation_ocean simulation_ocean;

typedef struct simulation_particles simulation_particles;

// --- [SCENES]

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

typedef struct simulation_drawing {
    fire_layer layer MEANING("Camera, light and matter. A fluid brings its own domain");
    picture_grains grains;
    uint32_t light_cells PARAMETER("1", 1, simulation_most_light_cells, "Cells along the longest side of the grid that carries light from the flame to the smoke");
    const simulation_fluid* _Nullable fluid;
    const simulation_particles* _Nullable particles MEANING("Grains in the coordinates of the domain");
    void* _Nullable target MEANING("Image that receives the finished picture in scene light, premultiplied");
    void* _Nullable background MEANING("Image of what lies behind, which hot air bends");
    void* _Nullable depth MEANING("Image of depth, coded as the view states, that hides what lies beyond it");
    void* _Nullable radiance MEANING("Image that receives the light of fire and smoke alone, in cd/m2");
    void* _Nullable transmission MEANING("Image that receives the share of light behind that fire and smoke let pass");
    void* _Nullable deflection MEANING("Image that receives how far hot air bends each ray, in radians across and up");
} simulation_drawing;

typedef struct simulation_atmosphere {
    atmosphere_scene scene;
    void* _Nullable sky MEANING("Picture that receives the sky and the sun, in W/(m2 sr)");
    void* _Nullable clouds MEANING("Picture that receives the clouds with the air before them, premultiplied");
    void* _Nullable radiance MEANING("Picture that receives the light of the air before a scene");
    void* _Nullable transmission MEANING("Picture that receives the share of light that air lets pass");
    void* _Nullable sunlight MEANING("Picture that receives the share of the sun that reaches each surface through air and clouds");
    void* _Nullable panorama MEANING("Picture two to one that receives the sky with the sun, for environment_map");
    void* _Nullable depth MEANING("Picture of depth, coded as the view states");
} simulation_atmosphere;

typedef struct simulation_fog {
    atmosphere_fog fog;
    const metal_local_light* _Nullable lamps;
    size_t lamp_count PARAMETER("1", 0, volume_most_lights, "Lamps given");
    void* _Nullable density MEANING("Volume texture of density across the box, null to fill it by the record alone");
    void* _Nullable depth MEANING("Picture of depth, coded as the view states, that cuts shafts and hides what lies beyond");
    void* _Nullable sunward MEANING("Picture of depth drawn from the sun, coded as its view states, that cuts shafts by the whole scene");
    void* radiance MEANING("Picture that receives the light of the fog");
    void* transmission MEANING("Picture that receives the share of light behind it that passes");
} simulation_fog;

typedef struct simulation_foam {
    packed_float2 breaking PARAMETER("1", 0.0F, 10.0F, "Squeeze of the surface at which foam starts and is full");
    packed_float2 drift PARAMETER("m/s", -100.0F, 100.0F, "Way foam travels over the water");
    float half_life PARAMETER("s", 0.0F, __FLT_MAX__, "Time in which half the foam is gone. 0 keeps it on breaking crests alone");
} simulation_foam;

// --- [POTENTIAL]

typedef struct simulation_potential {
    potential_problem problem;
    uint32_t cycles PARAMETER("1", 1, simulation_most_cycles, "Multigrid cycles. 8 leave under a thousandth of the error, whatever the mask") USUAL(4.0F, 10.0F);
    uint32_t reserved;
    void* _Nullable source MEANING("Picture of curvature asked of each channel, in 1/m2");
    void* _Nullable slopes MEANING("Picture of slopes across and down to rise from, as of a normal map");
    void* _Nullable guide MEANING("Picture whose changes from pixel to pixel the result repeats");
    void* _Nullable mask MEANING("Coverage of what is solved, in its first value. The rest keeps the held picture");
    void* _Nullable held MEANING("Picture the result meets at the rim of the mask, 0 where it is null");
    void* result;
} simulation_potential;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] const char* simulation_error_message_read(const simulation_error* _Nullable error);

[[gnu::nothrow]] void simulation_error_destroy(const simulation_error* _Nullable error);

[[gnu::nothrow]] uint64_t simulation_library_interface_digest();

[[gnu::nothrow]] MEANING(
    "Makes the one queue all work runs on. Work a caller gave other queues on a texture or buffer has ended before a call takes it, and has not begun before the call returns") simulation_status
    simulation_library_open(uint64_t interface_digest,
        void* device,
        const scheduling_pace* pace,
        const simulation_shaders* shaders,
        size_t count,
        simulation_library* _Nullable* _Nonnull library,
        const simulation_error* _Nullable* _Nullable error);

[[gnu::nothrow]] simulation_usage simulation_library_usage_read(const simulation_library* library);

[[gnu::nothrow]] void simulation_library_destroy(simulation_library* _Nullable library);

// --- [FLUIDS]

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

// --- [PICTURE]

[[gnu::nothrow]] MEANING("Draws a fluid, its fire and grains in one picture, any of them left out") simulation_status
    simulation_draw(simulation_library* library, const simulation_drawing* drawing, const simulation_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Draws the sky, its clouds, the air before a scene and a panorama that lights materials, each where a picture is given") simulation_status
    simulation_atmosphere_draw(simulation_library* library, const simulation_atmosphere* atmosphere, const simulation_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Draws fog or smoke lit by lamps, the sun and the sky, with shafts cut by a scene") simulation_status
    simulation_fog_draw(simulation_library* library, const simulation_fog* fog, const simulation_error* _Nullable* _Nullable error);

// --- [PARTICLES]

[[gnu::nothrow]] simulation_status simulation_particles_create(
    simulation_library* library, uint32_t capacity, simulation_particles* _Nullable* _Nonnull particles, const simulation_error* _Nullable* _Nullable error);

[[gnu::nothrow]] simulation_status simulation_particles_advance(
    simulation_particles* particles, const particle_step* step, const fluid_source* source, float births, const simulation_fluid* _Nullable air, const simulation_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Particle slots until the next advance, null before the first successful advance") void* _Nullable simulation_particles_buffer_read(const simulation_particles* particles);

[[gnu::nothrow]] MEANING("Indices of live particles until the next advance, null before the first successful advance") void* _Nullable simulation_particles_alive_read(
    const simulation_particles* particles);

[[gnu::nothrow]] uint32_t simulation_particles_count_read(const simulation_particles* particles);

[[gnu::nothrow]] void simulation_particles_destroy(simulation_particles* _Nullable particles);

// --- [WAVES]

[[gnu::nothrow]] simulation_status simulation_waves_create(
    simulation_library* library, const simulation_domain* domain, float cell, simulation_waves* _Nullable* _Nonnull waves, const simulation_error* _Nullable* _Nullable error);

[[gnu::nothrow]] simulation_status simulation_waves_advance(simulation_waves* waves,
    const wave_step* step,
    void* _Nullable forcing,
    void* _Nullable depth,
    const fluid_obstacle* _Nullable obstacles,
    size_t obstacle_count,
    const simulation_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Height and spatial gradient until the next advance, null before the first successful advance") void* _Nullable simulation_waves_surface_read(const simulation_waves* waves);

[[gnu::nothrow]] MEANING("Height and rate until the next advance, null before the first successful advance") void* _Nullable simulation_waves_state_read(const simulation_waves* waves);

[[gnu::nothrow]] void simulation_waves_destroy(simulation_waves* _Nullable waves);

// --- [OCEAN]

[[gnu::nothrow]] simulation_status simulation_ocean_create(
    simulation_library* library, const ocean_sea* sea, uint32_t side, simulation_ocean* _Nullable* _Nonnull ocean, const simulation_error* _Nullable* _Nullable error);

[[gnu::nothrow]] simulation_status simulation_ocean_advance(
    simulation_ocean* ocean, double time, float choppiness, const simulation_foam* _Nullable foam, const simulation_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("The ocean_maps layers that render_ocean draws until the next advance, null before the first successful advance") void* _Nullable simulation_ocean_waves_read(
    const simulation_ocean* ocean);

[[gnu::nothrow]] MEANING("Bands from the first successful advance until destruction, otherwise null. The first texel holds slope variance") void* _Nullable simulation_ocean_spectrum_read(
    const simulation_ocean* ocean);

[[gnu::nothrow]] MEANING("Array texture of foam, null after an advance without foam") void* _Nullable simulation_ocean_foam_read(const simulation_ocean* ocean);

[[gnu::nothrow]] void simulation_ocean_destroy(simulation_ocean* _Nullable ocean);

// --- [POTENTIAL]

[[gnu::nothrow]] MEANING("Solves for the smoothest picture of a stated curvature: domes under a mask, height from slopes, seamless fills, tone from gradients") simulation_status
    simulation_potential_solve(simulation_library* library, const simulation_potential* potential, const simulation_error* _Nullable* _Nullable error);

// --- [NEIGHBORS]

[[gnu::nothrow]] MEANING("Bytes the offsets take, 0 for a grid no index can hold") size_t simulation_neighbors_size_read(const neighbor_grid* grid);

[[gnu::nothrow]] simulation_status simulation_neighbors_index(
    simulation_library* library, void* points, uint32_t count, const neighbor_grid* grid, void* offsets, void* ordered, const simulation_error* _Nullable* _Nullable error);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
