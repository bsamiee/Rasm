#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/camera.h"
#include "graphics/viewport/view.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_splat {
    packed_float3 center PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Middle in the scene");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of what lies behind that its middle covers");
    packed_float3 axes MEANING("Deviations along three directions in meters, the columns of a root of the covariance")[3];
} effect_splat;

typedef struct SUBJECT(form) effect_splats {
    uint32_t capacity SUPPLIED("Splats the buffer holds");
    uint32_t degree PARAMETER(parameter_unit_one, 0, 3, "Highest band of the harmonics, by which a splat changes color with the side it is seen from");
    float variance PARAMETER(
        parameter_unit_one, 0.0F, INFINITY, "Least variance in squared pixels, which keeps thin splats from flickering. Their light stays the same. Below 0.2 the pixel itself blurs as much")
        USUAL(0.2F, 0.5F);
    packed_float3 lower PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Corner of the box outside of which no splat is drawn") SUPPLIED("Lower corner of the scan window");
    packed_float3 upper PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Corner across from it") SUPPLIED("Upper corner of the scan window");
    shading_camera_view view SUPPLIED("Camera the splats are seen by, which the drawing of their sprites takes too");
    viewport_cut cut SUPPLIED("Planes that take a splat away by its middle, as they cut the model beside it");
} effect_splats;

typedef enum __attribute__((enum_extensibility(closed))) effect_splats_role : uint32_t {
    effect_splats_role_splats MEANING("An effect_splat at each place"),
    effect_splats_role_harmonics MEANING("Red, green and blue of each coefficient as half floats, 6 bytes, (degree + 1)² for each splat, band by band from its even color, which lies at 0.5"),
    effect_splats_role_sprites
    MEANING("An effect_sprite for each splat, in their order. One outside the box, taken by the cut or behind the camera has neither light nor cover, and effect_sprites_plan leaves it out")
} effect_splats_role;

static_assert(sizeof(effect_splat) == 52U && alignof(effect_splat) == 4U);
static_assert(sizeof(effect_splats) == 492U && alignof(effect_splats) == 4U && __builtin_offsetof(effect_splats, view) == 36U && __builtin_offsetof(effect_splats, cut) == 196U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET(effect_splats, whole) = {.degree = 3U, .variance = 0.3F, .lower = {-INFINITY, -INFINITY, -INFINITY}, .upper = {INFINITY, INFINITY, INFINITY}};

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Turns Gaussian splats into sprites for effect_sprites_plan, each the ellipse a lens shows of it") RECORD(effect_splats_role) size_t
    effect_splat_sprites_plan(const effect_splats* splats, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
