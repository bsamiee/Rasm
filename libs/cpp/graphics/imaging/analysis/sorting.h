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

enum { imaging_sort_row_texels = 1U << 12U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_row_sort_role : uint32_t {
    imaging_row_sort_role_table MEANING("Table whose rows are sorted, each by itself"),
    imaging_row_sort_role_keys MEANING("Keys of the table, with its extent. The table is its own where absent"),
    imaging_row_sort_role_sorted
} imaging_row_sort_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_span_place : uint32_t { imaging_span_place_outside, imaging_span_place_member, imaging_span_place_start } imaging_span_place;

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
#endif
