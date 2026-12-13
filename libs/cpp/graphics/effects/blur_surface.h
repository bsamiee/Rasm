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

typedef struct shader_blur_image_field {
    simd_float4 extent;
    uint32_t fit;
    uint32_t channel;
    float feather;
    uint32_t reserved;
} shader_blur_image_field;

typedef struct shader_surface_blur_uniforms {
    simd_float4 parameters;
    simd_float4 geometry;
    simd_float4 coverage;
    simd_float4 tint;
    shader_blur_image_field radius_field;
    shader_blur_image_field application_mask;
    float pixel_length;
    float taps;
    uint32_t edge;
    uint32_t mode;
    uint32_t source_encoding;
    uint32_t destination_encoding;
    float max_lod;
    uint32_t reserved;
    simd_float2 extent;
} shader_surface_blur_uniforms;

static_assert(sizeof(shader_blur_image_field) == 32U, "blur field size");
static_assert(alignof(shader_blur_image_field) == 16U, "blur field alignment");
static_assert(__builtin_offsetof(shader_blur_image_field, extent) == 0U, "blur field extent");
static_assert(__builtin_offsetof(shader_blur_image_field, fit) == 16U, "blur field fit");
static_assert(__builtin_offsetof(shader_blur_image_field, channel) == 20U, "blur field channel");
static_assert(__builtin_offsetof(shader_blur_image_field, feather) == 24U, "blur field feather");
static_assert(__builtin_offsetof(shader_blur_image_field, reserved) == 28U, "blur field reserved");

static_assert(sizeof(shader_surface_blur_uniforms) == 176U, "surface blur size");
static_assert(alignof(shader_surface_blur_uniforms) == 16U, "surface blur alignment");
static_assert(__builtin_offsetof(shader_surface_blur_uniforms, parameters) == 0U, "surface blur parameters");
static_assert(__builtin_offsetof(shader_surface_blur_uniforms, geometry) == 16U, "surface blur geometry");
static_assert(__builtin_offsetof(shader_surface_blur_uniforms, coverage) == 32U, "surface blur coverage");
static_assert(__builtin_offsetof(shader_surface_blur_uniforms, tint) == 48U, "surface blur tint");
static_assert(__builtin_offsetof(shader_surface_blur_uniforms, radius_field) == 64U, "surface blur radius field");
static_assert(__builtin_offsetof(shader_surface_blur_uniforms, application_mask) == 96U, "surface blur mask");
static_assert(__builtin_offsetof(shader_surface_blur_uniforms, pixel_length) == 128U, "surface blur pixel length");
static_assert(__builtin_offsetof(shader_surface_blur_uniforms, taps) == 132U, "surface blur taps");
static_assert(__builtin_offsetof(shader_surface_blur_uniforms, edge) == 136U, "surface blur edge");
static_assert(__builtin_offsetof(shader_surface_blur_uniforms, mode) == 140U, "surface blur mode");
static_assert(__builtin_offsetof(shader_surface_blur_uniforms, source_encoding) == 144U, "surface blur source encoding");
static_assert(__builtin_offsetof(shader_surface_blur_uniforms, destination_encoding) == 148U, "surface blur destination encoding");
static_assert(__builtin_offsetof(shader_surface_blur_uniforms, max_lod) == 152U, "surface blur maximum LOD");
static_assert(__builtin_offsetof(shader_surface_blur_uniforms, reserved) == 156U, "surface blur reserved");
static_assert(__builtin_offsetof(shader_surface_blur_uniforms, extent) == 160U, "surface blur extent");
