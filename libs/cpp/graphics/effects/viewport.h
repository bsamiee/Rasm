#pragma once

#ifdef __METAL_VERSION__
#include <simd/matrix_types.h>

#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/viewport/view.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_splat {
    packed_float3 center;
    float opacity;
    packed_float3 axes MEANING("Deviations along three directions, the columns of a root of the covariance")[3];
} shader_splat;

typedef struct shader_splat_projection {
    simd_float4 clip;
    simd_float4 axes;
    simd_float4 color;
} shader_splat_projection;

typedef struct shader_splat_view {
    shading_camera_view camera;
    simd_float3 lower;
    simd_float3 upper;
    float support MEANING("Deviations at which a splat ends");
    float variance MEANING("Squared pixels every splat is widened by");
    uint32_t count;
    uint32_t degree MEANING("Highest band of spherical harmonics");
} shader_splat_view;

static_assert(sizeof(shader_splat) == 52U && alignof(shader_splat) == 4U);
static_assert(sizeof(shader_splat_projection) == 48U && alignof(shader_splat_projection) == 16U);
static_assert(sizeof(shader_splat_view) == 208U && alignof(shader_splat_view) == 16U);
