#pragma once

#include "../../shading/primitives.h"
#include "../../shading/projections.h"
#include "../../shading/varying.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Outline_claim {
    uint32_t first;
} Outline_claim;

typedef struct Jump_flood {
    int32_t step;
} Jump_flood;

typedef struct Outlines_parameters {
    metal_varying_parameters pixels;
    float alignment;
    uint32_t first;
    uint32_t has_taper;
    float near;
    uint32_t has_world;
    float meters;
    metal_camera_parameters camera;
    float wobble;
    float breaks;
    float spacing;
    int32_t seed;
} Outlines_parameters;

typedef struct Outlines_identity_parameters {
    uint32_t first;
} Outlines_identity_parameters;

typedef struct Outlines_crease_parameters {
    uint32_t first;
    float cosine;
} Outlines_crease_parameters;

typedef struct Outlines_silhouette_parameters {
    uint32_t first;
    float step_squared;
    uint32_t orthographic;
} Outlines_silhouette_parameters;

static_assert(sizeof(Outline_claim) == 4U && alignof(Outline_claim) == 4U);
static_assert(sizeof(Jump_flood) == 4U && alignof(Jump_flood) == 4U);
static_assert(sizeof(Outlines_parameters) == 208U && alignof(Outlines_parameters) == 8U);
static_assert(__builtin_offsetof(Outlines_parameters, pixels) == 0U && __builtin_offsetof(Outlines_parameters, alignment) == 16U);
static_assert(__builtin_offsetof(Outlines_parameters, camera) == 40U);
static_assert(sizeof(Outlines_identity_parameters) == 4U && alignof(Outlines_identity_parameters) == 4U);
static_assert(sizeof(Outlines_crease_parameters) == 8U && alignof(Outlines_crease_parameters) == 4U);
static_assert(sizeof(Outlines_silhouette_parameters) == 12U && alignof(Outlines_silhouette_parameters) == 4U);
