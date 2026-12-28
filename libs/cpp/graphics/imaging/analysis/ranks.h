#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_ranks_limit = 1U << 8U, imaging_ranks_digits = 1U << 8U, imaging_ranks_digit_bits = 8U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum imaging_ranks_role : uint32_t {
    imaging_ranks_role_quantities MEANING("Values in red, green and blue. A pixel counts where its alpha is above 0"),
    imaging_ranks_role_table MEANING("One row with a texel for each share: the value or the color found there, and the number of pixels ranked in alpha")
} imaging_ranks_role;

typedef enum imaging_ranks_order : uint32_t { imaging_ranks_order_red MEANING("Pixels rank by red"), imaging_ranks_order_greatest MEANING("Pixels rank by their greatest lane") } imaging_ranks_order;

typedef enum imaging_normal_scores_role : uint32_t {
    imaging_normal_scores_role_picture,
    imaging_normal_scores_role_scores MEANING("For each pixel, the value of a normal distribution at the place it holds among all of them, lane by lane. The fourth lane ranks the light")
} imaging_normal_scores_role;

#ifndef __METAL_VERSION__
typedef struct imaging_ranks {
    const float* _Nonnull shares MEANING("Shares of the ranked pixels, from 0 for the least to 1 for the greatest");
    size_t count;
    imaging_ranks_order order;
    uint32_t colors MEANING("1 for the whole color of the pixel at each share, 0 for the value it ranks by");
} imaging_ranks;
#endif

typedef struct imaging_normal_scoring {
    packed_float3 light MEANING("Shares of red, green and blue in the light of a pixel");
} imaging_normal_scoring;

typedef struct imaging_ranks_share {
    float share;
    uint32_t column MEANING("Texel of the table it goes to");
} imaging_ranks_share;

typedef struct imaging_ranks_turn {
    uint32_t count MEANING("Shares looked for");
    uint32_t shift MEANING("Lowest bit of the digit of the keys this turn finds, from the highest digit down");
    imaging_ranks_order order;
} imaging_ranks_turn;

typedef struct imaging_ranks_found {
    uint32_t key MEANING("Digits found so far. They rise with the share");
    uint32_t before MEANING("Pixels alike in those digits that rank before the one looked for");
    uint32_t total MEANING("Pixels ranked");
} imaging_ranks_found;

typedef struct imaging_scored_lane {
    packed_float3 weights MEANING("Lane scored, as shares of red, green and blue");
    uint32_t lane MEANING("Lane of the scores it goes to");
    uint32_t count MEANING("Pixels of the picture");
} imaging_scored_lane;

static_assert(sizeof(imaging_normal_scoring) == 12U && sizeof(imaging_ranks_share) == 8U && sizeof(imaging_ranks_turn) == 12U && sizeof(imaging_ranks_found) == 12U);
static_assert(sizeof(imaging_scored_lane) == 20U && alignof(imaging_scored_lane) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] size_t imaging_ranks_plan(
    const imaging_ranks* _Nonnull ranks, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] size_t imaging_normal_scores_plan(
    const imaging_normal_scoring* _Nonnull scoring, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
