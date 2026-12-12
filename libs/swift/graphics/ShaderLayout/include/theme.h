#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#if !defined(__cplusplus) && __STDC_VERSION__ < 202311L
#include <assert.h>
#include <stdalign.h>
#endif
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_theme_uniforms {
    simd_float4 canvas;
    simd_float4 surface;
    simd_float4 panel;
    simd_float4 overlay;
    simd_float4 primary_ink;
    simd_float4 secondary_ink;
    simd_float4 muted_ink;
    simd_float4 border;
    simd_float4 border_subtle;
    simd_float4 accent;
    simd_float4 selection;
    simd_float4 scrim;
    simd_float4 shadow;
    float corner_radius;
    float hairline_width;
    float contrast_scale;
    float pixel_scale;
} shader_theme_uniforms;

static_assert(sizeof(shader_theme_uniforms) == 224U, "shader_theme_uniforms size");
static_assert(alignof(shader_theme_uniforms) == 16U, "shader_theme_uniforms alignment");
static_assert(__builtin_offsetof(shader_theme_uniforms, canvas) == 0U, "shader_theme_uniforms.canvas offset");
static_assert(__builtin_offsetof(shader_theme_uniforms, surface) == 16U, "shader_theme_uniforms.surface offset");
static_assert(__builtin_offsetof(shader_theme_uniforms, panel) == 32U, "shader_theme_uniforms.panel offset");
static_assert(__builtin_offsetof(shader_theme_uniforms, overlay) == 48U, "shader_theme_uniforms.overlay offset");
static_assert(__builtin_offsetof(shader_theme_uniforms, primary_ink) == 64U, "shader_theme_uniforms.primary_ink offset");
static_assert(__builtin_offsetof(shader_theme_uniforms, secondary_ink) == 80U, "shader_theme_uniforms.secondary_ink offset");
static_assert(__builtin_offsetof(shader_theme_uniforms, muted_ink) == 96U, "shader_theme_uniforms.muted_ink offset");
static_assert(__builtin_offsetof(shader_theme_uniforms, border) == 112U, "shader_theme_uniforms.border offset");
static_assert(__builtin_offsetof(shader_theme_uniforms, border_subtle) == 128U, "shader_theme_uniforms.border_subtle offset");
static_assert(__builtin_offsetof(shader_theme_uniforms, accent) == 144U, "shader_theme_uniforms.accent offset");
static_assert(__builtin_offsetof(shader_theme_uniforms, selection) == 160U, "shader_theme_uniforms.selection offset");
static_assert(__builtin_offsetof(shader_theme_uniforms, scrim) == 176U, "shader_theme_uniforms.scrim offset");
static_assert(__builtin_offsetof(shader_theme_uniforms, shadow) == 192U, "shader_theme_uniforms.shadow offset");
static_assert(__builtin_offsetof(shader_theme_uniforms, corner_radius) == 208U, "shader_theme_uniforms.corner_radius offset");
static_assert(__builtin_offsetof(shader_theme_uniforms, hairline_width) == 212U, "shader_theme_uniforms.hairline_width offset");
static_assert(__builtin_offsetof(shader_theme_uniforms, contrast_scale) == 216U, "shader_theme_uniforms.contrast_scale offset");
static_assert(__builtin_offsetof(shader_theme_uniforms, pixel_scale) == 220U, "shader_theme_uniforms.pixel_scale offset");
