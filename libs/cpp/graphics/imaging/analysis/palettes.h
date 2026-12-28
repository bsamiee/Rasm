#pragma once

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_palette_limit = 1U << 8U, imaging_palette_turn_limit = 1U << 6U, imaging_palette_lanes = 6U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum imaging_palette_role : uint32_t {
    imaging_palette_role_quantities MEANING("Colors in red, green and blue, each counting by its alpha"),
    imaging_palette_role_palette MEANING(
        "Two rows with a texel for each color. The first holds the color and its share of the picture, the second the middle of its pixels across and down, in shares of the "
        "picture, and their weight in alpha"),
    imaging_palette_role_entries MEANING("The colors alone, opaque, to paint a picture in. One that no pixel took is the color most of them took"),
    imaging_palette_role_labels MEANING("For each pixel the place of its color in the palette and its own place in shares of the picture, below 0 in red where it does not count")
} imaging_palette_role;

typedef struct imaging_palette {
    uint32_t count PARAMETER(parameter_unit_one, 1U, imaging_palette_limit, "Colors to find");
    uint32_t turns PARAMETER(parameter_unit_one, 1U, imaging_palette_turn_limit, "Times each color moves to the mean of the pixels nearest it. It starts from the pixels at even steps of light")
        USUAL(8U, 24U);
    uint32_t samples MEANING("Most pixels looked at, spread evenly over the picture, 0 for all");
    uint32_t perceived MEANING("1 to compare colors as they are seen, in Oklab, 0 to compare them as they are stored");
    metal_working_gamut gamut MEANING("Primaries of the linear light the colors are seen in");
} imaging_palette;

typedef struct imaging_palette_sums {
    uint32_t words MEANING("Low and high word of red, green, blue, the place across and down, and the weight, in steps of 2^-19")[imaging_palette_lanes][2];
} imaging_palette_sums;

static_assert(sizeof(imaging_palette_sums) == 48U && alignof(imaging_palette_sums) == 4U);
static_assert(__builtin_offsetof(imaging_palette, gamut) == 16U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] size_t imaging_palette_plan(
    const imaging_palette* _Nonnull palette, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
