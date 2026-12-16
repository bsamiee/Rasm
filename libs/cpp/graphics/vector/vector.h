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

typedef enum vector_fill_rule : uint16_t { vector_fill_rule_non_zero = 0U, vector_fill_rule_even_odd = 1U } vector_fill_rule;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct vector_tile_uniforms {
    simd_float4 background_color;
    uint32_t viewport_width;
    uint32_t viewport_height;
    uint32_t tile_size;
    uint32_t primitive_count;
} vector_tile_uniforms;

typedef struct vector_primitive {
    simd_float4 bounds;
    simd_float4 fill_color;
    simd_float4 stroke_color;
    uint32_t molecule_offset;
    uint32_t quad_count;
    float stroke_width;
    vector_fill_rule fill_rule;
    uint16_t blend_mode;
} vector_primitive;

typedef struct vector_clip {
    simd_float4 bounds;
    uint32_t molecule_offset;
    uint32_t quad_count;
    float opacity;
    vector_fill_rule fill_rule;
} vector_clip;

typedef struct vector_clip_span {
    uint32_t offset;
    uint32_t count;
} vector_clip_span;

typedef struct vector_tile_range {
    simd_uint2 first;
    simd_uint2 extent;
} vector_tile_range;

typedef struct vector_tile_bin {
    uint32_t offset;
    uint32_t count;
} vector_tile_bin;

static_assert(sizeof(vector_tile_uniforms) == 32U);
static_assert(alignof(vector_tile_uniforms) == 16U);
static_assert(__builtin_offsetof(vector_tile_uniforms, background_color) == 0U);
static_assert(__builtin_offsetof(vector_tile_uniforms, viewport_width) == 16U);
static_assert(__builtin_offsetof(vector_tile_uniforms, viewport_height) == 20U);
static_assert(__builtin_offsetof(vector_tile_uniforms, tile_size) == 24U);
static_assert(__builtin_offsetof(vector_tile_uniforms, primitive_count) == 28U);
static_assert(sizeof(vector_primitive) == 64U);
static_assert(alignof(vector_primitive) == 16U);
static_assert(__builtin_offsetof(vector_primitive, bounds) == 0U);
static_assert(__builtin_offsetof(vector_primitive, fill_color) == 16U);
static_assert(__builtin_offsetof(vector_primitive, stroke_color) == 32U);
static_assert(__builtin_offsetof(vector_primitive, molecule_offset) == 48U);
static_assert(__builtin_offsetof(vector_primitive, quad_count) == 52U);
static_assert(__builtin_offsetof(vector_primitive, stroke_width) == 56U);
static_assert(__builtin_offsetof(vector_primitive, fill_rule) == 60U);
static_assert(__builtin_offsetof(vector_primitive, blend_mode) == 62U);
static_assert(sizeof(vector_clip) == 32U);
static_assert(alignof(vector_clip) == 16U);
static_assert(__builtin_offsetof(vector_clip, bounds) == 0U);
static_assert(__builtin_offsetof(vector_clip, molecule_offset) == 16U);
static_assert(__builtin_offsetof(vector_clip, quad_count) == 20U);
static_assert(__builtin_offsetof(vector_clip, opacity) == 24U);
static_assert(__builtin_offsetof(vector_clip, fill_rule) == 28U);
static_assert(sizeof(vector_clip_span) == 8U);
static_assert(alignof(vector_clip_span) == 4U);
static_assert(__builtin_offsetof(vector_clip_span, offset) == 0U);
static_assert(__builtin_offsetof(vector_clip_span, count) == 4U);
static_assert(sizeof(vector_tile_range) == 16U);
static_assert(alignof(vector_tile_range) == 8U);
static_assert(__builtin_offsetof(vector_tile_range, first) == 0U);
static_assert(__builtin_offsetof(vector_tile_range, extent) == 8U);
static_assert(sizeof(vector_tile_bin) == 8U);
static_assert(alignof(vector_tile_bin) == 4U);
static_assert(__builtin_offsetof(vector_tile_bin, offset) == 0U);
static_assert(__builtin_offsetof(vector_tile_bin, count) == 4U);

#ifdef __METAL_VERSION__
struct Vector_quad_vertex_out {
    float4 position [[position]];
    float2 sample_point;
    uint primitive_index [[flat]];
};
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float vector_pad(const float stroke_width) { return 2.0F + (stroke_width > 0.0F ? 0.5F * stroke_width : 0.0F); }

static inline simd_uint2 vector_tile_grid(const vector_tile_uniforms uniforms) {
    const uint32_t side = uniforms.tile_size != 0U ? uniforms.tile_size : 1U;
    const simd_uint2 viewport = {uniforms.viewport_width, uniforms.viewport_height};
    const simd_uint2 cells = viewport / side;
    const simd_uint2 extra = {viewport.x % side != 0U ? 1U : 0U, viewport.y % side != 0U ? 1U : 0U};
    const simd_uint2 none = {0U, 0U};
    return uniforms.tile_size != 0U ? cells + extra : none;
}

