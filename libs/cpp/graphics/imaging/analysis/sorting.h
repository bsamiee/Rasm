#pragma once

#include "../../shading/hash.h"
#include "../../shading/primitives.h"
#include "../color/grading.h"

// --- [MODELS] --------------------------------------------------------------------------

enum { image_row_sort_threads = 256 };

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
