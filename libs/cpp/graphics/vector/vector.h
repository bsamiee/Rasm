#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "../shading/blend.h"
#include "../shading/fields.h"
#include "bezier.h"
#else
#if !defined(__cplusplus) && __STDC_VERSION__ < 202311L
#include <assert.h>
#include <stdalign.h>
#endif
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_vector_fill_rule : uint16_t {
    rasm_vector_fill_rule_non_zero = 0U,
    rasm_vector_fill_rule_even_odd = 1U,
} rasm_vector_fill_rule;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_vector_tile_uniforms {
    simd_float4 background_color;
    uint32_t viewport_width;
    uint32_t viewport_height;
    uint32_t tile_size;
    uint32_t primitive_count;
} rasm_vector_tile_uniforms;

typedef struct rasm_vector_primitive {
    simd_float4 bounds;
    simd_float4 fill_color;
    simd_float4 stroke_color;
    uint32_t molecule_offset;
    uint32_t quad_count;
    float stroke_width;
    rasm_vector_fill_rule fill_rule;
    uint16_t blend_mode;
} rasm_vector_primitive;

typedef struct rasm_vector_clip {
    simd_float4 bounds;
    uint32_t molecule_offset;
    uint32_t quad_count;
    rasm_vector_fill_rule fill_rule;
    float opacity;
} rasm_vector_clip;

typedef struct rasm_vector_clip_span {
    uint32_t offset;
    uint32_t count;
} rasm_vector_clip_span;

typedef struct rasm_vector_tile_bin {
    uint32_t offset;
    uint32_t count;
} rasm_vector_tile_bin;

static_assert(sizeof(rasm_vector_tile_uniforms) == 32U, "rasm_vector_tile_uniforms size");
static_assert(alignof(rasm_vector_tile_uniforms) == 16U, "rasm_vector_tile_uniforms alignment");
static_assert(__builtin_offsetof(rasm_vector_tile_uniforms, background_color) == 0U, "rasm_vector_tile_uniforms.background_color offset");
static_assert(__builtin_offsetof(rasm_vector_tile_uniforms, viewport_width) == 16U, "rasm_vector_tile_uniforms.viewport_width offset");
static_assert(__builtin_offsetof(rasm_vector_tile_uniforms, viewport_height) == 20U, "rasm_vector_tile_uniforms.viewport_height offset");
static_assert(__builtin_offsetof(rasm_vector_tile_uniforms, tile_size) == 24U, "rasm_vector_tile_uniforms.tile_size offset");
static_assert(__builtin_offsetof(rasm_vector_tile_uniforms, primitive_count) == 28U, "rasm_vector_tile_uniforms.primitive_count offset");
static_assert(sizeof(rasm_vector_primitive) == 64U, "rasm_vector_primitive size");
static_assert(alignof(rasm_vector_primitive) == 16U, "rasm_vector_primitive alignment");
static_assert(__builtin_offsetof(rasm_vector_primitive, bounds) == 0U, "rasm_vector_primitive.bounds offset");
static_assert(__builtin_offsetof(rasm_vector_primitive, fill_color) == 16U, "rasm_vector_primitive.fill_color offset");
static_assert(__builtin_offsetof(rasm_vector_primitive, stroke_color) == 32U, "rasm_vector_primitive.stroke_color offset");
static_assert(__builtin_offsetof(rasm_vector_primitive, molecule_offset) == 48U, "rasm_vector_primitive.molecule_offset offset");
static_assert(__builtin_offsetof(rasm_vector_primitive, quad_count) == 52U, "rasm_vector_primitive.quad_count offset");
static_assert(__builtin_offsetof(rasm_vector_primitive, stroke_width) == 56U, "rasm_vector_primitive.stroke_width offset");
static_assert(__builtin_offsetof(rasm_vector_primitive, fill_rule) == 60U, "rasm_vector_primitive.fill_rule offset");
static_assert(__builtin_offsetof(rasm_vector_primitive, blend_mode) == 62U, "rasm_vector_primitive.blend_mode offset");
static_assert(sizeof(rasm_vector_clip) == 32U, "rasm_vector_clip size");
static_assert(alignof(rasm_vector_clip) == 16U, "rasm_vector_clip alignment");
static_assert(__builtin_offsetof(rasm_vector_clip, bounds) == 0U, "rasm_vector_clip.bounds offset");
static_assert(__builtin_offsetof(rasm_vector_clip, molecule_offset) == 16U, "rasm_vector_clip.molecule_offset offset");
static_assert(__builtin_offsetof(rasm_vector_clip, quad_count) == 20U, "rasm_vector_clip.quad_count offset");
static_assert(__builtin_offsetof(rasm_vector_clip, fill_rule) == 24U, "rasm_vector_clip.fill_rule offset");
static_assert(__builtin_offsetof(rasm_vector_clip, opacity) == 28U, "rasm_vector_clip.opacity offset");
static_assert(sizeof(rasm_vector_clip_span) == 8U, "rasm_vector_clip_span size");
static_assert(alignof(rasm_vector_clip_span) == 4U, "rasm_vector_clip_span alignment");
static_assert(__builtin_offsetof(rasm_vector_clip_span, offset) == 0U, "rasm_vector_clip_span.offset offset");
static_assert(__builtin_offsetof(rasm_vector_clip_span, count) == 4U, "rasm_vector_clip_span.count offset");
static_assert(sizeof(rasm_vector_tile_bin) == 8U, "rasm_vector_tile_bin size");
static_assert(alignof(rasm_vector_tile_bin) == 4U, "rasm_vector_tile_bin alignment");
static_assert(__builtin_offsetof(rasm_vector_tile_bin, offset) == 0U, "rasm_vector_tile_bin.offset offset");
static_assert(__builtin_offsetof(rasm_vector_tile_bin, count) == 4U, "rasm_vector_tile_bin.count offset");

