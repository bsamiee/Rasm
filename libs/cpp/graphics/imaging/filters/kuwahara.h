#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../../shading/varying.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { kuwahara_reach = 512, brush_trace_steps = 64, box_reach = 1 << 14 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Canvas_weave_parameters {
    float rotation;
    float pitch_ratio;
    float raised_yarn;
    float recessed_yarn;
    float slub;
    float tooth;
    int32_t seed;
} Canvas_weave_parameters;

typedef struct Kuwahara_finish_parameters {
    float hold;
    float low;
    float high;
    float relief;
    float pitch;
    Canvas_weave_parameters weave;
} Kuwahara_finish_parameters;

typedef struct Box_moments_parameters {
    int32_t reach;
    int32_t across;
    int32_t down;
    uint32_t square_values;
} Box_moments_parameters;

typedef struct Kuwahara_quadrants_parameters {
    int32_t reach;
    Kuwahara_finish_parameters finish;
} Kuwahara_quadrants_parameters;

typedef struct Kuwahara_quadrants_varied_parameters {
    metal_varying_parameters reach;
    Kuwahara_finish_parameters finish;
    uint32_t fractional MEANING("1 to weigh the outer row of a window by the fraction of its reach, 0 to use whole texels");
    uint32_t reserved;
} Kuwahara_quadrants_varied_parameters;

typedef struct Kuwahara_sectors_parameters {
    metal_varying_parameters radius;
    float sharpness;
    float eccentricity;
    Kuwahara_finish_parameters finish;
} Kuwahara_sectors_parameters;

typedef struct Brush_resolve_parameters {
    Kuwahara_finish_parameters finish;
    float impasto MEANING("Stops between the ridges and grooves of the paint");
    float length MEANING("Texels one hair of the brush runs each way");
    float bristle MEANING("Texels between hairs");
} Brush_resolve_parameters;

static_assert(sizeof(Canvas_weave_parameters) == 28U && alignof(Canvas_weave_parameters) == 4U);
static_assert(sizeof(Kuwahara_finish_parameters) == 48U && alignof(Kuwahara_finish_parameters) == 4U);
static_assert(sizeof(Box_moments_parameters) == 16U && alignof(Box_moments_parameters) == 4U);
static_assert(__builtin_offsetof(Box_moments_parameters, reach) == 0U && __builtin_offsetof(Box_moments_parameters, square_values) == 12U);
static_assert(sizeof(Kuwahara_quadrants_parameters) == 52U && alignof(Kuwahara_quadrants_parameters) == 4U);
static_assert(sizeof(Kuwahara_quadrants_varied_parameters) == 72U && alignof(Kuwahara_quadrants_varied_parameters) == 8U);
static_assert(__builtin_offsetof(Kuwahara_quadrants_varied_parameters, reach) == 0U);
static_assert(sizeof(Kuwahara_sectors_parameters) == 72U && alignof(Kuwahara_sectors_parameters) == 8U);
static_assert(__builtin_offsetof(Kuwahara_sectors_parameters, radius) == 0U && __builtin_offsetof(Kuwahara_sectors_parameters, sharpness) == 16U);
static_assert(sizeof(Brush_resolve_parameters) == 60U && alignof(Brush_resolve_parameters) == 4U);
