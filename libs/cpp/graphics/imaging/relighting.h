#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/light/rigs.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_relighting_most_rays = 64, imaging_relighting_most_taps = 256, imaging_rig_most_glows = 8192 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) imaging_relighting_lamp {
    shading_light light MEANING("The lamp in meters of the world, as it lights any surface. Its picture, profile and masks stay resident with the caller, and a spectrum counts by its color alone");
    float range PARAMETER(parameter_unit_meter, 0.0F, 1.0e+6F, "Distance at which the light of a lamp that is not distant has faded out, 0 for never");
    float shadow_distance PARAMETER(parameter_unit_meter, 0.0F, 1.0e+6F, "Distance over which a shadow is searched, 0 for none");
    float rim PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light kept for edges that turn away");
    uint32_t reserved;
} imaging_relighting_lamp;

typedef struct SUBJECT(light) imaging_relighting {
    shading_camera_view view;
    packed_float3 level
        MEANING("What a white matte surface turned to the full light shows in the scene as it was taken, a pi-th of the light that falls on it. Albedo is found by it where none is bound");
    float retained PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the old light that stays with its shadows. 1 adds the lamps to the scene, 0 evens the old light out first");
    packed_float3 ambient PARAMETER(
        parameter_unit_one, 0.0F, __FLT_MAX__, "Light from every side once the old light is evened out, as a share of level in each channel, so a dim blue one turns noon into dusk") USUAL(0.0F, 1.0F);
    float bounce PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Factor on the light that comes from other surfaces, where a picture of it is bound") USUAL(0.0F, 1.0F);
    packed_float3 sky PARAMETER(parameter_unit_one,
        -1.0F,
        1.0F,
        "Direction to the middle of the sky, as long as the share of the light from every side it sends. At length 1 a wall keeps half of that light and a ceiling none");
    float discontinuity PARAMETER(parameter_unit_meter, 0.0F, 1.0e+6F, "Distance between surfaces that hide one another");
    float shadow_bias PARAMETER(parameter_unit_meter, 0.0F, 1.0e+6F, "Distance behind a surface where its shadow starts");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the surfaces under the new lamps");
    uint32_t lamps PARAMETER(parameter_unit_one, 0, shading_most_lamps, "Lamps bound");
    uint32_t rays PARAMETER(parameter_unit_one, 0, imaging_relighting_most_rays, "Rays spread over a lamp that has a size, which soften the edge of its shadow. 0 counts as 1, toward its middle")
        USUAL(1, 16);
} imaging_relighting;

typedef struct SUBJECT(light) imaging_present_light {
    float reach PARAMETER(parameter_unit_short_side, 0.0F, 2.0F, "Distance over which places of one hue are compared. The brightest of them count as fully lit") USUAL(0.1F, 0.6F);
    float likeness PARAMETER(parameter_unit_one, 0.001F, 1.0F, "Difference of hue and chroma over lightness at which two places stop counting as one substance") USUAL(0.03F, 0.12F);
    uint32_t taps PARAMETER(parameter_unit_one, 0, imaging_relighting_most_taps, "Places compared for each pixel, 0 to leave the light unestimated") USUAL(32, 128);
} imaging_present_light;

typedef struct imaging_rig_glow {
    packed_float2 center MEANING("Middle of the glow, from -1 at the left and lower edges to 1 at the right and upper");
    float sharpness MEANING("How fast it falls away from there");
    packed_float3 light;
} imaging_rig_glow;

static_assert(sizeof(imaging_relighting_lamp) == 128U && alignof(imaging_relighting_lamp) == 8U && __builtin_offsetof(imaging_relighting_lamp, range) == 112U);
static_assert(sizeof(imaging_relighting) == 224U && alignof(imaging_relighting) == 4U && __builtin_offsetof(imaging_relighting, level) == 160U);
static_assert(sizeof(imaging_present_light) == 12U && alignof(imaging_present_light) == 4U);
static_assert(sizeof(imaging_rig_glow) == 24U && alignof(imaging_rig_glow) == 4U);

#if defined(__cplusplus) || defined(__METAL_VERSION__)

namespace graphics::imaging {

struct Light_estimate {
    shading_camera_depth depth;
    imaging_present_light comparison;
    uint32_t spacing;
    float discontinuity;
};

static_assert(sizeof(Light_estimate) == 36U && alignof(Light_estimate) == 4U);

}

