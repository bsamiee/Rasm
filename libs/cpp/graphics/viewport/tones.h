#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "view.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) viewport_tone_role : uint32_t {
    viewport_tone_role_table MEANING("Colors the two axes pick from. Left out, the first axis runs from black to white") = viewport_surface_roles,
    viewport_tone_role_color MEANING("Color of the object, which lies over that of its material"),
    viewport_tone_role_measure MEANING("Number an axis reads, in red"),
    viewport_tone_role_tint MEANING("Color that multiplies that of the material, under the color of the object, as the corners of a scanned mesh carry"),
    viewport_tone_role_picture
} viewport_tone_role;

typedef enum __attribute__((enum_extensibility(closed))) viewport_relief_role : uint32_t {
    viewport_relief_role_color MEANING("Picture the relief shades") = viewport_surface_roles,
    viewport_relief_role_picture
} viewport_relief_role;

typedef enum __attribute__((enum_extensibility(closed))) viewport_lit_role : uint32_t {
    viewport_lit_role_light MEANING("Lit picture of the same scene, of any size, its coverage in alpha") = viewport_surface_roles,
    viewport_lit_role_light_depths MEANING("Depth of what each of its pixels shows, as its camera codes it"),
    viewport_lit_role_light_identities MEANING("What each of them shows, as viewport_identity_packed holds it. Left out, distance alone tells surfaces apart"),
    viewport_lit_role_tint MEANING("Color that multiplies the light, as the corners of a scanned mesh carry"),
    viewport_lit_role_scene MEANING("Picture kept where the light shows another surface, as on a cut or behind something that has moved on"),
    viewport_lit_role_picture
} viewport_lit_role;

typedef enum __attribute__((enum_extensibility(closed))) viewport_tone : uint32_t {
    viewport_tone_right MEANING("Cosine between the normal and the right of the picture"),
    viewport_tone_up MEANING("Cosine between the normal and the top of the picture"),
    viewport_tone_light MEANING("Cosine between the normal and the light"),
    viewport_tone_facing MEANING("Cosine between the normal and the eye"),
    viewport_tone_depth MEANING("Meters from the eye along the view"),
    viewport_tone_measure MEANING("Number of the picture bound beside the surface")
} viewport_tone;

typedef struct viewport_tone_axis {
    viewport_tone tone;
    packed_float2 range MEANING("Values at the first and last color, whichever is the larger. Equal ends change from one to the other there");
} viewport_tone_axis;

typedef struct SUBJECT(tone) viewport_tone_table {
    shading_camera_view camera;
    viewport_tone_axis across MEANING("What picks a column of the table, or a tone from black to white without one");
    viewport_tone_axis down MEANING("What picks a row of the table, from the top");
    packed_float3 light MEANING("Unit direction toward the light");
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the right and the top of the picture before the table is read") USUAL(-3.1415927F, 3.1415927F);
    float material PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share the color of the object keeps");
    float highlight PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light of the highlight") USUAL(0.0F, 1.0F);
    float shininess PARAMETER(parameter_unit_one, 1.0F, INFINITY, "Power that narrows it") USUAL(8.0F, 128.0F);
    uint32_t colors MEANING("Colors bound by the number of a material, linear with their opacity apart, for objects without a picture. 0 for white");
} viewport_tone_table;

typedef struct SUBJECT(light) viewport_lighting {
    shading_camera_view camera;
    shading_camera_view light MEANING("Camera the lit picture was drawn from, with any lens. It may stand where this one stood some frames ago");
    float gain PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on the light") USUAL(0.1F, 10.0F);
    float tolerance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height above the surface at which a lit place still belongs to it, as a share of its distance from the eye") USUAL(0.001F, 0.02F);
    float surroundings PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of what the lit picture shows beside its surfaces that is shown beside these");
} viewport_lighting;

typedef struct SUBJECT(tone) viewport_relief {
    shading_camera_view camera;
    shading_camera_view whole MEANING("Camera of the whole picture where this one is a tile of it, as shading_camera_part makes them. A lens without pixels for a picture by itself");
    float pixel PARAMETER(parameter_unit_drawing, 0x1p-10F, 1024.0F, "Points across a pixel of the picture, so a finer picture draws the same relief") USUAL(0.25F, 1.0F);
    float ridge PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light an edge that stands out gains") USUAL(0.0F, 2.0F);
    float valley PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light a crease loses") USUAL(0.0F, 2.0F);
    float edge PARAMETER(parameter_unit_stop,
        0.0F,
        INFINITY,
        "Light lost at a surface twice as far as the neighbor it lies behind, its slope left out. A parallel view counts from an eye as far away as the whole picture is high") USUAL(0.0F, 4.0F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Way to a neighbor beyond which it belongs to another surface and forms no ridge or valley");
    float near_radius PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points to the neighbors that draw fine edges, at least a pixel") USUAL(0.0F, 4.0F);
    float far_radius PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points to the neighbors that part large shapes, at least a pixel") USUAL(2.0F, 32.0F);
    float far_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Weight of the farther neighbors against the near ones");
} viewport_relief;

#ifndef __METAL_VERSION__
typedef struct viewport_toning {
    viewport_tone_table table;
    const packed_float4* _Nullable colors MEANING("One for each material");
} viewport_toning;
#endif

// --- [VALUES] --------------------------------------------------------------------------

PRESET viewport_tone_table viewport_tone_table_captured = {
    .across = {.tone = viewport_tone_right, .range = {-1.0F, 1.0F}}, .down = {.tone = viewport_tone_up, .range = {1.0F, -1.0F}}, .light = {0.4F, 0.6F, 0.7F}, .material = 1.0F, .shininess = 32.0F
};

PRESET viewport_tone_table viewport_tone_table_lit = {
    .across = {.tone = viewport_tone_light, .range = {-1.0F, 1.0F}},
    .down = {.tone = viewport_tone_depth, .range = {0.0F, INFINITY}},
    .light = {0.4F, 0.6F, 0.7F},
    .material = 0.4F,
    .highlight = 0.5F,
    .shininess = 32.0F
};

PRESET viewport_relief viewport_relief_creased = {.pixel = 1.0F, .ridge = 0.6F, .valley = 0.8F, .reach = 0.5F, .near_radius = 1.0F, .far_radius = 1.0F};

PRESET viewport_relief viewport_relief_edged = {.pixel = 1.0F, .edge = 1.4F, .reach = INFINITY, .near_radius = 2.0F, .far_radius = 8.0F, .far_share = 0.45F};

static_assert(sizeof(viewport_tone_axis) == 12U && alignof(viewport_tone_axis) == 4U);
static_assert(sizeof(viewport_tone_table) == 216U && alignof(viewport_tone_table) == 4U);
static_assert(__builtin_offsetof(viewport_tone_table, light) == 184U && __builtin_offsetof(viewport_tone_table, turn) == 196U);
static_assert(sizeof(viewport_lighting) == 332U && alignof(viewport_lighting) == 4U && __builtin_offsetof(viewport_lighting, light) == 160U);
static_assert(sizeof(viewport_relief) == 352U && alignof(viewport_relief) == 4U);
