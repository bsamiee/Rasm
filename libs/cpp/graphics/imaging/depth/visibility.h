#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/visibility.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { render_shadow_most_samples = 48, render_shadow_most_steps = 320 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Render_occlusion {
    metal_depth_view view;
    metal_occlusion_parameters occlusion;
    uint32_t has_normals;
} Render_occlusion;

typedef struct Render_shadow {
    metal_depth_view view;
    metal_contact_parameters contact;
    packed_float3 sun MEANING("Unit direction toward the center of the sun");
    float sun_cosine PARAMETER("1", 0.0F, 1.0F, "Cosine of the angle from the center of the sun to its rim");
    packed_float3 up MEANING("Unit direction away from the ground, below which the sun casts no light");
    float reach PARAMETER("m", 0.0F, INFINITY, "Farthest surface that casts a shadow");
    float strength PARAMETER("1", 0.0F, 1.0F, "Share of the light a full shadow takes away");
    float grazing PARAMETER("1", 0.0F, 1.0F, "Cosine to the surface under which a shadow fades out");
    uint32_t samples PARAMETER("1", 0, render_shadow_most_samples, "Points across the sun");
    uint32_t seed;
    uint32_t frame;
    uint32_t has_normals;
} Render_shadow;

static_assert(sizeof(Render_occlusion) == 208U && alignof(Render_occlusion) == 4U);
static_assert(sizeof(Render_shadow) == 264U && alignof(Render_shadow) == 4U);
