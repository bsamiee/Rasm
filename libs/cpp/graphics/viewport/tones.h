#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "view.h"
#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) viewport_tone_role : uint32_t {
    viewport_tone_role_table MEANING("Colors the two axes pick from. Left out, the first axis runs from black to white") = viewport_surface_roles,
    viewport_tone_role_color MEANING("Color of the object, which stands before that of its material"),
    viewport_tone_role_measure MEANING("Number an axis reads, in red"),
    viewport_tone_role_picture
} viewport_tone_role;

typedef enum __attribute__((enum_extensibility(closed))) viewport_relief_role : uint32_t {
    viewport_relief_role_color MEANING("Picture the relief shades") = viewport_surface_roles,
    viewport_relief_role_picture
} viewport_relief_role;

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

typedef struct viewport_relief {
    shading_camera_view camera;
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

#ifndef __METAL_VERSION__
typedef struct viewport_toning {
    viewport_tone_table table;
    const packed_float4* _Nullable colors MEANING("One for each material");
} viewport_toning;
#endif

static_assert(sizeof(viewport_tone_axis) == 12U && alignof(viewport_tone_axis) == 4U);
static_assert(sizeof(viewport_tone_table) == 216U && alignof(viewport_tone_table) == 4U);
static_assert(__builtin_offsetof(viewport_tone_table, light) == 184U && __builtin_offsetof(viewport_tone_table, turn) == 196U);
static_assert(sizeof(viewport_relief) == 188U && alignof(viewport_relief) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Passes that shade a surface by a table of tones, or by the color of its material alone") size_t
    viewport_tone_plan(const viewport_toning* _Nonnull toning, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that lighten ridges, darken creases and part near from far over a picture") size_t
    viewport_relief_plan(const viewport_relief* _Nonnull relief, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
