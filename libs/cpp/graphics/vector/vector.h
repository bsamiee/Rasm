#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "../shading/blend.h"
#include "../shading/fields.h"
#include "bezier.h"
#else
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

typedef struct rasm_vector_tile_range {
    simd_uint2 first;
    simd_uint2 extent;
} rasm_vector_tile_range;

typedef struct rasm_vector_tile_bin {
    uint32_t offset;
    uint32_t count;
} rasm_vector_tile_bin;

static_assert(sizeof(rasm_vector_tile_uniforms) == 32U);
static_assert(alignof(rasm_vector_tile_uniforms) == 16U);
static_assert(__builtin_offsetof(rasm_vector_tile_uniforms, background_color) == 0U);
static_assert(__builtin_offsetof(rasm_vector_tile_uniforms, viewport_width) == 16U);
static_assert(__builtin_offsetof(rasm_vector_tile_uniforms, viewport_height) == 20U);
static_assert(__builtin_offsetof(rasm_vector_tile_uniforms, tile_size) == 24U);
static_assert(__builtin_offsetof(rasm_vector_tile_uniforms, primitive_count) == 28U);
static_assert(sizeof(rasm_vector_primitive) == 64U);
static_assert(alignof(rasm_vector_primitive) == 16U);
static_assert(__builtin_offsetof(rasm_vector_primitive, bounds) == 0U);
static_assert(__builtin_offsetof(rasm_vector_primitive, fill_color) == 16U);
static_assert(__builtin_offsetof(rasm_vector_primitive, stroke_color) == 32U);
static_assert(__builtin_offsetof(rasm_vector_primitive, molecule_offset) == 48U);
static_assert(__builtin_offsetof(rasm_vector_primitive, quad_count) == 52U);
static_assert(__builtin_offsetof(rasm_vector_primitive, stroke_width) == 56U);
static_assert(__builtin_offsetof(rasm_vector_primitive, fill_rule) == 60U);
static_assert(__builtin_offsetof(rasm_vector_primitive, blend_mode) == 62U);
static_assert(sizeof(rasm_vector_clip) == 32U);
static_assert(alignof(rasm_vector_clip) == 16U);
static_assert(__builtin_offsetof(rasm_vector_clip, bounds) == 0U);
static_assert(__builtin_offsetof(rasm_vector_clip, molecule_offset) == 16U);
static_assert(__builtin_offsetof(rasm_vector_clip, quad_count) == 20U);
static_assert(__builtin_offsetof(rasm_vector_clip, fill_rule) == 24U);
static_assert(__builtin_offsetof(rasm_vector_clip, opacity) == 28U);
static_assert(sizeof(rasm_vector_clip_span) == 8U);
static_assert(alignof(rasm_vector_clip_span) == 4U);
static_assert(__builtin_offsetof(rasm_vector_clip_span, offset) == 0U);
static_assert(__builtin_offsetof(rasm_vector_clip_span, count) == 4U);
static_assert(sizeof(rasm_vector_tile_range) == 16U);
static_assert(alignof(rasm_vector_tile_range) == 8U);
static_assert(__builtin_offsetof(rasm_vector_tile_range, first) == 0U);
static_assert(__builtin_offsetof(rasm_vector_tile_range, extent) == 8U);
static_assert(sizeof(rasm_vector_tile_bin) == 8U);
static_assert(alignof(rasm_vector_tile_bin) == 4U);
static_assert(__builtin_offsetof(rasm_vector_tile_bin, offset) == 0U);
static_assert(__builtin_offsetof(rasm_vector_tile_bin, count) == 4U);

#ifdef __METAL_VERSION__
struct Vector_quad_vertex_out {
    float4 position [[position]];
    float2 sample_point;
    uint primitive_index [[flat]];
};
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float rasm_vector_pad(const float stroke_width) { return stroke_width > 0.0F ? 0.5F * stroke_width + 2.0F : 2.0F; }

static inline simd_uint2 rasm_vector_tile_grid(const rasm_vector_tile_uniforms uniforms) {
    const simd_uint2 viewport = {uniforms.viewport_width, uniforms.viewport_height};
    return (viewport - 1U) / uniforms.tile_size + 1U;
}

#ifndef __METAL_VERSION__
static inline rasm_vector_tile_range rasm_vector_tiles_covered(const simd_float4 bounds, const float stroke_width, const rasm_vector_tile_uniforms uniforms) {
    const simd_uint2 side = {uniforms.tile_size, uniforms.tile_size};
    const simd_float2 none = {0.0F, 0.0F};
    const simd_float2 grid = __builtin_convertvector(rasm_vector_tile_grid(uniforms), simd_float2);
    const simd_float2 low = (bounds.xy - rasm_vector_pad(stroke_width)) / __builtin_convertvector(side, simd_float2);
    const simd_float2 high = (bounds.xy + bounds.zw + rasm_vector_pad(stroke_width)) / __builtin_convertvector(side, simd_float2);
    const simd_float2 first = __builtin_elementwise_minnum(__builtin_elementwise_maxnum(__builtin_elementwise_ceil(low) - 1.0F, none), grid);
    const simd_float2 end = __builtin_elementwise_minnum(__builtin_elementwise_maxnum(__builtin_elementwise_floor(high) + 1.0F, first), grid);
    const rasm_vector_tile_range range = {.first = __builtin_convertvector(first, simd_uint2), .extent = __builtin_convertvector(end - first, simd_uint2)};
    return range;
}
#else
static inline auto vector_padded_bounds(const device rasm_vector_primitive& primitive) -> float4 {
    const float4 bounds = primitive.bounds;
    const float pad = rasm_vector_pad(primitive.stroke_width);
    return float4(bounds.xy - pad, bounds.xy + bounds.zw + pad);
}

