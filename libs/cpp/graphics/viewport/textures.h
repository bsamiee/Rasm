#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/kernel.h"

#include "marks.h"
#include "view.h"

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) viewport_texture_role : uint32_t {
    viewport_texture_role_picture MEANING("Picture laid over the surfaces again and again, its first row at the top") = viewport_surface_roles,
    viewport_texture_role_levels
    MEANING("That picture as it is mixed, on every level: its colors, its slopes, or where copies of a color move apart the scores of its colors. Made once and kept while the picture stays"),
    viewport_texture_role_table MEANING("Colors those scores stand for, with a row for each level. None for a plain tile or a relief. Kept as the levels are"),
    viewport_texture_role_under MEANING("Color of another texture that lies under this one"),
    viewport_texture_role_result MEANING("Color of the surfaces with its opacity, or their normals with the relief of the picture. Other materials keep the color under it, or their normal")
} viewport_texture_role;

typedef enum __attribute__((enum_extensibility(closed))) viewport_board_role : uint32_t {
    viewport_board_role_picture MEANING("Picture on the board, premultiplied, of any size, its first row at the top") = viewport_surface_roles,
    viewport_board_role_scene MEANING("Picture the board stands in"),
    viewport_board_role_nearest MEANING("Meters along the view to what is drawn there, where more than the surfaces is, as effect_sprites_role_nearest holds it"),
    viewport_board_role_result
} viewport_board_role;

typedef enum __attribute__((enum_extensibility(closed))) viewport_texture_map : uint32_t {
    viewport_texture_map_color MEANING("Linear color, its opacity apart"),
    viewport_texture_map_opaque MEANING("Linear color without opacity"),
    viewport_texture_map_normal MEANING("Directions stored from 0 to 1, right in red and up in green"),
    viewport_texture_map_signed_normal MEANING("Directions stored from -1 to 1")
} viewport_texture_map;

typedef struct viewport_texture {
    shading_camera_view camera;
    viewport_plane frame MEANING("Plane the picture lies on and those square to it, each for the surfaces that face it. A plan works it out from the sheet");
    packed_float2 tile PARAMETER(parameter_unit_meter, 0x1p-20F, __FLT_MAX__, "Width and height of one repeat") LANES("width", "height") USUAL(0.1F, 10.0F);
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the picture on its plane") USUAL(-3.1415927F, 3.1415927F);
    float sharpness PARAMETER(parameter_unit_one, 1.0F, 32.0F, "Power by which one plane gives way to the next on a turning surface") USUAL(1.0F, 16.0F);
    float shifting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a repeat by which copies move apart, so no repeat shows. 0 lays the plain tile");
    float turning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a whole turn by which copies turn apart");
    float blend PARAMETER(parameter_unit_one, 1.0F, 16.0F, "Power by which one copy gives way to the next") USUAL(1.0F, 8.0F);
    float relief PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Height of the relief a picture of normals gives") USUAL(0.0F, 2.0F);
    uint32_t material MEANING("Material that has the texture, viewport_every_surface for each");
    viewport_texture_map map;
    uint32_t seed;
} viewport_texture;

typedef struct SUBJECT(form) viewport_board {
    shading_camera_view camera;
    viewport_plane plane MEANING("Lower left corner of the board and the ways along its edges");
    packed_float2 size PARAMETER(parameter_unit_meter, 0x1p-126F, 0x1.FFFFFEp127F, "Width of the board and height of it") LANES("width", "height");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its cover the picture keeps");
    float hidden PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that it keeps behind a surface");
    float back PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that it keeps seen from behind, where it shows its mirror image");
    float bias PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its distance the board may lie behind a surface and still stand before it, so one hung on a wall shows") USUAL(0.0F, 0.01F);
} viewport_board;

typedef struct viewport_texture_start {
    packed_float2 turned MEANING("Place in its repeat the picture has where the scene is measured from, on a plane one side of the frame faces");
    packed_float2 ahead MEANING("Way from the cell of copies that lies there to the next");
    int32_t cell MEANING("Number of that cell, modulo 2³², so copies stay with their place wherever the scene is measured from")[2];
} viewport_texture_start;

#ifndef __METAL_VERSION__
typedef struct viewport_texturing {
    viewport_texture texture;
    viewport_sheet sheet MEANING("Plane in the world the picture starts on, upright along its up. It lies on the planes square to that one as well");
    double scene MEANING("Place in the world that positions and the camera are measured from")[3];
    uint32_t columns PARAMETER(parameter_unit_one, 1U, shading_grid_longest_side, "Texels across the picture");
    uint32_t rows PARAMETER(parameter_unit_one, 1U, shading_grid_longest_side, "Texels down the picture");
} viewport_texturing;
#endif

static_assert(sizeof(viewport_texture) == 240U && alignof(viewport_texture) == 4U);
static_assert(__builtin_offsetof(viewport_texture, tile) == 196U && __builtin_offsetof(viewport_texture, material) == 228U);
static_assert(sizeof(viewport_board) == 220U && alignof(viewport_board) == 4U && __builtin_offsetof(viewport_board, size) == 196U);
static_assert(sizeof(viewport_texture_start) == 24U && alignof(viewport_texture_start) == 4U);
