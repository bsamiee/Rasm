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

enum { sort_row_texels = 1U << 12U, radix_digits = 1U << 8U, radix_threads = 1U << 8U, radix_block = 1U << 12U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_row_sort_role : uint32_t {
    imaging_row_sort_role_table MEANING("Table whose rows are sorted, each by itself"),
    imaging_row_sort_role_keys MEANING("Keys of the table, with its extent. The table is its own where absent"),
    imaging_row_sort_role_sorted
} imaging_row_sort_role;

typedef enum __attribute__((enum_extensibility(closed))) Span_place : uint32_t { span_place_outside, span_place_member, span_place_start } Span_place;

typedef struct imaging_row_sort {
    int32_t channel MEANING("Lane of the keys to sort by, counted from 1 and below 0 for the greatest first. 0 for the spans of a table of lines");
} imaging_row_sort;

typedef struct Radix_pass {
    uint32_t count MEANING("Pairs of a key and a value to sort");
    uint32_t shift MEANING("Lowest bit of the digit this pass sorts by: 0, 8, 16, then 24");
    uint32_t descending;
} Radix_pass;

static_assert(sizeof(Radix_pass) == 12U && alignof(Radix_pass) == 4U);
static_assert(sizeof(imaging_row_sort) == 4U && alignof(imaging_row_sort) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] size_t imaging_row_sort_plan(
    const imaging_row_sort* _Nonnull sort, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else

// --- [KEYS]

static inline auto ordered_float(const float value) -> uint {
    constexpr uint sign = uint(1) << (sizeof(uint) * CHAR_BIT - 1U);
    const uint bits = as_type<uint>(value);
    return (bits & sign) != 0U ? 0U - bits : bits | sign;
}

static inline auto span_key(const float metric, const float low, const float high, const bool descending) -> float4 {
    const bool wrapped = low > high;
    const bool2 within(metric >= low, metric <= high);
    const bool member = wrapped ? metal::any(within) : metal::all(within);
    return metal::isfinite(metric) ? float4(descending ? -metric : metric, float(member ? span_place_member : span_place_outside), float(wrapped && within.x == descending), 0.0F) : float4(0.0F);
}

static inline auto radix_digit(const Radix_pass pass, const uint key) -> uint { return (pass.descending != 0U ? ~key : key) >> pass.shift & (radix_digits - 1U); }

static inline auto radix_blocks(const Radix_pass pass) -> uint { return (pass.count + radix_block - 1U) / radix_block; }
#endif