#endif

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(closed))) imaging_relighting_role : uint32_t {
    imaging_relighting_role_scene MEANING("Linear light with coverage in alpha"),
    imaging_relighting_role_depth MEANING("Distance of each pixel, in the coding the record states"),
    imaging_relighting_role_normals MEANING("Unit vectors in the world. Left out, the slope of the depth gives them"),
    imaging_relighting_role_albedo MEANING("Share of light each surface returns. Left out, the scene over its present light gives it"),
    imaging_relighting_role_light
    MEANING("Light already on the scene, as a share of the full light in each channel, 1 where nothing shades it. Left out, it is estimated, and a caller that asks for it gets the estimate"),
    imaging_relighting_role_hidden MEANING("Share of the light from every side that other surfaces hide, in red"),
    imaging_relighting_role_open MEANING("Unit direction that light still arrives from on the whole, with coverage in alpha. Left out, the way each surface faces"),
    imaging_relighting_role_bounced MEANING("Light that arrives from other surfaces, as a white matte one would show it"),
    imaging_relighting_role_picture
} imaging_relighting_role;

typedef struct imaging_relit_scene {
    imaging_relighting relighting;
    imaging_present_light present MEANING("How the light already there is estimated where the caller supplies none. Two paints of one hue read as light and shade");
    const imaging_relighting_lamp* _Nullable lamps;
} imaging_relit_scene;

typedef struct imaging_rig_picture {
    const shading_light_rig* _Nonnull rig;
    const shading_light_daylight* _Nonnull daylight MEANING("Measured days, which a clear sky reads");
} imaging_rig_picture;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]]
MEANING("Passes that light a scene again from its depth. It starts from the scene and its depth, with normals, albedo, present light, occlusion and bounced light where the caller holds them") RECORD(
    imaging_relighting_role) size_t
    imaging_relight_plan(const imaging_relit_scene* _Nonnull scene, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]]
MEANING("Light of a rig as a picture without a subject: what a surface shows that faces the camera in the middle and turns away to a quarter turn at the edges") RECORD(imaging_relighting_role) size_t
    imaging_rig_picture_plan(const imaging_rig_picture* _Nonnull picture, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif

#else

// --- [TYPES] ---------------------------------------------------------------------------

struct Depth_neighbors {
    float2 before;
    float2 after;

    static auto of(const metal::texture2d<float, metal::access::read> depth, const shading_camera_depth coding, const uint2 pixel) -> Depth_neighbors {
        const auto at = [&](const int2 step) {
            const uint2 place = uint2(int2(pixel) + step);
            return metal::all(place < texture_extent(depth)) ? coding(depth.read(place).r) : INFINITY;
        };
        return {float2(at(int2(-1, 0)), at(int2(0, -1))), float2(at(int2(1, 0)), at(int2(0, 1)))};
    }

    auto gap(const float center, const uint2 extent) const -> float {
        const float2 nearest = metal::select(metal::min(metal::abs(before - center), metal::abs(after - center)), float2(0.0F), extent == 1U);
        return metal::max(nearest.x, nearest.y);
    }

    [[gnu::always_inline]] auto normal(const shading_camera_view& view, const uint2 pixel, const float center, const float3 facing) const -> float3 {
        const float2 at = graphics::shading::sample_position(pixel);
        const auto place = [&](const float2 point, const float meters) { return metal::isfinite(meters) ? float4(world_point(view, point, meters), 1.0F) : float4(0.0F); };
        const float3 own = place(at, center).xyz;
        const auto step = [&](const float2 way, const uint axis) { return safe_normalize(graphics::shading::surface_delta(place(at + way, after[axis]), place(at - way, before[axis]), own)); };
        const float3 crossed = safe_normalize(metal::cross(step(float2(0.0F, 1.0F), 1U), step(float2(1.0F, 0.0F), 0U)));
        return metal::all(crossed == 0.0F) ? facing : metal::faceforward(-crossed, facing, crossed);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto substance(const float3 color) -> float3 {
    const float3 lab = rgb_to_oklab(metal::max(color, 0.0F));
    return float3(lab.x, lab.yz / metal::max(lab.x, 1e-3F));
}

static inline auto same_substance(const float3 first, const float3 second, const float likeness) -> float { return gaussian_weight(metal::length_squared(first.yz - second.yz), likeness); }

#endif
