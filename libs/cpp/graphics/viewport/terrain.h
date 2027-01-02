#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/kernel.h"

#include "view.h"
#include "visibility.h"

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) viewport_water_lines {
    packed_float2 cell PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Spacing of heights across and down") LANES("across", "down");
    float shore PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Highest level of the water, in units of the height picture");
    float first PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Distance from the shore to the first line");
    float growth PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Amount by which each gap exceeds the one before");
} viewport_water_lines;

typedef enum __attribute__((enum_extensibility(closed))) viewport_water_role : uint32_t {
    viewport_water_role_heights MEANING("Height in red, missing where not finite"),
    viewport_water_role_field MEANING("Trace with vector_contours at 1, 2 and so on for the lines over the water. Land lies below zero")
} viewport_water_role;

typedef struct viewport_hachure {
    packed_float2 place MEANING("Foot of the tick on the contour or ledge, in pixels of the height picture");
    packed_float2 tangent MEANING("Direction along the row there");
    float level MEANING("Height of the contour, or NaN to start at the height of the ledge itself");
    float fall MEANING("Height lost in the requested number of rings, in units of the picture");
} viewport_hachure;

enum : uint32_t { viewport_terrain_most_steps = 512U };

typedef struct SUBJECT(form) viewport_hachures {
    packed_float2 cell PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Spacing of heights across and down") LANES("across", "down");
    packed_float3 light MEANING("Direction to the light, across, down and above the map");
    float rise PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Rise per unit of height");
    float minimum PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pen width facing the light. The full width draws the shade");
    float step PARAMETER(parameter_unit_pixel, 0x1p-126F, 1.0F, "Pixels between joints of a stroke");
    uint32_t steps PARAMETER(parameter_unit_one, 1U, viewport_terrain_most_steps, "Most steps before lifting the pen even on a gentle slope");
    uint32_t count MEANING("Number of starts along all the rows");
} viewport_hachures;

typedef enum __attribute__((enum_extensibility(closed))) viewport_hachure_role : uint32_t {
    viewport_hachure_role_heights MEANING("Height in red, not finite where the ground ends"),
    viewport_hachure_role_starts MEANING("One viewport_hachure per placement along the paths"),
    viewport_hachure_role_paths MEANING("A vector_ribbon_path for each start, empty where the slope ends before a stroke can begin"),
    viewport_hachure_role_joints MEANING("Room for steps + 1 vector_joint rows per start. Values hold distance along the stroke, height and slope across and down")
} viewport_hachure_role;

typedef struct viewport_terrain {
    shading_camera_view camera;
    viewport_plane plane MEANING("Plane heights rise from. Its origin is the top left corner of the height picture");
    packed_float2 cell MEANING("Meters from one height to the next, to the right and down");
    float rise PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Height of one unit of the picture, with any exaggeration");
    uint32_t steps PARAMETER(parameter_unit_one, 1U, viewport_terrain_most_steps, "Cells and coarser blocks a ray may cross") USUAL(64U, 256U);
    viewport_identity identity MEANING("Name the ground takes among the surfaces of the view");
} viewport_terrain;

typedef enum __attribute__((enum_extensibility(closed))) viewport_terrain_role : uint32_t {
    viewport_terrain_role_positions MEANING("Point of the ground at each pixel in meters. A surface supplied here stands on the ground and takes its shadow") = viewport_surface_role_positions,
    viewport_terrain_role_normals MEANING("Unit directions the ground faces") = viewport_surface_role_normals,
    viewport_terrain_role_identities MEANING("Name of the ground, as viewport_identity_packed holds it") = viewport_surface_role_identities,
    viewport_terrain_role_depths MEANING("Camera-coded depths of a supplied surface in place of its positions") = viewport_surface_role_depths,
    viewport_terrain_role_heights MEANING("Heights in units of the rise, not a number or infinite where none is known") = viewport_surface_roles,
    viewport_terrain_role_ceilings MEANING("Greatest height of each block of cells, on every level") = viewport_terrain_role_heights + 1U,
    viewport_terrain_role_before MEANING("Light that earlier frames added up, its share that arrived in red and all that was sent in green") = viewport_terrain_role_ceilings + 1U,
    viewport_terrain_role_total MEANING("That sum with the light of this frame") = viewport_terrain_role_before + 1U,
    viewport_terrain_role_exposure MEANING("The number the exposure reads from the sum, with coverage") = viewport_terrain_role_total + 1U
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

static_assert(sizeof(viewport_water_lines) == 20U && alignof(viewport_water_lines) == 4U);
static_assert(sizeof(viewport_hachure) == 24U && sizeof(viewport_hachures) == 40U && __builtin_offsetof(viewport_hachures, step) == 28U);
static_assert(sizeof(viewport_terrain) == 224U && alignof(viewport_terrain) == 4U);
static_assert(__builtin_offsetof(viewport_terrain, cell) == 196U && __builtin_offsetof(viewport_terrain, identity) == 212U);
