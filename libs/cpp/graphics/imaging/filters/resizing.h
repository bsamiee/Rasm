#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_resizing_role : uint32_t { imaging_resizing_role_picture, imaging_resizing_role_resized } imaging_resizing_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_resampling_filter : uint32_t {
    imaging_resampling_filter_box MEANING("Mean of the area under a pixel. Texels made larger stand as blocks with even borders"),
    imaging_resampling_filter_nearest MEANING("Texel under the middle of a pixel, for identities and other numbers that never mix"),
    imaging_resampling_filter_linear,
    imaging_resampling_filter_cubic MEANING("Family of Mitchell and Netravali, by softness and overshoot"),
    imaging_resampling_filter_lanczos
} imaging_resampling_filter;

typedef enum __attribute__((enum_extensibility(closed))) imaging_orientation : uint32_t {
    imaging_orientation_up MEANING("The first row on top and the first column at the left, as the result has them"),
    imaging_orientation_up_mirrored MEANING("The first column at the right"),
    imaging_orientation_down MEANING("Upside down"),
    imaging_orientation_down_mirrored MEANING("The first row at the bottom"),
    imaging_orientation_left_mirrored MEANING("The first row at the left and the first column on top, so that the result has the rows and columns exchanged"),
    imaging_orientation_right MEANING("The first row at the right and the first column on top. The result is turned a quarter clockwise"),
    imaging_orientation_right_mirrored MEANING("The first row at the right and the first column at the bottom"),
    imaging_orientation_left MEANING("The first row at the left and the first column at the bottom. The result is turned a quarter counterclockwise")
} imaging_orientation;

typedef struct imaging_resampling {
    imaging_resampling_filter filter;
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "B of a cubic. 1 with no overshoot is the B-spline, which passes beside the texels it joins");
    float overshoot PARAMETER(parameter_unit_one, 0.0F, 1.0F, "C of a cubic, by which it runs past an edge and looks sharper. 0.5 with no softness is the curve of Catmull and Rom");
    uint32_t lobes PARAMETER(parameter_unit_one, 1, shading_sampling_limit_reach, "Lobes of a Lanczos filter to each side. More hold finer detail and ring farther from an edge") USUAL(2, 4);
} imaging_resampling;

typedef struct SUBJECT(quality) imaging_resizing {
    uint32_t columns MEANING("Texels across the picture given");
    uint32_t rows;
    shading_sample_region region
        MEANING("Texels the whole result shows, all 0 for every one. Where the picture given is a part of a larger one, the region is that one and reaches past the texels at hand. "
                "Nothing lies there where the sides are black, so a picture can stand within a wider frame, and its own edge goes on there otherwise");
    shading_kernel_origin origin SUPPLIED("First pixel of the result in the whole one, for a part of it");
    shading_kernel_origin whole SUPPLIED("Pixels of the whole result, 0 where the result is all of it");
    imaging_resampling shrinking MEANING("Along an axis with more texels than pixels. The filter widens with them, so that each texel counts");
    imaging_resampling growing MEANING("Along an axis with fewer texels than pixels");
    shading_texture_wrap across MEANING("What lies beyond the sides of the region");
    shading_texture_wrap down;
    shading_color_pixel pixels MEANING("How both pictures hold color. It is averaged as light, and a texel without coverage adds none");
    uint32_t numbers MEANING("1 where the four lanes are numbers of their own, as in a table, a field or a light that covers nothing, so that no encoding or coverage counts");
    imaging_orientation orientation MEANING("Where the first row and column of the picture given lie in the result, by the eight cases of Exif, which count from 1");
} imaging_resizing;

static_assert(sizeof(imaging_resampling) == 16U && alignof(imaging_resampling) == 4U);
static_assert(sizeof(imaging_resizing) == 96U && alignof(imaging_resizing) == 4U && __builtin_offsetof(imaging_resizing, shrinking) == 40U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]]
MEANING("Passes that bring a picture to any size. A window of the result holds the same bits as the whole of it, drawn from the texels imaging_resizing_source names. The plan of a result "
        "that is turned or mirrored says that all of the picture decides it, as those texels lie elsewhere than the window") size_t
imaging_resizing_plan(const imaging_resizing* _Nonnull resizing, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Texels of the picture given that a part of the result reads, by the origin and the whole of the record and the pixels of the part. It lies elsewhere than the part where the "
                         "result is turned or "
                         "mirrored. imaging_resizing_over then draws the part from those texels alone") shading_sample_region
imaging_resizing_source(const imaging_resizing* _Nonnull resizing, uint32_t width, uint32_t height);

static inline imaging_resizing imaging_resizing_over(const imaging_resizing resizing, const shading_sample_region source) {
    const shading_sample_region stated = resizing.region;
    const bool everything = stated.left == 0 && stated.top == 0 && stated.right == 0 && stated.bottom == 0;
    const int32_t right = everything ? STATIC_CAST(int32_t, resizing.columns) : stated.right;
    const int32_t bottom = everything ? STATIC_CAST(int32_t, resizing.rows) : stated.bottom;
    const shading_sample_region region = {.left = stated.left - source.left, .top = stated.top - source.top, .right = right - source.left, .bottom = bottom - source.top};
    imaging_resizing over = resizing;
    over.columns = STATIC_CAST(uint32_t, source.right - source.left);
    over.rows = STATIC_CAST(uint32_t, source.bottom - source.top);
    over.region = region;
    return over;
}

#ifdef __cplusplus
}
#endif
#endif
