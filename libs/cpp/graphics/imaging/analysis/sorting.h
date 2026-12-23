#pragma once

#include "../../shading/hash.h"
#include "../../shading/primitives.h"
#include "../color/grading.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { image_row_sort_threads = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Spans_parameters {
    packed_float3 axis;
    Grading_style_parameters style;
    packed_float3 luminance;
    float low;
    float high;
    uint32_t descending;
    float jitter;
    metal_seed_parameters seed;
} Spans_parameters;

typedef struct Row_sort_stage {
    uint32_t block;
    uint32_t step;
    uint32_t last;
} Row_sort_stage;

static_assert(sizeof(Spans_parameters) == 136U && alignof(Spans_parameters) == 4U);
static_assert(sizeof(Row_sort_stage) == 12U && alignof(Row_sort_stage) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto ordered_float(const float value) -> uint {
    constexpr uint sign = uint(1) << (sizeof(uint) * 8U - 1U);
    const uint bits = as_type<uint>(value);
    return (bits & sign) != 0U ? 0U - bits : bits | sign;
}

static inline auto compare_high(const uint column, const uint block, const uint gap) -> bool { return ((column & block) == 0U) == ((column & gap) == 0U); }
#endif