#ifndef __METAL_VERSION__
static inline vector_tile_range vector_tiles_covered(const simd_float4 bounds, const float stroke_width, const vector_tile_uniforms uniforms) {
    const uint32_t size = uniforms.tile_size != 0U ? uniforms.tile_size : 1U;
    const simd_uint2 tile = {size, size};
    const simd_float2 side = __builtin_convertvector(tile, simd_float2);
    const float pad = vector_pad(stroke_width);
    const simd_float2 none = {0.0F, 0.0F};
    const simd_float2 grid = __builtin_convertvector(vector_tile_grid(uniforms), simd_float2);
    const simd_float2 low = (bounds.xy - pad) / side;
    const simd_float2 high = (bounds.xy + bounds.zw + pad) / side;
    const simd_float2 first = __builtin_elementwise_minnum(__builtin_elementwise_maxnum(__builtin_elementwise_ceil(low) - 1.0F, none), grid);
    const simd_float2 end = __builtin_elementwise_minnum(__builtin_elementwise_maxnum(__builtin_elementwise_floor(high) + 1.0F, first), grid);
    const vector_tile_range range = {.first = __builtin_convertvector(first, simd_uint2), .extent = __builtin_convertvector(end - first, simd_uint2)};
    return range;
}
#else
static inline auto vector_padded_bounds(const device vector_primitive& primitive) -> float4 {
    const float4 bounds = primitive.bounds;
    const float pad = vector_pad(primitive.stroke_width);
    return float4(bounds.xy - pad, bounds.xy + bounds.zw + pad);
}

static inline auto vector_reaches(const device vector_primitive& primitive, const float2 pixel) -> bool {
    const float4 bounds = vector_padded_bounds(primitive);
    return metal::all(float4(pixel, bounds.zw) >= float4(bounds.xy, pixel));
}

static inline auto unpack_point16(const uint32_t packed, const float4 bounds) -> float2 { return metal::fma(metal::unpack_snorm2x16_to_float(packed & 0x7FFF7FFFU), bounds.zw, bounds.xy); }

template <typename Geometry>
[[gnu::always_inline]] static inline auto vector_field(const Geometry geometry, const device uint32_t* const molecules, const float2 pixel, const float reach) -> float2 {
    const auto step = [&](const float2 field, const uint first) __attribute__((always_inline)) {
        const auto point = [&](const uint index) { return unpack_point16(molecules[first + index], geometry.bounds); };
        const metal::float3x2 curve(point(0U), point(1U), point(2U));
        const float2 outside = metal::max(metal::max(metal::min3(curve[0], curve[1], curve[2]) - pixel, pixel - metal::max3(curve[0], curve[1], curve[2])), 0.0F);
        const bool crosses = outside.y == 0.0F && metal::max3(curve[0].x, curve[1].x, curve[2].x) > pixel.x;
        const float count = crosses ? float(sq_bezier_winding(curve, pixel)) : 0.0F;
        return float2(field.x + count, metal::length_squared(outside) < field.y ? metal::min(field.y, sq_bezier_distance_sq(curve, pixel)) : field.y);
    };
    const auto trace = [&](const auto& self, const float2 field, const uint quad)
                           __attribute__((always_inline)) -> float2 { return quad < geometry.quad_count ? self(self, step(field, geometry.molecule_offset + quad * 3U), quad + 1U) : field; };
    const float2 field = trace(trace, float2(0.0F, reach * reach), 0U);
    return float2(field.x, metal::fast::sqrt(field.y));
}

static inline auto vector_signed_distance(const float2 field, const uint rule) -> float {
    const bool inside = (int(metal::rint(field.x)) & metal::select(~0, 1, rule == vector_fill_rule_even_odd)) != 0;
    return metal::select(field.y, -field.y, inside);
}

[[gnu::always_inline]] static inline auto vector_clip_mask(
    const vector_clip_span span, const device vector_clip* const clips, const device uint32_t* const molecules, const float2 pixel, const float pixel_width) -> float {
    const auto clip_alpha = [=](const uint slot) __attribute__((always_inline)) {
        const vector_clip clip = clips[slot];
        const auto covered = [&]() __attribute__((always_inline)) {
            return sdf_aa_fill(vector_signed_distance(vector_field(clip, molecules, pixel, pixel_width), clip.fill_rule), pixel_width) * clip.opacity;
        };
        const float2 offset = pixel - clip.bounds.xy;
        return clip.quad_count != 0U && clip.opacity > 0.0F && metal::all(metal::max(-offset, offset - clip.bounds.zw) < pixel_width) ? covered() : 0.0F;
    };
    const auto mask = [=, end = span.offset + span.count](const auto& self, const float coverage, const uint slot)
                          __attribute__((always_inline)) -> float { return slot < end && coverage > 0.0F ? self(self, coverage * clip_alpha(slot), slot + 1U) : coverage; };
    return mask(mask, 1.0F, span.offset);
}
#endif
