#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "view.h"
#include "visibility.h"

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { viewport_terrain_most_steps = 512U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct viewport_terrain {
    shading_camera_view camera;
    viewport_plane plane MEANING("Plane heights rise from. Its origin is the top left corner of the height picture");
    packed_float2 cell MEANING("Meters from one height to the next, to the right and down");
    float rise PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Height of one unit of the picture, with any exaggeration");
    uint32_t steps PARAMETER(parameter_unit_one, 1U, viewport_terrain_most_steps, "Cells and coarser blocks a ray may cross") USUAL(64U, 256U);
    viewport_identity identity MEANING("Name the ground takes among the surfaces of the view");
} viewport_terrain;

typedef enum __attribute__((enum_extensibility(closed))) viewport_terrain_role : uint32_t {
    viewport_terrain_role_positions MEANING("Point of the ground at each pixel in meters. A surface supplied here stands on the ground and takes its shadow"),
    viewport_terrain_role_normals MEANING("Unit directions the ground faces"),
    viewport_terrain_role_identities MEANING("Name of the ground, as viewport_identity_packed holds it"),
    viewport_terrain_role_heights MEANING("Heights in units of the rise, not a number or infinite where none is known"),
    viewport_terrain_role_ceilings MEANING("Greatest height of each block of cells, on every level"),
    viewport_terrain_role_before MEANING("Light that earlier frames added up, its share that arrived in red and all that was sent in green"),
    viewport_terrain_role_total MEANING("That sum with the light of this frame"),
    viewport_terrain_role_exposure MEANING("The number the exposure reads from the sum, with coverage")
} viewport_terrain_role;

#ifndef __METAL_VERSION__
typedef struct viewport_terrain_view {
    const viewport_sun* _Nullable suns MEANING("Suns that light the ground, as many as the exposure states. Null for the sky");
    viewport_terrain terrain;
    viewport_exposure exposure MEANING("How sun and sky add up over the ground, read where that is asked for. A map leaves its camera unread");
    uint32_t columns PARAMETER(parameter_unit_one, 1U, shading_grid_longest_side, "Heights across the height picture");
    uint32_t rows PARAMETER(parameter_unit_one, 1U, shading_grid_longest_side, "Heights down the height picture");
    uint32_t mapped MEANING("1 lays the whole ground over the picture as a map, 0 sees it from the camera");
} viewport_terrain_view;

static_assert(sizeof(viewport_terrain_view) == 464U && alignof(viewport_terrain_view) == 8U && __builtin_offsetof(viewport_terrain_view, exposure) == 232U);
#endif

static_assert(sizeof(viewport_terrain) == 224U && alignof(viewport_terrain) == 4U);
static_assert(__builtin_offsetof(viewport_terrain, cell) == 196U && __builtin_offsetof(viewport_terrain, identity) == 212U);
