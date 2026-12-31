#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum {
    imaging_pyramid_tile_levels = 6U,
    imaging_pyramid_tile_threads = 1U << (imaging_pyramid_tile_levels - 2U),
    imaging_pyramid_tile_reach = 2U * imaging_pyramid_tile_threads - 1U,
    imaging_pyramid_level_slots = 16U
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_pyramid_reduction : uint32_t {
    imaging_pyramid_reduction_mean,
    imaging_pyramid_reduction_least,
    imaging_pyramid_reduction_greatest,
    imaging_pyramid_reduction_range
} imaging_pyramid_reduction;

typedef enum __attribute__((enum_extensibility(closed))) imaging_pyramid_reading : uint32_t {
    imaging_pyramid_reading_picture MEANING("The four lanes as they are. A mean counts infinite light as the greatest a half holds and what is no number as 0"),
    imaging_pyramid_reading_stops MEANING("Base-2 logarithm of light in red, premultiplied by its coverage in alpha. Where nothing is lit, coverage is 0"),
    imaging_pyramid_reading_range MEANING("Least and greatest in red and green, as a level of an earlier range holds them")
} imaging_pyramid_reading;

typedef enum __attribute__((enum_extensibility(open))) imaging_pyramid_role : uint32_t {
    imaging_pyramid_role_picture,
    imaging_pyramid_role_level MEANING("What the reading takes of the region, at its own size. The 15 roles after it hold levels, each half as wide and as high as the one before")
} imaging_pyramid_role;

typedef struct imaging_pyramid {
    imaging_pyramid_reduction reduction MEANING("What a texel keeps of those below it: their mean by area, the least, the greatest, or the least and greatest of red in red and green");
    imaging_pyramid_reading reading MEANING("What is taken from the picture");
    float restraint PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Share of its own light by which a texel weighs less in a mean, 0 for the plain mean, 1 to weigh light L by 1 / (1 + L)")
        USUAL(0.0F, 1.0F);
    float ceiling PARAMETER(parameter_unit_one,
        0.0F,
        __FLT_MAX__,
        "Greatest value the format of the levels holds, 65504 for halves, 0 for no limit. A brighter mean is written as that value and counts in full for the levels above it");
    shading_sample_region region MEANING("Pixels to reduce, all 0 for every one. Levels hold the size of this region, halved as often, and nothing beyond it counts");
} imaging_pyramid;

static_assert(sizeof(imaging_pyramid) == 32U && alignof(imaging_pyramid) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

[[gnu::nothrow]] MEANING("Pass that writes any levels of a picture, each texel from the exact area it covers") size_t imaging_pyramid_plan(
    const imaging_pyramid* _Nonnull pyramid, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
