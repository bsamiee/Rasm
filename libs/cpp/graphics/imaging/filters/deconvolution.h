#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { imaging_deconvolution_most_taps = 255U, imaging_deconvolution_most_rounds = 16U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_deconvolution_role : uint32_t {
    imaging_deconvolution_role_picture MEANING("The blurred picture in linear light, premultiplied"),
    imaging_deconvolution_role_spread MEANING(
        "Where the light of one pixel landed, in red, green and blue: the blur of a lens at that focus, or the path of a shake. Each lane counts by its share of its own sum"),
    imaging_deconvolution_role_filter MEANING("Transform of the filter that restores, for every picture of one size with this spread"),
    imaging_deconvolution_role_spectrum MEANING("Transform of the spread, read where light was clipped"),
    imaging_deconvolution_role_restored
} imaging_deconvolution_role;

typedef struct imaging_restoring_filter {
    uint32_t width PARAMETER("px", 1, imaging_deconvolution_most_taps, "Columns of the spread. The pixel itself stands on column width / 2");
    uint32_t height PARAMETER("px", 1, imaging_deconvolution_most_taps, "Rows of the spread. The pixel itself stands on row height / 2");
    float noise PARAMETER(parameter_unit_one, 0.000001F, 1.0F, "Power of the noise against that of the picture. Detail the spread passed more weakly than this stays blurred") USUAL(0.001F, 0.01F);
    float smoothness PARAMETER(
        parameter_unit_one, 0.0F, 1000.0F, "Times the noise counts more at one cycle for each pixel, by the square of the frequency, as pictures hold less fine detail than coarse") USUAL(0.0F, 60.0F);
} imaging_restoring_filter;

typedef struct imaging_deconvolution {
    imaging_restoring_filter filter;
    float overshoot PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Times the range of light within the spread by which a restored pixel may pass it. 0 leaves no ringing and keeps points of light dim")
        USUAL(0.1F, 1.0F);
    float clipping MEANING("Light at which a channel stopped recording, infinite where none did. From there up a pixel states only the least it may have been");
    uint32_t rounds PARAMETER(parameter_unit_one, 1, imaging_deconvolution_most_rounds, "Rounds in which clipped light is estimated from what it spread over its surroundings. 1 takes it as recorded")
        USUAL(3, 5);
    metal_wrap_mode_code across MEANING("What lies beyond the sides of the picture");
    metal_wrap_mode_code down;
} imaging_deconvolution;

static_assert(sizeof(imaging_restoring_filter) == 16U && alignof(imaging_restoring_filter) == 4U);
static_assert(sizeof(imaging_deconvolution) == 36U && alignof(imaging_deconvolution) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] size_t imaging_deconvolution_plan(
    const imaging_deconvolution* _Nonnull deconvolution, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
