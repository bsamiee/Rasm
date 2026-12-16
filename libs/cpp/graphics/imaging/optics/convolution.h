#pragma once

#include "../../shading/primitives.h"
#include "../../shading/sampling.h"
#include "edges.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Convolution {
    uint32_t width;
    uint32_t height;
    int32_t origin_x;
    int32_t origin_y;
    metal_wrap_mode_code across;
    metal_wrap_mode_code down;
} Convolution;

typedef struct Convolution_edges {
    Convolution window;
    Edge_response_parameters response;
    uint32_t count;
} Convolution_edges;

static_assert(sizeof(Convolution) == 24U && alignof(Convolution) == 4U);
static_assert(sizeof(Convolution_edges) == 36U && alignof(Convolution_edges) == 4U);
static_assert(__builtin_offsetof(Convolution, origin_x) == 8U && __builtin_offsetof(Convolution, across) == 16U);
static_assert(__builtin_offsetof(Convolution_edges, response) == 24U && __builtin_offsetof(Convolution_edges, count) == 32U);
