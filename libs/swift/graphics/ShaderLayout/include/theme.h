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

typedef struct rasm_theme_uniforms {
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
} rasm_theme_uniforms;

static_assert(sizeof(rasm_theme_uniforms) == 224U, "sizeof(rasm_theme_uniforms) == 224U");
static_assert(alignof(rasm_theme_uniforms) == 16U, "alignof(rasm_theme_uniforms) == 16U");
static_assert(__builtin_offsetof(rasm_theme_uniforms, canvas) == 0U, "__builtin_offsetof(rasm_theme_uniforms, canvas) == 0U");
static_assert(__builtin_offsetof(rasm_theme_uniforms, surface) == 16U, "__builtin_offsetof(rasm_theme_uniforms, surface) == 16U");
static_assert(__builtin_offsetof(rasm_theme_uniforms, panel) == 32U, "__builtin_offsetof(rasm_theme_uniforms, panel) == 32U");
static_assert(__builtin_offsetof(rasm_theme_uniforms, overlay) == 48U, "__builtin_offsetof(rasm_theme_uniforms, overlay) == 48U");
static_assert(__builtin_offsetof(rasm_theme_uniforms, primary_ink) == 64U, "__builtin_offsetof(rasm_theme_uniforms, primary_ink) == 64U");
static_assert(__builtin_offsetof(rasm_theme_uniforms, secondary_ink) == 80U, "__builtin_offsetof(rasm_theme_uniforms, secondary_ink) == 80U");
static_assert(__builtin_offsetof(rasm_theme_uniforms, muted_ink) == 96U, "__builtin_offsetof(rasm_theme_uniforms, muted_ink) == 96U");
static_assert(__builtin_offsetof(rasm_theme_uniforms, border) == 112U, "__builtin_offsetof(rasm_theme_uniforms, border) == 112U");
static_assert(__builtin_offsetof(rasm_theme_uniforms, border_subtle) == 128U, "__builtin_offsetof(rasm_theme_uniforms, border_subtle) == 128U");
static_assert(__builtin_offsetof(rasm_theme_uniforms, accent) == 144U, "__builtin_offsetof(rasm_theme_uniforms, accent) == 144U");
static_assert(__builtin_offsetof(rasm_theme_uniforms, selection) == 160U, "__builtin_offsetof(rasm_theme_uniforms, selection) == 160U");
static_assert(__builtin_offsetof(rasm_theme_uniforms, scrim) == 176U, "__builtin_offsetof(rasm_theme_uniforms, scrim) == 176U");
static_assert(__builtin_offsetof(rasm_theme_uniforms, shadow) == 192U, "__builtin_offsetof(rasm_theme_uniforms, shadow) == 192U");
static_assert(__builtin_offsetof(rasm_theme_uniforms, corner_radius) == 208U, "__builtin_offsetof(rasm_theme_uniforms, corner_radius) == 208U");
static_assert(__builtin_offsetof(rasm_theme_uniforms, hairline_width) == 212U, "__builtin_offsetof(rasm_theme_uniforms, hairline_width) == 212U");
static_assert(__builtin_offsetof(rasm_theme_uniforms, contrast_scale) == 216U, "__builtin_offsetof(rasm_theme_uniforms, contrast_scale) == 216U");
static_assert(__builtin_offsetof(rasm_theme_uniforms, pixel_scale) == 220U, "__builtin_offsetof(rasm_theme_uniforms, pixel_scale) == 220U");
