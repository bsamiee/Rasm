#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#if !defined(__cplusplus) && __STDC_VERSION__ < 202311L
#include <assert.h>
#include <stdalign.h>
#endif
#include <simd/vector_types.h>
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_interface_effect_uniforms {
    simd_float4 parameters;
    simd_float4 timing;
    simd_float4 region;
    simd_float4 radii;
    simd_float4 primary;
    simd_float4 secondary;
    simd_float4 tertiary;
} shader_interface_effect_uniforms;

static_assert(sizeof(shader_interface_effect_uniforms) == 112U, "shader_interface_effect_uniforms size");
static_assert(alignof(shader_interface_effect_uniforms) == 16U, "shader_interface_effect_uniforms alignment");
static_assert(__builtin_offsetof(shader_interface_effect_uniforms, parameters) == 0U, "shader_interface_effect_uniforms.parameters offset");
static_assert(__builtin_offsetof(shader_interface_effect_uniforms, timing) == 16U, "shader_interface_effect_uniforms.timing offset");
static_assert(__builtin_offsetof(shader_interface_effect_uniforms, region) == 32U, "shader_interface_effect_uniforms.region offset");
static_assert(__builtin_offsetof(shader_interface_effect_uniforms, radii) == 48U, "shader_interface_effect_uniforms.radii offset");
static_assert(__builtin_offsetof(shader_interface_effect_uniforms, primary) == 64U, "shader_interface_effect_uniforms.primary offset");
static_assert(__builtin_offsetof(shader_interface_effect_uniforms, secondary) == 80U, "shader_interface_effect_uniforms.secondary offset");
static_assert(__builtin_offsetof(shader_interface_effect_uniforms, tertiary) == 96U, "shader_interface_effect_uniforms.tertiary offset");

#ifdef __METAL_VERSION__

#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto interface_selection_edge(const float2 at, const float distance, const shader_interface_effect_uniforms uniforms) -> float4 {
    const float pixel = uniforms.parameters.w;
    const float dash = metal::max(pixel, uniforms.parameters.y);
    const float phase = (at.x + at.y) * M_SQRT1_2_F - uniforms.parameters.x;
    const float wave = metal::abs(2.0F * metal::fract(phase / (2.0F * dash)) - 1.0F);
    const float stripe = metal::smoothstep(0.5F - 0.5F * pixel / dash, 0.5F + 0.5F * pixel / dash, wave);
    const float band = sdf_aa_stroke(distance, uniforms.parameters.z, pixel);
    return premultiply(metal::mix(uniforms.primary, uniforms.secondary, stripe), band);
}

#endif