#ifdef __METAL_VERSION__

struct Vector_quad_vertex_out {
    float4 position [[position]];
    float2 sample_point;
    uint primitive_index [[flat]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto unpack_point16(const uint32_t packed, const float4 bounds) -> float2 {
    const uint2 coordinates = (uint2(packed) >> uint2(0U, 16U)) & 0x7FFFU;
    return bounds.xy + float2(coordinates) * (bounds.zw / 32767.0F);
}

static inline auto vector_padded_bounds(const device rasm_vector_primitive& primitive) -> float4 {
    const float pad = 0.5F * metal::max(primitive.stroke_width, 0.0F) + 2.0F;
    const float4 bounds = primitive.bounds;
    return float4(bounds.xy - pad, bounds.xy + bounds.zw + pad);
}

static inline auto vector_reaches(const device rasm_vector_primitive& primitive, const float2 low, const float2 high) -> bool {
    const float4 bounds = vector_padded_bounds(primitive);
    return metal::all(float4(high, bounds.zw) >= float4(bounds.xy, low));
}

static inline auto vector_tile_extent(const rasm_vector_tile_uniforms uniforms) -> uint2 {
    const uint2 viewport = uint2(uniforms.viewport_width, uniforms.viewport_height);
    return (viewport - 1U) / uniforms.tile_size + 1U;
}

static inline auto vector_tile_origin(const rasm_vector_tile_uniforms uniforms, const uint tile) -> float2 {
    const uint width = vector_tile_extent(uniforms).x;
    return float2(uint2(tile % width, tile / width) * uniforms.tile_size);
}

template <typename Geometry>
[[gnu::always_inline]] static inline auto vector_field(const Geometry geometry, const device uint32_t* const molecules, const float2 pixel) -> float2 {
    const auto evaluate = [=](const uint quad) {
        const uint first = geometry.molecule_offset + quad * 3U;
        const metal::float3x2 curve =
            metal::float3x2(unpack_point16(molecules[first], geometry.bounds), unpack_point16(molecules[first + 1U], geometry.bounds), unpack_point16(molecules[first + 2U], geometry.bounds));
        return float2(float(sq_bezier_winding(curve, pixel)), sq_bezier_distance_sq(curve, pixel));
    };
    const auto trace = [=](const auto& self, const float2 field, const uint quad) __attribute__((always_inline)) -> float2 {
        const auto step = [=] {
            const float2 value = evaluate(quad);
            return float2(field.x + value.x, metal::min(field.y, value.y));
        };
        return quad < geometry.quad_count ? self(self, step(), quad + 1U) : field;
    };
    const float2 field = trace(trace, float2(0.0F, FLT_MAX), 0U);
    return float2(field.x, metal::sqrt(field.y));
}

static inline auto vector_signed_distance(const float2 field, const uint rule) -> float {
    const bool inside = (int(metal::rint(field.x)) & metal::select(~0, 1, rule == rasm_vector_fill_rule_even_odd)) != 0;
    return metal::select(field.y, -field.y, inside);
}

static inline auto vector_composite(const rasm_vector_primitive primitive, const float pixel_width, const float2 draws, const float clip_mask = 1.0F) {
    const auto layer = [pixel_width, clip_mask, mode = uint(primitive.blend_mode)](const half4 backdrop, const float4 color, const float signed_distance, const float draw) {
        const float coverage = sdf_aa_fill(signed_distance, pixel_width) * clip_mask;
        const float alpha = color.a * coverage;
        const half4 source = mode == blending_mode_code_dissolve ? premultiply(half4(half3(color.rgb), half(draw < alpha))) : premultiply(half4(color), half(coverage));
        return blend_premultiplied(backdrop, source, mode);
    };
    return [=](const half4 backdrop, const float2 field) {
        const half4 filled = layer(backdrop, primitive.fill_color, vector_signed_distance(field, primitive.fill_rule), draws.x);
        return primitive.stroke_width > 0.0F ? layer(filled, primitive.stroke_color, field.y - 0.5F * primitive.stroke_width, draws.y) : filled;
    };
}

[[gnu::always_inline]] static inline auto vector_clip_mask(
    const rasm_vector_clip_span span, const device rasm_vector_clip* const clips, const device uint32_t* const molecules, const float2 pixel, const float pixel_width) -> float {
    const auto clip_alpha = [clips, molecules, pixel, pixel_width](const uint slot) {
        const rasm_vector_clip clip = clips[slot];
        return sdf_aa_fill(vector_signed_distance(vector_field(clip, molecules, pixel), clip.fill_rule), pixel_width) * clip.opacity;
    };
    const auto mask = [clip_alpha, end = span.offset + span.count](const auto& self, const uint slot, const float coverage)
                          __attribute__((always_inline)) -> float { return slot < end && coverage > 0.0F ? self(self, slot + 1U, coverage * clip_alpha(slot)) : coverage; };
    return mask(mask, span.offset, 1.0F);
}

#endif
