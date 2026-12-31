#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/effects/particles/sprites.h"
#include "graphics/effects/volumes/froxels.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/light/transport.h"
#include "graphics/simulation/domain.h"

#include "state.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) simulation_particle_look {
    packed_float3 albedo COLOR("Share of the light on a particle it sends back");
    float emissivity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light of a black body it gives off as it is hot");
    packed_float3 light PARAMETER(parameter_unit_candela_per_square_meter, 0.0F, INFINITY, "Light it gives off whatever its temperature") LANES("red", "green", "blue");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of what lies behind that it covers. 0 adds its light alone");
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way in from its rim over which it fades");
    float size PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Width it is drawn at over its own");
    float aspect PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Height over width") USUAL(0.2F, 1.0F);
    float turn PARAMETER(parameter_unit_radian, 0.0F, INFINITY, "Farthest it has turned about each axis, each particle by a share of its own. Where it follows age or life, pieces tumble")
        USUAL(0.0F, 60.0F);
    float stretch PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time of its travel its length grows by") USUAL(0.0F, 0.2F);
    uint32_t faces PARAMETER(parameter_unit_one, 0, 1, "1 turns its upper side along its way");
    effect_sprite_shape shape;
    uint16_t picture MEANING("Place in the caller's pictures, for a picture or an outline");
} simulation_particle_look;

typedef struct SUBJECT(light) simulation_particle_sight {
    simulation_domain domain;
    shading_camera_view view MEANING("Camera as the shutter closes");
    shading_camera_view opened MEANING("Camera as the shutter opens, that of the close where it stands still. Particles at rest then streak as it moves");
    shading_distant_light sun;
    shading_dome_light dome;
    packed_float3 up MEANING("Direction in the scene the upper light comes from. All zeros for its second axis");
    effect_froxels froxels MEANING("How the slices of the volumes around the particles are cut");
    float shutter PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time the picture is exposed, which draws a moving particle as a streak") USUAL(0.0F, 0.04F);
    float ahead PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time by which the state lies past the moment drawn, for a picture between two steps");
    float interval PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time between the state and the one before it");
} simulation_particle_sight;

typedef struct simulation_particle_shown {
    simulation_particle_sight sight;
    float time;
    uint32_t looks;
    uint32_t first MEANING("Bytes from the first row to the look of each source")[simulation_particle_source_limit];
} simulation_particle_shown;

static_assert(sizeof(simulation_particle_look) == 60U && alignof(simulation_particle_look) == 4U);
static_assert(sizeof(simulation_particle_sight) == 448U && alignof(simulation_particle_sight) == 4U && sizeof(simulation_particle_shown) == 520U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef struct SUBJECT(light) simulation_particle_drawing {
    const field_node* _Nullable fields MEANING("Fields the looks follow, as in the design");
    size_t field_count;
    const field_node* looks RECORD(simulation_particle_look) MEANING("One for each source, the last for all that follow");
    size_t look_count;
    uint32_t capacity MEANING("Most particles alive at once, as the system was made with");
    simulation_particle_sight sight;
    double time PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time of the state");
} simulation_particle_drawing;

typedef enum __attribute__((enum_extensibility(closed))) simulation_particle_sprites_role : uint32_t {
    simulation_particle_sprites_role_particles,
    simulation_particle_sprites_role_homes,
    simulation_particle_sprites_role_order,
    simulation_particle_sprites_role_store MEANING("Counts of a state, which the sprites take as their own count too"),
    simulation_particle_sprites_role_fluence MEANING("Light that arrives inside the volumes, effect_volume_role_froxel_fluence. It takes the place of the sun and the sky"),
    simulation_particle_sprites_role_sprites MEANING("An effect_sprite for each living particle, in their order"),
    simulation_particle_sprites_role_pictures MEANING("The first of the pictures and volumes that fields read, one role each however many fields read it")
} simulation_particle_sprites_role;

static_assert(sizeof(simulation_particle_drawing) == 496U);

#pragma clang assume_nonnull end

#endif

// --- [VALUES] --------------------------------------------------------------------------

PRESET(simulation_particle_look, dust) = {.albedo = {0.6F, 0.56F, 0.5F}, .opacity = 1.0F, .softness = 0.6F, .size = 1.0F, .aspect = 1.0F, .shape = effect_sprite_shape_disc};
PRESET(simulation_particle_look, confetti) = {.albedo = {0.8F, 0.2F, 0.3F}, .opacity = 1.0F, .size = 1.0F, .aspect = 0.65F, .turn = 12.0F, .shape = effect_sprite_shape_sheet};
PRESET(simulation_particle_look, ember) = {.albedo = {0.05F, 0.05F, 0.05F}, .emissivity = 0.9F, .opacity = 1.0F, .softness = 0.3F, .size = 1.0F, .aspect = 1.0F, .shape = effect_sprite_shape_disc};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Turns the particles of a state into sprites for effect_sprites_plan, lit and placed by a camera") size_t simulation_particle_sprites_plan(
    const simulation_particle_drawing* drawing, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Counts the pictures and volumes the looks read, 0 for looks the plan refuses, and names the first of them. Each takes the role as far past "
                         "simulation_particle_sprites_role_pictures as its place") size_t
simulation_particle_sprites_pictures_read(const simulation_particle_drawing* drawing, field_picture_slot* _Nullable slots, size_t count);

#ifdef __cplusplus
}
#endif

#pragma clang assume_nonnull end

#endif
