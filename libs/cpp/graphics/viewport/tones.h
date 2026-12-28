#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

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

typedef struct viewport_tone_table {
    metal_depth_view camera;
    viewport_tone_axis across MEANING("What picks a column of the table, or a tone from black to white without one");
    viewport_tone_axis down MEANING("What picks a row of the table, from the top");
    packed_float3 light MEANING("Unit direction toward the light");
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the right and the top of the picture before the table is read") USUAL(-3.1415927F, 3.1415927F);
    float material PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share the color of the object keeps");
    float highlight PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light of the highlight") USUAL(0.0F, 1.0F);
    float shininess PARAMETER(parameter_unit_one, 1.0F, INFINITY, "Power that narrows it") USUAL(8.0F, 128.0F);
    uint32_t colors MEANING("Colors bound by the number of a material, linear with their opacity apart, for objects without a picture. 0 for white");
} viewport_tone_table;

typedef struct viewport_relief {
    metal_depth_view camera;
    float ridge PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light an edge that stands out gains") USUAL(0.0F, 2.0F);
    float valley PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light a crease loses") USUAL(0.0F, 2.0F);
    float edge PARAMETER(parameter_unit_stop,
        0.0F,
        INFINITY,
        "Light lost at a surface twice as far as the neighbor it lies behind, its slope left out. A parallel view counts from an eye as far away as its picture is high") USUAL(0.0F, 4.0F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Way to a neighbor beyond which it belongs to another surface and forms no ridge or valley");
    uint32_t near_radius PARAMETER(parameter_unit_pixel, 1U, 128U, "Distance to the neighbors that draw fine edges");
    uint32_t far_radius PARAMETER(parameter_unit_pixel, 1U, 128U, "Distance to the neighbors that part large shapes");
    float far_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Weight of the farther neighbors against the near ones");
} viewport_relief;

static_assert(sizeof(viewport_tone_axis) == 12U && alignof(viewport_tone_axis) == 4U);
static_assert(sizeof(viewport_tone_table) == 232U && alignof(viewport_tone_table) == 4U);
static_assert(__builtin_offsetof(viewport_tone_table, light) == 200U && __builtin_offsetof(viewport_tone_table, turn) == 212U);
static_assert(sizeof(viewport_relief) == 204U && alignof(viewport_relief) == 4U);
