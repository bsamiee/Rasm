#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct InterfaceEffectUniforms {
    simd_float4 parameters;
    simd_float4 timing;
    simd_float4 region;
    simd_float4 radii;
    simd_float4 primary;
    simd_float4 secondary;
    simd_float4 tertiary;
} InterfaceEffectUniforms;

#ifdef __cplusplus
static_assert(sizeof(InterfaceEffectUniforms) == 112U);
static_assert(alignof(InterfaceEffectUniforms) == 16U);
#else
_Static_assert(sizeof(InterfaceEffectUniforms) == 112U, "InterfaceEffectUniforms size");
_Static_assert(__alignof__(InterfaceEffectUniforms) == 16U, "InterfaceEffectUniforms alignment");
#endif

#ifdef __METAL_VERSION__

#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto interface_selection_edge(const float2 at, const float distance, const InterfaceEffectUniforms uniforms) -> float4 {
    const float pixel = uniforms.parameters.w;
    const float dash = metal::max(pixel, uniforms.parameters.y);
    const float phase = (at.x + at.y) * M_SQRT1_2_F - uniforms.parameters.x;
    const float wave = metal::abs(2.0F * metal::fract(phase / (2.0F * dash)) - 1.0F);
    const float stripe = metal::smoothstep(0.5F - 0.5F * pixel / dash, 0.5F + 0.5F * pixel / dash, wave);
    const float band = sdf_aa_stroke(distance, uniforms.parameters.z, pixel);
    return premultiply(metal::mix(uniforms.primary, uniforms.secondary, stripe), band);
}

#endif
