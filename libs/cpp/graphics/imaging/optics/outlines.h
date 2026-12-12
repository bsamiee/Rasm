#pragma once

#include "../../shading/primitives.h"
#include "../../shading/projections.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Outline_disparity {
    uint32_t orthographic;
} Outline_disparity;

typedef struct Outline_claim {
    uint32_t first;
} Outline_claim;

typedef struct Jump_flood {
    int32_t step;
} Jump_flood;

typedef struct Outlines_parameters {
    float alignment;
    uint32_t first;
    float pixels;
    uint32_t has_taper;
    float near;
    uint32_t has_world;
    float meters;
    rasm_metal_camera_parameters camera;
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
} Outlines_silhouette_parameters;

typedef struct Outlines_silhouette_fused_parameters {
    Outlines_silhouette_parameters marking;
    uint32_t orthographic;
} Outlines_silhouette_fused_parameters;

static_assert(sizeof(Outlines_silhouette_fused_parameters) == 12U, "Outlines_silhouette_fused_parameters size");
