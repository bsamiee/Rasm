#pragma once

#include "graphics/scheduling/plan.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/visibility.h"
#include "view.h"

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { viewport_shadow_most_samples = 48U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct viewport_occlusion {
    shading_camera_view camera;
    metal_occlusion_parameters occlusion;
    metal_occlusion_filter filter;
} viewport_occlusion;

typedef enum __attribute__((enum_extensibility(closed))) viewport_occlusion_role : uint32_t {
    viewport_occlusion_role_light MEANING("Light the surfaces send, which others receive") = viewport_surface_roles,
    viewport_occlusion_role_scene MEANING("Picture that occlusion darkens"),
    viewport_occlusion_role_shares MEANING("Share of light hidden, before smoothing, and the normal it was read against"),
    viewport_occlusion_role_open MEANING("Mean direction light still arrives from, with coverage"),
    viewport_occlusion_role_bounced MEANING("Light that arrives from other surfaces, with coverage"),
    viewport_occlusion_role_picture MEANING("The scene darkened. Without a scene, the share hidden and its coverage")
} viewport_occlusion_role;

typedef struct viewport_shadow {
    shading_camera_view camera;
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

typedef enum __attribute__((enum_extensibility(closed))) viewport_shadow_role : uint32_t {
    viewport_shadow_role_scene MEANING("Picture that the shadow darkens") = viewport_surface_roles,
    viewport_shadow_role_picture MEANING("The scene in shadow. Without a scene, the share of light taken away and its coverage")
} viewport_shadow_role;

typedef struct viewport_reflection {
    shading_camera_view camera;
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

typedef enum __attribute__((enum_extensibility(closed))) viewport_reflection_role : uint32_t {
    viewport_reflection_role_scene MEANING("Picture that is mirrored, in linear light") = viewport_surface_roles,
    viewport_reflection_role_picture MEANING("Light the mirror adds to the scene")
} viewport_reflection_role;

static_assert(sizeof(viewport_occlusion) == 200U && alignof(viewport_occlusion) == 4U && __builtin_offsetof(viewport_occlusion, filter) == 188U);
static_assert(sizeof(viewport_shadow) == 248U && alignof(viewport_shadow) == 4U);
static_assert(__builtin_offsetof(viewport_shadow, sun) == 192U && __builtin_offsetof(viewport_shadow, reach) == 220U);
static_assert(sizeof(viewport_reflection) == 252U && alignof(viewport_reflection) == 4U);
static_assert(__builtin_offsetof(viewport_reflection, environment) == 196U && __builtin_offsetof(viewport_reflection, reach) == 212U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Finds how much light surfaces hide from each other, smooths it, and gives the open direction and the light that bounces where they are asked for") size_t
    viewport_occlusion_plan(const viewport_occlusion* _Nonnull occlusion, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] size_t viewport_shadow_plan(
    const viewport_shadow* _Nonnull shadow, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] size_t viewport_reflection_plan(
    const viewport_reflection* _Nonnull reflection, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
