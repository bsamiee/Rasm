#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_most_bounces = 64, material_most_scatterings = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_form : uint32_t {
    material_form_plane,
    material_form_sphere,
    material_form_cube,
    material_form_positions MEANING("Sheet through a texture of points"),
    material_form_mesh MEANING("Triangles of a body with a material for each of its slots"),
    material_form_strands MEANING("Catmull-Rom fibers, as hair, pile or grass")
} material_form;

typedef struct material_strand_point {
    packed_float3 position;
    float radius PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Half the width of the strand here");
    packed_float2 place MEANING("Meters from the corner of the surface the maps cover, where the strand takes its color");
} material_strand_point;

static_assert(sizeof(material_strand_point) == 24U && alignof(material_strand_point) == 4U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
