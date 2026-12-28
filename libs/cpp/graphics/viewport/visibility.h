#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/visibility.h"
#include "view.h"

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { viewport_shadow_most_samples = 48U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct viewport_occlusion {
    metal_depth_view camera;
    metal_occlusion_parameters occlusion;
} viewport_occlusion;

typedef struct viewport_occlusion_filter {
    metal_depth_view camera;
    metal_occlusion_filter filter;
} viewport_occlusion_filter;

typedef struct viewport_shadow {
    metal_depth_view camera;
    metal_contact_parameters contact;
    packed_float3 sun MEANING("Unit direction toward the middle of the light");
    float sun_cosine PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cosine of the angle from the middle of the light to its rim. 1 casts a hard edge");
    packed_float3 up MEANING("Unit direction away from the ground, below which the light is down. Zero for a light that is always up");
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Farthest surface that casts a shadow") USUAL(0.1F, 20.0F);
    float lift PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Height above its surface a ray starts at") USUAL(0.0F, 0.05F);
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a full shadow takes away");
    float grazing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cosine to the surface under which a shadow fades out") USUAL(0.0F, 0.3F);
    uint32_t samples PARAMETER(parameter_unit_one, 0U, viewport_shadow_most_samples, "Points across the light") USUAL(1U, 16U);
    uint32_t seed;
    uint32_t frame;
} viewport_shadow;

typedef struct viewport_reflection {
    metal_depth_view camera;
    viewport_plane plane MEANING("Plane that mirrors. An infinite tolerance and an alignment of 0 let every surface mirror");
    packed_float4 environment MEANING("Color where a mirrored ray meets nothing in the picture");
    float reach PARAMETER(parameter_unit_meter, 0.00001F, INFINITY, "Farthest thing mirrored") USUAL(0.1F, 100.0F);
    float thickness PARAMETER(parameter_unit_meter, 0.000001F, INFINITY, "Depth given to a surface seen from one side") USUAL(0.01F, 1.0F);
    float steps PARAMETER(parameter_unit_one, 8.0F, 128.0F, "Cells a ray crosses");
    float reflectance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light mirrored straight on") USUAL(0.02F, 0.1F);
    float tolerance PARAMETER(parameter_unit_meter, 0.00001F, INFINITY, "Distance from the plane at which a surface still belongs to it");
    float lift PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Height above its surface a ray starts at") USUAL(0.0F, 0.05F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Polish of the mirror, 0 for a clear one");
    float edge_fade PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of the picture over which reflections fade at its edges");
    float alignment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cosine of the angle to the plane up to which a surface belongs to it");
    float distance_fade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the reach from which reflections fade, 1 for never");
} viewport_reflection;

static_assert(sizeof(viewport_occlusion) == 204U && alignof(viewport_occlusion) == 4U);
static_assert(sizeof(viewport_occlusion_filter) == 188U && alignof(viewport_occlusion_filter) == 4U);
static_assert(sizeof(viewport_shadow) == 264U && alignof(viewport_shadow) == 4U);
static_assert(__builtin_offsetof(viewport_shadow, sun) == 208U && __builtin_offsetof(viewport_shadow, reach) == 236U);
static_assert(sizeof(viewport_reflection) == 268U && alignof(viewport_reflection) == 4U);
static_assert(__builtin_offsetof(viewport_reflection, environment) == 212U && __builtin_offsetof(viewport_reflection, reach) == 228U);