static inline auto vector_reaches(const device rasm_vector_primitive& primitive, const float2 pixel) -> bool {
    const float4 bounds = vector_padded_bounds(primitive);
    return metal::all(float4(pixel, bounds.zw) >= float4(bounds.xy, pixel));
}

static inline auto unpack_point16(const uint32_t packed, const float4 bounds) -> float2 { return bounds.xy + float2((uint2(packed) >> uint2(0U, 16U)) & 0x7FFFU) * (bounds.zw / 32767.0F); }

template <typename Geometry>
[[gnu::always_inline]] static inline auto vector_field(const Geometry geometry, const device uint32_t* const molecules, const float2 pixel, const float reach) -> float2 {
    const auto step = [&](const float2 field, const uint first) __attribute__((always_inline)) {
        const metal::float3x2 curve =
            metal::float3x2(unpack_point16(molecules[first], geometry.bounds), unpack_point16(molecules[first + 1U], geometry.bounds), unpack_point16(molecules[first + 2U], geometry.bounds));
        const float2 outside = metal::max(metal::max(metal::min3(curve[0], curve[1], curve[2]) - pixel, pixel - metal::max3(curve[0], curve[1], curve[2])), 0.0F);
        return float2(field.x + float(sq_bezier_winding(curve, pixel)), metal::length_squared(outside) < field.y ? metal::min(field.y, sq_bezier_distance_sq(curve, pixel)) : field.y);
    };
    const auto trace = [&](const auto& self, const float2 field, const uint quad)
                           __attribute__((always_inline)) -> float2 { return quad < geometry.quad_count ? self(self, step(field, geometry.molecule_offset + quad * 3U), quad + 1U) : field; };
    const float2 field = trace(trace, float2(0.0F, reach * reach), 0U);
    return float2(field.x, metal::fast::sqrt(field.y));
}

static inline auto vector_signed_distance(const float2 field, const uint rule) -> float {
    const bool inside = (int(metal::rint(field.x)) & metal::select(~0, 1, rule == rasm_vector_fill_rule_even_odd)) != 0;
    return metal::select(field.y, -field.y, inside);
}

static inline auto vector_composite(const rasm_vector_primitive primitive, const float pixel_width, const float2 draws, const float clip_mask = 1.0F) {
    const auto layer = [pixel_width, clip_mask, mode = static_cast<Blending_mode_code>(primitive.blend_mode)](const half4 backdrop, const float4 color, const float signed_distance, const float draw) {
        const float coverage = sdf_aa_fill(signed_distance, pixel_width) * clip_mask;
        const half4 source = mode == blending_mode_code_dissolve ? premultiply(half4(half3(color.rgb), half(draw < color.a * coverage))) : premultiply(half4(color), half(coverage));
        return blend_premultiplied(backdrop, source, mode);
    };
    return [=](const half4 backdrop, const float2 field) {
        const half4 filled = layer(backdrop, primitive.fill_color, vector_signed_distance(field, primitive.fill_rule), draws.x);
        return primitive.stroke_width > 0.0F ? layer(filled, primitive.stroke_color, field.y - 0.5F * primitive.stroke_width, draws.y) : filled;
    };
}

[[gnu::always_inline]] static inline auto vector_clip_mask(
    const rasm_vector_clip_span span, const device rasm_vector_clip* const clips, const device uint32_t* const molecules, const float2 pixel, const float pixel_width) -> float {
    const auto clip_alpha = [=](const uint slot) __attribute__((always_inline)) {
        const rasm_vector_clip clip = clips[slot];
        const auto covered = [&]() __attribute__((always_inline)) {
            return sdf_aa_fill(vector_signed_distance(vector_field(clip, molecules, pixel, pixel_width), clip.fill_rule), pixel_width) * clip.opacity;
        };
        return metal::all(float4(clip.bounds.xy - pixel, pixel - clip.bounds.xy - clip.bounds.zw) < pixel_width) ? covered() : 0.0F;
    };
    const auto mask = [=, end = span.offset + span.count](const auto& self, const float coverage, const uint slot)
                          __attribute__((always_inline)) -> float { return slot < end && coverage > 0.0F ? self(self, coverage * clip_alpha(slot), slot + 1U) : coverage; };
    return mask(mask, 1.0F, span.offset);
}
#endif
