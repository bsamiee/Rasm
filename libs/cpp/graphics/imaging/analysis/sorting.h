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

enum { sort_row_texels = 1U << 12U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_row_sort_role : uint32_t {
    imaging_row_sort_role_table MEANING("Table whose rows are sorted, each by itself"),
    imaging_row_sort_role_keys MEANING("Keys of the table, with its extent. The table is its own where absent"),
    imaging_row_sort_role_sorted
} imaging_row_sort_role;

typedef enum __attribute__((enum_extensibility(closed))) Span_place : uint32_t { span_place_outside, span_place_member, span_place_start } Span_place;

typedef struct imaging_row_sort {
    int32_t channel PARAMETER(parameter_unit_one, -4, 4, "Lane of the keys to sort by, counted from 1 and below 0 for the greatest first. 0 for the spans of a table of lines");
} imaging_row_sort;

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

static inline auto float_of(const uint key) -> float {
    constexpr uint sign = uint(1) << (sizeof(uint) * CHAR_BIT - 1U);
    return as_type<float>((key & sign) != 0U ? key ^ sign : 0U - key);
}
#endif
