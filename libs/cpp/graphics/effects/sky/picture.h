#pragma once

#include "air.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef enum __attribute__((enum_extensibility(closed))) effect_sky_role : uint32_t {
    effect_sky_role_picture MEANING("The scene seen through the air, with the sky behind it"),
    effect_sky_role_scene MEANING("Light of the scene, premultiplied, which the caller gives"),
    effect_sky_role_depth MEANING("Depth of the scene, coded as the view states, which the caller gives"),
    effect_sky_role_cover MEANING("Share of the picture the sky shows in, which the caller gives"),
    effect_sky_role_sky MEANING("The sky behind everything, with its bodies"),
    effect_sky_role_air MEANING("Light the air sends from before the scene, and the mean distance it comes from in alpha"),
    effect_sky_role_transmission MEANING("Share of the scene's light that passes the air, and the mean square of that distance in alpha"),
    effect_sky_role_sunlight MEANING("Share of the first body's light that reaches each surface"),
    effect_sky_role_air_depth MEANING("Light lost from a height toward an angle"),
    effect_sky_role_air_scattering MEANING("Light the air sends on many times, by height and angle to a body"),
    effect_sky_role_light MEANING("Light of the clear sky by side and height, one role for each body from here on")
} effect_sky_role;

typedef struct effect_sky_scene {
    effect_sky_air air;
    effect_sky_body bodies[effect_sky_most_bodies];
    uint32_t count PARAMETER(parameter_unit_one, 0, effect_sky_most_bodies, "Suns and moons in the sky");
    uint32_t samples PARAMETER(parameter_unit_one, 1, effect_sky_most_samples, "Steps along a ray through the air") USUAL(16, 48);
    float altitude PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Height of the eye above sea level") USUAL(0.0F, 5000.0F);
    float exposure PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Value of the picture that one candela a square meter takes. 1.27e-5 suits full daylight") USUAL(1.0e-6F, 10.0F);
    metal_depth_view view MEANING("Camera with y up. Its lens states the whole picture, and an equirectangular one gives every direction at once");
    packed_float4 part MEANING("First pixel and size of the piece of that picture this one holds, all 0 for the whole");
    metal_display_encoding encoding MEANING("Encoding of the sky and the finished picture. Everything between them is linear");
    float most PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Greatest value the picture holds. 65504 for halves, which dims the disc of the sun");
} effect_sky_scene;

typedef struct effect_sky_lens {
    metal_depth_view view;
    packed_float2 corner MEANING("Pixel of the whole picture at the corner of this one");
    packed_float2 pitch MEANING("Pixels of the whole picture along one of this one");
    metal_display_encoding encoding;
    float most MEANING("Greatest value the target holds");
} effect_sky_lens;

static_assert(sizeof(effect_sky_scene) == 924U && alignof(effect_sky_scene) == 4U && __builtin_offsetof(effect_sky_scene, view) == 724U);
static_assert(sizeof(effect_sky_lens) == 200U && alignof(effect_sky_lens) == 4U && __builtin_offsetof(effect_sky_lens, corner) == 176U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Passes that draw a sky, in the form of scheduling_plan. Answers the bytes the plan takes, 0 for a scene it cannot draw")
size_t effect_sky_plan(const effect_sky_scene* _Nonnull scene, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

struct Sky_place {
    float2 at;
    float2 pitch;
    metal_camera_parameters camera;

    static auto in(const constant effect_sky_lens& lens, const uint2 position) -> Sky_place {
        const float2 pitch(lens.pitch);
        return {metal::fma(shading::sample_position(position), pitch, float2(lens.corner)) - float2(lens.view.jitter), pitch, lens.view.camera};
    }

    auto ray(const float2 offset = float2(0.0F)) const -> Ray { return world_ray(camera, metal::fma(offset, pitch, at)); }
};

#endif
