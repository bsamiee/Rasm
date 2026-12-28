#pragma once

#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { pyramid_tile_levels = 6U, pyramid_tile_threads = 1U << (pyramid_tile_levels - 2U), pyramid_tile_reach = 2U * pyramid_tile_threads - 1U, pyramid_level_slots = 16U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Pyramid_reduction : uint32_t {
    pyramid_reduction_mean,
    pyramid_reduction_least,
    pyramid_reduction_greatest,
    pyramid_reduction_range
} Pyramid_reduction;

typedef enum __attribute__((enum_extensibility(closed))) Pyramid_reading : uint32_t {
    pyramid_reading_picture MEANING("The four lanes as they are. A mean counts infinite light as the greatest a half holds and what is no number as 0"),
    pyramid_reading_stops MEANING("Base-2 logarithm of light in red, premultiplied by its coverage in alpha. Where nothing is lit, coverage is 0"),
    pyramid_reading_range MEANING("Least and greatest in red and green, as a level of an earlier range holds them")
} Pyramid_reading;

typedef enum __attribute__((enum_extensibility(open))) imaging_pyramid_role : uint32_t {
    imaging_pyramid_role_picture,
    imaging_pyramid_role_level MEANING("What the reading takes of the region, at its own size. The 15 roles after it hold levels, each half as wide and as high as the one before")
} imaging_pyramid_role;

typedef struct Imaging_pyramid {
    Pyramid_reduction reduction MEANING("What a texel keeps of those below it: their mean by area, the least, the greatest, or the least and greatest of red in red and green");
    Pyramid_reading reading MEANING("What is taken from the picture");
    float restraint MEANING("Share of its own light by which a texel weighs less in a mean, 0 for the plain mean, 1 to weigh light L by 1 / (1 + L)");
    float ceiling MEANING("Greatest value the format of the levels holds, 65504 for halves, 0 for no limit. A brighter mean is written as that value and counts in full for the levels above it");
    metal_grid_origin origin MEANING("First pixel of the region to reduce");
    metal_grid_origin extent MEANING("Pixels of that region, 0 for all up to the border. Levels hold this extent, halved as often, and nothing beyond it counts");
} Imaging_pyramid;

static_assert(sizeof(Imaging_pyramid) == 32U && alignof(Imaging_pyramid) == 4U);
static_assert(__builtin_offsetof(Imaging_pyramid, origin) == 16U && __builtin_offsetof(Imaging_pyramid, extent) == 24U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
static inline uint32_t pyramid_level_side(const uint32_t side, const uint32_t level) {
    const uint32_t halved = side >> level;
    return halved == 0U ? 1U : halved;
}

[[gnu::nothrow]] MEANING("Pass that writes any levels of a picture, each texel from the exact area it covers") size_t imaging_pyramid_plan(
    const Imaging_pyramid* _Nonnull pyramid, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
